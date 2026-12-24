// Partial port of: apis/record_crud.go (missing: OAuth2 password generation, collection rate tags, batch finalizers)
const hooks = @import("request_hooks.zig");
const std = @import("std");
const base = @import("base.zig");
const ApiEvent = @import("ApiEvent.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const Collection = @import("../core/Collection.zig");
const Record = @import("../core/Record.zig");
const records = @import("../core/record_query.zig");
const Resolver = @import("../core/record_field_resolver.zig").RecordFieldResolver;
const filters = @import("../tools/search/filter.zig");
const search = @import("../tools/search/provider.zig");
const Diagnostic = @import("../tools/fexpr.zig").Diagnostic;
const Bytes = []const u8;
const Writer = std.Io.Writer;
const Page = search.Result(*Record);
const restricted = "Only superusers can perform this action.";

pub fn bind(api: *Router) !void {
    const group = try api.group("/collections/{collection}/records");
    _ = try group.get("", list);
    _ = try group.get("/{id}", view);
    const dynamic: Router.Middleware = .{ .id = "pbBodyLimit", .priority = -990, .call = bodyLimit };
    try (try group.post("", upsert)).bind(dynamic);
    try (try group.patch("/{id}", upsert)).bind(dynamic);
    _ = try group.delete("/{id}", delete);
}

fn collection(a: *ApiEvent) Event.Error!*const Collection {
    const e = a.event;
    return a.collections.find(try e.pathValue("collection")) orelse e.notFoundError("Missing collection context.", .none);
}

const Reader = struct {
    io: std.Io,
    source: *const Collection,
    reader: ?records.RowReader = null,

    pub fn read(self: *Reader, arena: std.mem.Allocator, rows: anytype) !*Record {
        if (self.reader == null) self.reader = try .init(arena, self.source, rows.statement);
        return self.reader.?.read(arena, self.io, rows.statement);
    }
};

fn resolver(a: *ApiEvent, c: *const Collection, names: *filters.Names) Event.Error!Resolver {
    return .{
        .arena = a.event.arena,
        .base_collection = c,
        .collections = a.collections,
        .request_info = try a.requestInfo(),
        .allow_hidden_fields = true,
        .names = names,
        .now = .now(a.app.io()),
    };
}

fn applyRule(r: *Resolver, select: *@import("../db/query.zig").Select, rule: ?Bytes, diagnostic: *Diagnostic) !void {
    const text = rule orelse return;
    if (text.len == 0) return;
    try select.andWhere(r.arena, try filters.buildExpr(text, .{
        .arena = r.arena, .resolver = r.fieldResolver(), .diagnostic = diagnostic, .names = r.names, .now = r.now,
    }));
}

fn page(a: *ApiEvent, c: *const Collection) !Page {
    const e = a.event;
    var names: filters.Names = .{};
    var diagnostic: Diagnostic = .{};
    var r = try resolver(a, c, &names);
    var select = try records.recordQuery(e.arena, c);
    if (!a.hasSuperuserAuth()) try applyRule(&r, &select, c.list_rule, &diagnostic);
    r.allow_hidden_fields = a.hasSuperuserAuth();
    var provider = search.Provider.init(e.arena, r.fieldResolver());
    provider.select = select;
    if (!c.isView()) provider.count_col = "_rowid_";
    try provider.parse(e.query_string, &diagnostic);
    var reader: Reader = .{ .io = a.app.io(), .source = c };
    var lease = try a.app.reader();
    defer lease.release();
    return provider.exec(*Record, lease.connection, &reader, .{ .diagnostic = &diagnostic, .names = &names, .now = r.now });
}

fn list(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const c = try collection(a);
    const info = try a.requestInfo();
    if (!a.hasSuperuserAuth()) {
        if (c.list_rule == null) return e.forbiddenError(restricted, .none);
        for ([_]Bytes{ "filter", "sort" }) |key| {
            const value = info.queryValue(key) orelse continue;
            for ([_]Bytes{ "@collection.", "@request." }) |field| {
                if (std.mem.find(u8, value, field) != null)
                    return e.forbiddenError(try e.arena.print("Only superusers can filter by {s}", .{field}), .none);
            }
        }
    }
    const result = page(a, c) catch |err| return e.badRequestError("", .{ .cause = err });
    var request: hooks.List = .{ .api = a, .collection = c, .result = result };
    try hooks.trigger("on_records_list_request", &request, &.{ c.id, c.name }, finishList);
}

fn finishList(request: *hooks.List) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const c = request.collection;
    const info = try a.requestInfo();
    const result = request.result;
    try enrich(a, result.items);
    if (result.items.len == 0 and !a.hasSuperuserAuth() and (c.list_rule orelse @as(Bytes, "")).len != 0 and
        (info.queryValue("filter") orelse @as(Bytes, "")).len != 0) try throttle(a, c);
    // Room for usual records, so that the text is not copied while it grows.
    var output: Writer.Allocating = try .initCapacity(e.arena, 256 + 512 * @as(usize, @min(result.items.len, 200)));
    try result.write(&output.writer, try base.Picked.init(e), base.Picked.write);
    e.search_result = true;
    try base.respond(e, output.written());
}

