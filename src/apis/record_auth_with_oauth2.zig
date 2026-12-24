// Ported from: apis/record_auth_with_oauth2.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const ApiEvent = @import("ApiEvent.zig");
const auth = @import("record_auth.zig");
const redirect = @import("record_auth_with_oauth2_redirect.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const record_crud = @import("record_crud.zig");
const initProvider = @import("record_auth_methods.zig").initProvider;
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const records = @import("../core/record_query.zig");
const external_auths = @import("../core/external_auth_query.zig");
const ExternalAuth = @import("../core/external_auth_model.zig").ExternalAuth;
const core_events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const oauth2 = @import("../tools/auth/auth.zig");
const File = @import("../tools/filesystem/file.zig");
const validation = @import("../tools/validation/validation.zig");
const expression = @import("../db/expression.zig");
const dbutils = @import("../tools/dbutils.zig");
const inflector = @import("../tools/inflector.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

const log = std.log.scoped(.apis);

/// DefaultMaxBodySize, the limit of a downloaded avatar.
const max_avatar = 32 << 20;

const Form = struct {
    create_data: json.Object = .empty,
    provider: Bytes = "",
    code: Bytes = "",
    code_verifier: Bytes = "",
    redirect_url: Bytes = "",
    /// Deprecated name of the above.
    old_redirect_url: Bytes = "",

    const names = .{ .create_data = "createData", .code_verifier = "codeVerifier", .redirect_url = "redirectURL", .old_redirect_url = "redirectUrl" };
    pub const form_names = names;
    pub const json_names = names;

    fn check(form: *const Form, arena: std.mem.Allocator, collection: *const Collection) !validation.Errors {
        var errors: validation.Errors = .{};
        var issue = validation.required(form.provider.len == 0) orelse try validation.length(arena, form.provider.len, 0, 100);
        if (issue == null and config(collection, form.provider) == null) {
            issue = try validation.newError("validation_invalid_provider", "Provider with name {{.name}} is missing or is not enabled.")
                .withParam(arena, .{ .name = "name", .value = .{ .string = form.provider } });
        }
        try errors.field(arena, "provider", issue);
        try errors.field(arena, "code", validation.required(form.code.len == 0));
        return errors;
    }
};

fn config(collection: *const Collection, name: Bytes) ?Collection.OAuth2ProviderConfig {
    for (collection.auth.oauth2.providers) |provider| {
        if (std.mem.eql(u8, provider.name, name)) return provider;
    }
    return null;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    if (!collection.auth.oauth2.enabled) return e.forbiddenError("The collection is not configured to allow OAuth2 authentication.", .none);

    const logged: ?*Record = if (a.auth) |current| (if (std.mem.eql(u8, current.collection.id, collection.id)) current else null) else null;
    try e.set("infoContext", .{ .string = "oauth2" });

    var form: Form = .{};
    try auth.readForm(e, &form);
    if (form.old_redirect_url.len != 0 and form.redirect_url.len == 0) {
        log.warn("the redirectUrl body param is deprecated, replace it with redirectURL", .{});
        form.redirect_url = form.old_redirect_url;
    }
    const errors = try form.check(e.arena, collection);
    if (errors.filter() != null) return e.badRequestError("An error occurred while loading the submitted data.", .{ .fields = errors });

    const provider_config = config(collection, form.provider) orelse return e.internalServerError("Missing or invalid provider config.", .none);
    const provider = try e.arena.create(@import("../tools/auth/Provider.zig"));
    provider.* = (initProvider(e.arena, provider_config) catch |err| return failedProvider(e, form.provider, err)) orelse
        return failedProvider(e, form.provider, error.UnknownProvider);
    provider.redirect_url = form.redirect_url;

    var call: oauth2.Call = .{
        .arena = e.arena,
        .client = a.app.shared.http orelse return e.internalServerError("", .{ .cause = error.NoHttpClient }),
        .now = auth.now(a),
    };
    const verifier = [_]@import("../tools/auth/url.zig").Param{.{ .name = "code_verifier", .value = form.code_verifier }};
    const token = provider.fetchToken(&call, form.code, if (provider.pkce) &verifier else &.{}) catch |err|
        return e.badRequestError("Failed to fetch OAuth2 token.", .{ .cause = err });
    const user = try e.arena.create(oauth2.User);
    user.* = provider.fetchUser(&call, token) catch |err|
        return e.badRequestError("Failed to fetch OAuth2 user.", .{ .cause = err });

    if (std.mem.eql(u8, form.provider, "apple") and user.name.len == 0) {
        if (try redirect.takeAppleName(a, form.code)) |name| user.name = name;
    }

    // The link of this account, else who is signed in, else who has the email.
    const linked: ?ExternalAuth = findLink(a, collection, form.provider, user.id) catch |err| switch (err) {
        error.NoRows => null,
        else => return e.internalServerError("Failed OAuth2 relation check.", .{ .cause = err }),
    };
    var record: ?*Record = null;
    if (linked) |link| {
        const owner = link.recordRef() catch |err| return auth.failed(e, err);
        record = records.findRecordById(a.app, e.arena, collection, owner) catch |err| return auth.failed(e, err);
    } else if (logged != null) {
        record = logged;
    } else if (user.email.len != 0) {
        record = records.findAuthRecordByEmail(a.app, e.arena, collection, user.email) catch |err| switch (err) {
            error.NoRows => null,
            else => return e.internalServerError("Failed OAuth2 auth record check.", .{ .cause = err }),
        };
    }

    var request: events.WithOAuth2 = .{
        .api = a,
        .collection = collection,
        .provider_name = form.provider,
        .provider = provider,
        .record = record,
        .user = user,
        .create_data = form.create_data,
        .is_new_record = record == null,
        .link = linked,
    };
    try hooks.trigger("on_record_auth_with_oauth2_request", &request, &auth.tags(collection), finish);
}

fn failedProvider(e: *Event, name: Bytes, err: anyerror) Event.Error {
    const message = e.arena.print("Failed to init provider {s}", .{name}) catch return error.OutOfMemory;
    return e.internalServerError(message, .{ .cause = err });
}

fn findLink(a: *ApiEvent, collection: *const Collection, provider: Bytes, id: Bytes) !ExternalAuth {
    return external_auths.findFirstByExpr(a.app, a.event.arena, .{ .hash = try a.event.arena.dupe(expression.Field, &.{
        expression.field("collectionRef", collection.id),
        expression.field("provider", provider),
        expression.field("providerId", id),
    }) });
}

fn finish(request: *events.WithOAuth2) Event.Error!void {
    const a = request.api;
    const e = a.event;
    var failure: core_events.Failure = .{};
    submit(request, &failure) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (e.failure != null) return error.Api;
        if (failure.api) |answer| {
            e.failure = answer.*;
            return error.Api;
        }
        return e.badRequestError("Failed to authenticate.", if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
    };
    const record = request.record orelse return error.Internal;
    const written = meta(e.arena, request) catch return error.Internal;
    try auth.respond(a, record, "oauth2", written);
}

/// The user as JSON, and whether the record is new.
fn meta(arena: std.mem.Allocator, request: *const events.WithOAuth2) !json.Value {
    var out: std.Io.Writer.Allocating = .init(arena);
    try request.user.writeJson(arena, &out.writer);
    var value = try json.parse(arena, out.written(), .{});
    if (value != .object) return error.InvalidUser;
    try value.object.put(arena, "isNew", .{ .bool = request.is_new_record });
    return value;
}

const Submit = struct { request: *events.WithOAuth2, failure: *core_events.Failure };

fn submit(request: *events.WithOAuth2, failure: *core_events.Failure) !void {
    const a = request.api;
    var work: Submit = .{ .request = request, .failure = failure };
    const outer = a.app;
    var app = outer;
    app.report = failure;
    // The internal create request runs in the transaction too.
    defer a.app = outer;
    try app.runInTransaction(&work, transact);
}

fn transact(work: *Submit, app: App) anyerror!void {
    const request = work.request;
    const a = request.api;
    const arena = a.event.arena;
    const outer = a.app;
    a.app = app;
    defer a.app = outer;

    const user = request.user;
    if (request.record) |record| {
        try linkExisting(work, app, record);
    } else {
        if (std.mem.eql(u8, request.collection.name, "_superusers")) return error.SuperuserSignUp;
        const created = try create(a, request);
        request.record = created;
        // Verified when the address is the one of the account (also when both are empty).
        if (std.mem.eql(u8, try created.email(), user.email) and !created.verified()) {
            try created.setVerified(true);
            try db.save(app, arena, .{ .record = created }, work.failure);
        }
    }

    if (request.link != null) return;
    const record = request.record orelse return error.Internal;
    const link = try ExternalAuth.init(app, arena);
    try link.setCollectionRef(record.collection.id);
    try link.setRecordRef(record.id);
    try link.setProvider(request.provider_name);
    try link.setProviderId(user.id);
    try link.save(app, arena, work.failure);
    request.link = link;
}

fn linkExisting(work: *Submit, app: App, record: *Record) !void {
    const request = work.request;
    const a = request.api;
    const arena = a.event.arena;
    const user = request.user;
    const logged = if (a.auth) |current| std.mem.eql(u8, current.id, record.id) and std.mem.eql(u8, current.collection.id, record.collection.id) else false;
    var changed = false;
    // Somebody else may have made the account with this address and a password, to get in later.
    if (!logged and !record.verified()) {
        changed = true;
        try auth.setRandomPassword(a, record);
    }
    // Or with another OAuth2 account: an unverified record keeps one link at most.
    if (!record.verified()) {
        try external_auths.deleteAllByRecord(app, arena, record);
        request.link = null;
    }
    if ((try record.email()).len == 0 and user.email.len != 0) {
        changed = true;
        try record.set("email", .{ .text = user.email });
    }
    if (!record.verified()) {
        const email = try record.email();
        if (email.len == 0 or std.mem.eql(u8, email, user.email)) {
            changed = true;
            try record.setVerified(true);
        }
    }
    if (changed) try db.save(app, arena, .{ .record = record }, work.failure);
}

/// The create request of the sign up, with what the account says filled in where nothing was sent.
fn create(a: *ApiEvent, request: *const events.WithOAuth2) !*Record {
    const arena = a.event.arena;
    const collection = request.collection;
    const user = request.user;
    const mapped = &collection.auth.oauth2.mapped_fields;
    var payload = try request.create_data.clone(arena);
    var upload: ?record_crud.Upload = null;

    const sent = payload.get("email");
    if (sent == null or sent.? != .string or sent.?.string.len == 0) try payload.put(arena, "email", .{ .string = user.email });
    if (mapped.id.len != 0 and !payload.contains(mapped.id)) try payload.put(arena, mapped.id, .{ .string = user.id });
    if (mapped.name.len != 0 and !payload.contains(mapped.name)) try payload.put(arena, mapped.name, .{ .string = user.name });
    if (mapped.username.len != 0 and !payload.contains(mapped.username) and try usernameFree(a, collection, user.username))
        try payload.put(arena, mapped.username, .{ .string = user.username });
    if (mapped.avatar_url.len != 0 and !payload.contains(mapped.avatar_url) and user.avatar_url.len != 0) {
        const field = collection.field(mapped.avatar_url);
        if (field != null and field.?.* == .file) {
            if (avatar(a, user.avatar_url)) |file| {
                upload = .{ .field = mapped.avatar_url, .file = file };
            } else |err| log.warn("failed to retrieve the OAuth2 avatar: {t}", .{err});
        } else try payload.put(arena, mapped.avatar_url, .{ .string = user.avatar_url });
    }
    return record_crud.createForOAuth2(a, collection, payload, upload);
}

/// The address is the provider's word, so only the client that refuses internal addresses fetches it.
fn avatar(a: *ApiEvent, url: Bytes) !*File {
    const client = a.app.shared.safe_http orelse return error.NoSafeHttpClient;
    const io = a.app.io();
    return switch (try File.fromUrl(a.event.arena, io, client, url, .limited(max_avatar))) {
        .file => |file| file,
        .failed => error.BadStatus,
    };
}

/// oldCanAssignUsername: the value fits the mapped field and nobody has it.
fn usernameFree(a: *ApiEvent, collection: *const Collection, username: Bytes) !bool {
    const arena = a.event.arena;
    const field = collection.field(collection.auth.oauth2.mapped_fields.username) orelse return false;
    if (field.* == .text and try field.text.validatePlainValue(arena, username) != null) return false;
    const index = try dbutils.findSingleColumnUniqueIndex(arena, collection.indexes.items, field.name()) orelse return true;
    const column = try inflector.columnify(arena, field.name());
    var select = try records.recordQuery(arena, collection);
    // A single column index has one column.
    if (std.ascii.eqlIgnoreCase(index.columns[0].collate, "nocase")) {
        select.where = .{ .raw = .{
            .sql = try arena.print("[[{s}]] = {{:username}} COLLATE NOCASE", .{column}),
            .params = try arena.dupe(expression.Param, &.{expression.param("username", username)}),
        } };
    } else {
        select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(column, username)}) };
    }
    select.limit = 1;
    _ = records.one(a.app, arena, collection, select) catch return true;
    return false;
}