fn throttle(a: *ApiEvent, c: *const Collection) Event.Error!void {
    const io = a.app.io();
    const key = try a.event.arena.print("{s}/{s}", .{ c.id, try a.realIP() });
    const now = std.math.cast(u32, std.Io.Timestamp.now(io, .real).toSeconds()) orelse return error.Internal;
    const rule: @import("middlewares/rate_limit.zig").Rule = .{
        .label = "", .max_requests = 3, .duration = 3, .slots = a.timing,
    };
    if (rule.consume(key, now)) return;
    var bytes: [2]u8 = undefined;
    while (true) {
        io.random(&bytes);
        const n = @as(u16, bytes[0]) * 256 + bytes[1];
        if (n >= 65500) continue;
        io.sleep(.fromMilliseconds(n % 500), .awake) catch return error.Internal;
        return;
    }
}

fn enrich(a: *ApiEvent, items: []const *Record) Event.Error!void {
    const run = a.enrich orelse return error.Internal;
    run(a, items) catch |err| return a.event.internalServerError("Failed to enrich records", .{ .cause = err });
}

fn fetch(a: *ApiEvent, c: *const Collection, id: Bytes, rule: ?Bytes) !*Record {
    var select = try records.byIdsQuery(a.event.arena, c, &.{id});
    if (!a.hasSuperuserAuth()) {
        var names: filters.Names = .{};
        var diagnostic: Diagnostic = .{};
        var r = try resolver(a, c, &names);
        try applyRule(&r, &select, rule, &diagnostic);
        try r.updateQuery(&select, &diagnostic);
    }
    return records.one(a.app, a.event.arena, c, select);
}

fn target(a: *ApiEvent, removing: bool) Event.Error!*Record {
    const e = a.event;
    const c = try collection(a);
    if (removing and c.isView()) return e.badRequestError("Unsupported collection type.", .none);
    const id = try e.pathValue("id");
    if (id.len == 0) return e.notFoundError("", .none);
    _ = try a.requestInfo();
    const rule = if (removing) c.delete_rule else c.view_rule;
    if (rule == null and !a.hasSuperuserAuth()) return e.forbiddenError(restricted, .none);
    return fetch(a, c, id, rule) catch |err| return e.notFoundError("", .{ .cause = err });
}

fn view(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const record = try target(a, false);
    try single(a, record, "on_record_view_request", finishView);
}

fn single(a: *ApiEvent, record: *Record, comptime name: Bytes, comptime finish: fn (*hooks.Single) Event.Error!void) Event.Error!void {
    var request: hooks.Single = .{ .api = a, .record = record };
    try hooks.trigger(name, &request, &.{ record.collection.id, record.collection.name }, finish);
}

fn finishView(request: *hooks.Single) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    const run = a.enrich orelse return error.Internal;
    run(a, &.{record}) catch |err| return e.internalServerError("Failed to enrich record", .{ .cause = err });
    var output: Writer.Allocating = .init(e.arena);
    try (try base.Picked.init(e)).write(&output.writer, record);
    try base.respond(e, output.written());
}

/// firstApiError: the answer a model hook asked for, else a 400 with what failed.
fn refused(e: *Event, message: Bytes, failure: *const @import("../core/events.zig").Failure, err: anyerror) Event.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (failure.api) |answer| {
        e.failure = answer.*;
        return error.Api;
    }
    return e.badRequestError(message, if (failure.errors.filter() != null) .{ .fields = failure.errors } else .{ .cause = err });
}

fn delete(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    try single(a, try target(a, true), "on_record_delete_request", finishDelete);
}

fn finishDelete(request: *hooks.Single) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    var failure: @import("../core/events.zig").Failure = .{};
    @import("../core/db.zig").delete(a.app, e.arena, .{ .record = record }, &failure) catch |err|
        return refused(e, "Failed to delete record. Make sure that the record is not part of a required relation reference.", &failure, err);
    try @import("base.zig").noContent(e);
    if (a.finalizer) |f| try f.run();
}

const validation = @import("../tools/validation/validation.zig");
const Value = @import("../core/value.zig").Value;

fn bodyLimit(e: *Event) Event.Error!void {
    const limits = @import("middlewares/body_limit.zig");
    const a = e.api orelse return error.Internal;
    const c = a.collections.find(try e.pathValue("collection")) orelse return e.notFoundError("Missing or invalid collection context.", .none);
    var size: usize = limits.default_limit;
    if (!c.isView()) {
        for (c.fields.items()) |*field| {
            const extra: i64 = switch (field.*) {
                inline .editor, .file, .json => |*f| f.maxBodySize(),
                else => continue,
            };
            size = std.math.add(usize, size, std.math.cast(usize, extra) orelse return error.TooLarge) catch return error.TooLarge;
        }
    }
    try limits.apply(e, size);
}

fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}

fn loadBody(a: *ApiEvent, record: *Record) !void {
    const info = try a.requestInfo();
    const e = a.event;
    const c = record.collection;
    var body = try record.replaceModifiers(info.body);
    for (c.fields.items()) |*field| {
        const name = field.name();
        if (!a.hasSuperuserAuth() and field.hidden() and !(c.isAuth() and eq(name, "password"))) {
            _ = body.orderedRemove(name);
            continue;
        }
        if (body.get(name)) |v| _ = try record.setIfFieldExists(name, .fromJson(v));
        if (field.* != .file or e.uploads.items.len == 0) continue;
        for ([_]Bytes{ name, try e.arena.print("+{s}", .{name}), try e.arena.print("{s}+", .{name}) }) |key| {
            const files = e.findUploadedFiles(key) catch |err| switch (err) {
                error.MissingFile => continue,
                else => return err,
            };
            var items: std.ArrayList(@import("../core/value.zig").FileItem) = .empty;
            if (eq(key, name) and info.body.get(name) != null)
                try items.appendSlice(e.arena, try record.getRaw(name).fileItems(e.arena));
            for (files) |part| {
                const file = try e.arena.create(@import("../tools/filesystem/file.zig"));
                const bytes = if (part.disk == null) part.memory else blk: {
                    const buffer = try e.arena.alloc(u8, part.size);
                    if (try part.readAt(a.app.io(), 0, buffer) != buffer.len) return error.ReadFailed;
                    break :blk buffer;
                };
                file.* = .{
                    .name = part.name, .original_name = part.original_name,
                    .size = std.math.cast(i64, part.size) orelse return error.TooLarge,
                    .source = .{ .bytes = bytes },
                };
                try items.append(e.arena, .{ .file = file });
            }
            _ = try record.setIfFieldExists(key, .{ .files = items.items });
            try body.put(e.arena, name, try record.getRaw(name).toJson(e.arena));
        }
    }
    // Setters such as "field:autogenerate"; "+field", "field+" and "field-" are resolved above.
    for (body.keys(), body.values()) |key, v| {
        const colon = std.mem.findScalar(u8, key, ':') orelse continue;
        const field = c.field(key[0..colon]) orelse continue;
        if (!a.hasSuperuserAuth() and field.hidden() and !(c.isAuth() and eq(field.name(), "password"))) continue;
        _ = try record.setIfFieldExists(key, .fromJson(v));
    }
    info.body = body;
}

fn createAllowed(a: *ApiEvent, record: *Record, rule: Bytes) !bool {
    const arena = a.event.arena;
    const dummy = try record.clone();
    var suffix: [6]u8 = undefined;
    try @import("../tools/security/random.zig").randomString(a.app.io(), &suffix, "abcdefghijklmnopqrstuvwxyz0123456789");
    const tag = try arena.print("__pb_create__{s}", .{suffix});
    if (dummy.id.len == 0) try dummy.set("id", .{ .text = try arena.print("__temp_id__{s}", .{tag}) });
    if (dummy.collection.isAuth()) try dummy.setVerified(false);
    var c = dummy.collection.*;
    c.name = try arena.print("{s}{s}", .{ c.name, tag });
    c.id = try arena.print("{s}{s}", .{ c.id, tag });
    const columns = try dummy.dbExport();
    var pre: Writer.Allocating = .init(arena);
    try pre.writer.print("WITH {{{{{s}}}}} AS (SELECT ", .{c.name});
    for (columns, 0..) |column, i| {
        if (i != 0) try pre.writer.writeByte(',');
        const name = try @import("../tools/inflector.zig").columnify(arena, column.name);
        try pre.writer.print("{{:__pb_create__{d}}} AS [[{s}]]", .{ i, name });
    }
    try pre.writer.writeAll(") ");
    var select: @import("../db/query.zig").Select = .{
        .pre_fragment = pre.written(), .columns = &.{"(1)"}, .from = &.{c.name}, .limit = 1,
    };
    var names: filters.Names = .{};
    var diagnostic: Diagnostic = .{};
    var r = try resolver(a, &c, &names);
    try applyRule(&r, &select, rule, &diagnostic);
    try r.updateQuery(&select, &diagnostic);
    var query = try select.build(arena);
    for (columns, 0..) |column, i| {
        if (column.term != .value) return error.InvalidColumn;
        try query.params.put(arena, try arena.print("__pb_create__{d}", .{i}), column.term.value);
    }
    var lease = try a.app.reader();
    defer lease.release();
    return try @import("../db/query_run.zig").one(i64, arena, lease.connection, query) == 1;
}

fn canManage(a: *ApiEvent, record: *Record) bool {
    if (a.hasSuperuserAuth()) return true;
    if (a.auth == null or !record.collection.isAuth()) return false;
    const rule = record.collection.auth.manage_rule orelse return false;
    if (rule.len == 0) return false;
    if (record.isNew()) return createAllowed(a, record, rule) catch false;
    _ = fetch(a, record.collection, record.id, rule) catch return false;
    return true;
}

fn validateAuth(a: *ApiEvent, record: *Record, manage: bool, errors: *validation.Errors) !void {
    if (!record.collection.isAuth()) return;
    const arena = a.event.arena;
    const original = try record.original();
    const mismatch = validation.newError("validation_values_mismatch", "Values don't match.");
    if (!manage) {
        if (!record.isNew() and !eq(try record.email(), try original.email())) try errors.field(arena, "email", mismatch);
        if (record.verified() != original.verified()) try errors.field(arena, "verified", mismatch);
    }
    const body = (try a.requestInfo()).body;
    const password = try Value.fromJson(body.get("password") orelse .null).toString(arena);
    const confirm = try Value.fromJson(body.get("passwordConfirm") orelse .null).toString(arena);
    const old = try Value.fromJson(body.get("oldPassword") orelse .null).toString(arena);
    if (record.isNew() or confirm.len != 0 or old.len != 0) try errors.field(arena, "password", validation.required(password.len == 0));
    if (record.isNew() or password.len != 0 or old.len != 0) {
        try errors.field(arena, "passwordConfirm", if (confirm.len == 0) validation.required(true) else if (!eq(confirm, password)) mismatch else null);
    } else if (confirm.len != 0) try errors.field(arena, "passwordConfirm", mismatch);
    if (!record.isNew() and !manage and (password.len != 0 or confirm.len != 0)) {
        const raw = original.getRaw("password");
        if (old.len == 0) {
            try errors.field(arena, "oldPassword", validation.required(true));
        } else if (raw != .password or !(@import("../tools/security/bcrypt.zig").verify(a.app.io(), old, raw.password.hash) catch false)) {
            try errors.field(arena, "oldPassword", validation.newError("validation_invalid_old_password", "Missing or invalid old password."));
        }
    }
}

fn upsert(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const c = try collection(a);
    if (c.isView()) return e.badRequestError("Unsupported collection type.", .none);
    const create = eq(e.method, "POST");
    const id = try e.pathValue("id");
    if (!create and id.len == 0) return e.notFoundError("", .none);
    _ = try a.requestInfo();
    const rule = if (create) c.create_rule else c.update_rule;
    if (rule == null and !a.hasSuperuserAuth()) return e.forbiddenError(restricted, .none);
    const record = if (create)
        Record.init(e.arena, a.app.io(), c) catch return error.Internal
    else
        records.findRecordById(a.app, e.arena, c, id) catch return e.notFoundError("", .none);
    loadBody(a, record) catch |err| return e.badRequestError("Failed to read the submitted data.", .{ .cause = err });
    const message = if (create) "Failed to create record" else "Failed to update record.";
    if (!a.hasSuperuserAuth() and (rule orelse @as(Bytes, "")).len != 0) {
        if (create) {
            if (!(createAllowed(a, record, rule orelse "") catch false)) return e.badRequestError(message, .none);
        } else {
            _ = fetch(a, c, id, rule) catch return e.notFoundError("", .none);
        }
    }
    var request: hooks.Single = .{ .api = a, .record = record, .manage = canManage(a, record) };
    const tags = [_]Bytes{ c.id, c.name };
    if (create) return hooks.trigger("on_record_create_request", &request, &tags, finishSave);
    try hooks.trigger("on_record_update_request", &request, &tags, finishSave);
}

fn finishSave(request: *hooks.Single) Event.Error!void {
    try saveRecord(request);
    try finishView(request);
    if (request.api.finalizer) |f| try f.run();
}

fn saveRecord(request: *hooks.Single) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    const message = if (record.isNew()) "Failed to create record" else "Failed to update record.";
    var failure: @import("../core/events.zig").Failure = .{};
    validateAuth(a, record, request.manage, &failure.errors) catch return error.Internal;
    if (failure.errors.filter() != null) return e.badRequestError(message, .{ .fields = failure.errors });
    @import("../core/db.zig").save(a.app, e.arena, .{ .record = record }, &failure) catch |err|
        return refused(e, message, &failure, err);
}

/// A file that a new record gets besides what was sent: the avatar of an OAuth2 account.
pub const Upload = struct { field: Bytes, file: *const @import("../tools/filesystem/file.zig") };

/// The internal create request of an OAuth2 sign up (processInternalRequest): the create rule, the hooks and the
/// validations of POST /records with `payload` as its body, without an answer.
pub fn createForOAuth2(a: *ApiEvent, c: *const Collection, payload: @import("../tools/json.zig").Object, upload: ?Upload) !*Record {
    const e = a.event;
    if (c.isView()) return e.badRequestError("Unsupported collection type.", .none);
    const cached = try a.requestInfo();
    if (c.create_rule == null and !a.hasSuperuserAuth()) return e.forbiddenError(restricted, .none);

    // The request of its own: its body, and no query or uploads.
    const saved = cached.*;
    defer cached.* = saved;
    cached.body = try payload.clone(e.arena);
    cached.query = &.{};
    cached.method = "POST";

    // A password that nobody knows, where none was sent; its plain text is not validated.
    const generated = c.isAuth() and !cached.body.contains("password");
    if (generated) {
        const text = try e.arena.alloc(u8, 30);
        try @import("../tools/security/random.zig").randomString(a.app.io(), text, @import("../tools/security/random.zig").default_alphabet);
        try cached.body.put(e.arena, "password", .{ .string = text });
        try cached.body.put(e.arena, "passwordConfirm", .{ .string = text });
    }

    const record = try Record.init(e.arena, a.app.io(), c);
    try loadBody(a, record);
    if (upload) |new| _ = try record.setIfFieldExists(new.field, .{ .files = try e.arena.dupe(@import("../core/value.zig").FileItem, &.{.{ .file = new.file }}) });
    if (generated) {
        const raw = record.getRaw("password");
        if (raw == .password) raw.password.plain = "";
    }

    const rule = c.create_rule orelse @as(Bytes, "");
    if (!a.hasSuperuserAuth() and rule.len != 0 and !(createAllowed(a, record, rule) catch false))
        return e.badRequestError("Failed to create record", .none);
    var request: hooks.Single = .{ .api = a, .record = record, .manage = canManage(a, record) };
    try hooks.trigger("on_record_create_request", &request, &.{ c.id, c.name }, saveRecord);
    if (request.record.isNew()) return error.RecordNotCreated;
    try enrich(a, &.{request.record});
    return request.record;
}
