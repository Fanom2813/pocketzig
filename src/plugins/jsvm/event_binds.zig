// Partial port of: core/events.go (the fields of the request events as scripts have them; the ones that are plain
// values are in the table of http_binds.zig), tools/auth/base_provider.go (the getters)
//! What the request events have besides the plain fields: the realtime client and message, settings, batch,
//! collections, file and OAuth2 values. What a script gets as plain objects is read back when it calls `next`.
const std = @import("std");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const http = @import("http_binds.zig");
const app_binds = @import("app_binds.zig");
const subscription_binds = @import("subscription_binds.zig");
const request_hooks = @import("../../apis/request_hooks.zig");
const sign_in = @import("../../apis/record_auth_events.zig");
const events = @import("../../core/events.zig");
const json = @import("../../tools/json.zig");
const Message = @import("../../tools/subscriptions/Message.zig");
const Provider = @import("../../tools/auth/Provider.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Held = http.Held;

/// What one handler was given as plain objects.
pub const Lent = struct {
    /// `settings` of a list, `newSettings` of an update.
    settings: Value = .undef,
    create_data: Value = .undef,
    collections_data: Value = .undef,
    user: Value = .undef,
    batch: Value = .undef,

    pub fn deinit(lent: *Lent, engine: *Engine) void {
        inline for (@typeInfo(Lent).@"struct".field_names) |name| engine.free(@field(lent, name));
        lent.* = .{};
    }
};

const ProviderRef = struct { provider: *const Provider };

pub const Classes = struct {
    message: Engine.Class(events.RealtimeMessageEvent),
    provider: Engine.Class(ProviderRef),
};

/// `class` is that of the request events.
pub fn bind(engine: *Engine, class: Engine.Class(Held)) !Classes {
    const message = try engine.defineClass(events.RealtimeMessageEvent, "Message");
    try engine.property(message, "name", P.name, P.setName);
    try engine.property(message, "data", P.data, P.setData);
    const provider = try engine.defineClass(ProviderRef, "Provider");
    inline for (.{
        .{ "order", P.order },             .{ "displayName", P.displayName }, .{ "logo", P.logo },
        .{ "pkce", P.pkce },               .{ "scopes", P.scopes },           .{ "clientId", P.clientId },
        .{ "clientSecret", P.clientSecret }, .{ "redirectURL", P.redirectUrl }, .{ "authURL", P.authUrl },
        .{ "tokenURL", P.tokenUrl },       .{ "userInfoURL", P.userInfoUrl }, .{ "extra", P.extra },
    }) |item| try engine.method(provider, item[0], item[1]);
    try engine.method(class, "tags", E.tags);
    try engine.property(class, "client", E.client, null);
    try engine.property(class, "message", E.message, null);
    try engine.property(class, "subscriptions", E.subscriptions, E.setSubscriptions);
    try engine.property(class, "idleTimeout", E.idleTimeout, E.setIdleTimeout);
    try engine.property(class, "maxTimeout", E.maxTimeout, E.setMaxTimeout);
    try engine.property(class, "settings", E.settings, E.setSettings);
    try engine.property(class, "newSettings", E.settings, E.setSettings);
    try engine.property(class, "oldSettings", E.oldSettings, null);
    try engine.property(class, "createData", E.createData, E.setCreateData);
    try engine.property(class, "collectionsData", E.collectionsData, E.setCollectionsData);
    try engine.property(class, "collections", E.collections, null);
    try engine.property(class, "batch", E.batch, null);
    try engine.property(class, "fileField", E.fileField, null);
    try engine.property(class, "thumbError", E.thumbError, null);
    try engine.property(class, "providerClient", E.providerClient, null);
    try engine.property(class, "oAuth2User", E.oAuth2User, null);
    return .{ .message = message, .provider = provider };
}

const P = struct {
    fn name(event: *events.RealtimeMessageEvent, _: *Call) Bytes {
        return event.message.name;
    }
    fn data(event: *events.RealtimeMessageEvent, call: *Call) !Value {
        return call.engine.newBytes(event.message.data);
    }
    // A message is shared and never changes: a changed one is another, which ends with the event's arena.
    fn setName(event: *events.RealtimeMessageEvent, _: *Call, value: Bytes) !void {
        event.message = try Message.create(event.arena, value, event.message.data);
    }
    fn setData(event: *events.RealtimeMessageEvent, call: *Call, value: Value) !void {
        const bytes = try http.bytesOf(call.engine, event.arena, value);
        event.message = try Message.create(event.arena, event.message.name, bytes);
    }

    fn order(ref: *ProviderRef, _: *Call) u8 {
        return ref.provider.order;
    }
    fn displayName(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.display_name;
    }
    fn logo(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.logo;
    }
    fn pkce(ref: *ProviderRef, _: *Call) bool {
        return ref.provider.pkce;
    }
    fn scopes(ref: *ProviderRef, _: *Call) []const Bytes {
        return ref.provider.scopes;
    }
    fn clientId(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.client_id;
    }
    fn clientSecret(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.client_secret;
    }
    fn redirectUrl(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.redirect_url;
    }
    fn authUrl(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.auth_url;
    }
    fn tokenUrl(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.token_url;
    }
    fn userInfoUrl(ref: *ProviderRef, _: *Call) Bytes {
        return ref.provider.user_info_url;
    }
    fn extra(ref: *ProviderRef, call: *Call) !Value {
        return call.engine.fromJson(.{ .object = ref.provider.extra });
    }
};

/// The names that Go has for the fields of a user.
const user_texts = [_]struct { [:0]const u8, []const u8 }{
    .{ "id", "id" },                     .{ "name", "name" },                 .{ "username", "username" },
    .{ "email", "email" },               .{ "avatarURL", "avatar_url" },      .{ "accessToken", "access_token" },
    .{ "refreshToken", "refresh_token" },
};

const E = struct {
    fn tags(held: *Held, call: *Call) !?[]const Bytes {
        return http.tagsOf(held, call.arena);
    }

    /// The client of the three realtime events.
    fn client(held: *Held, call: *Call) !Value {
        const found = if (http.eventOf(held, request_hooks.RealtimeConnect)) |event|
            event.client
        else if (http.eventOf(held, request_hooks.RealtimeSubscribe)) |event|
            event.client
        else if (http.eventOf(held, events.RealtimeMessageEvent)) |event|
            event.client
        else
            return .undef;
        return subscription_binds.wrap(call, found);
    }

    fn message(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, events.RealtimeMessageEvent) orelse return .undef;
        return call.engine.wrap(bindings.State.of(call.engine).http.classes.extra.message, event);
    }

    fn subscriptions(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.RealtimeSubscribe) orelse return .undef;
        const result = try call.engine.newArray();
        errdefer call.engine.free(result);
        for (event.subscriptions, 0..) |topic, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            try call.engine.setIndex(result, index, try call.engine.newString(topic));
        }
        return result;
    }
    fn setSubscriptions(held: *Held, call: *Call, value: Value) !void {
        const event = http.eventOf(held, request_hooks.RealtimeSubscribe) orelse return;
        const count: u32 = if (value.isNil()) 0 else try call.engine.length(value);
        if (count > 1 << 22) return error.TooLarge;
        const topics = try held.e.arena.alloc(Bytes, count);
        for (topics, 0..) |*topic, i| {
            const item = try call.engine.getIndex(value, @intCast(i)); // below the u32 count
            defer call.engine.free(item);
            topic.* = try call.engine.string(held.e.arena, item);
        }
        event.subscriptions = topics;
    }

    /// Go's time.Duration: nanoseconds.
    fn idleTimeout(held: *Held, _: *Call) Value {
        const event = http.eventOf(held, request_hooks.RealtimeConnect) orelse return .undef;
        return .integer(std.math.lossyCast(i64, event.idle_timeout.nanoseconds));
    }
    fn setIdleTimeout(held: *Held, _: *Call, value: i64) void {
        const event = http.eventOf(held, request_hooks.RealtimeConnect) orelse return;
        event.idle_timeout = .{ .nanoseconds = value };
    }
    fn maxTimeout(held: *Held, _: *Call) Value {
        const event = http.eventOf(held, request_hooks.RealtimeConnect) orelse return .undef;
        return .integer(std.math.lossyCast(i64, event.max_timeout.nanoseconds));
    }
    fn setMaxTimeout(held: *Held, _: *Call, value: i64) void {
        const event = http.eventOf(held, request_hooks.RealtimeConnect) orelse return;
        event.max_timeout = .{ .nanoseconds = value };
    }

    fn settings(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.Settings) orelse return .undef;
        if (held.lent.settings.isUndefined())
            held.lent.settings = try app_binds.wrapSettings(call.engine, held.e.arena, event.settings.*);
        return call.engine.dup(held.lent.settings);
    }
    fn setSettings(held: *Held, call: *Call, value: Value) !void {
        if (http.eventOf(held, request_hooks.Settings) == null) return;
        if (!value.isObject()) return error.ExpectedObject;
        replace(call.engine, &held.lent.settings, value);
    }
    fn oldSettings(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.Settings) orelse return .undef;
        const current = event.api.app.settings();
        defer current.release();
        return app_binds.wrapSettings(call.engine, held.e.arena, try current.value.clone(held.e.arena));
    }

    fn createData(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, sign_in.WithOAuth2) orelse return .undef;
        if (held.lent.create_data.isUndefined())
            held.lent.create_data = try call.engine.fromJson(.{ .object = event.create_data });
        return call.engine.dup(held.lent.create_data);
    }
    fn setCreateData(held: *Held, call: *Call, value: Value) !void {
        if (http.eventOf(held, sign_in.WithOAuth2) == null) return;
        if (!value.isObject()) return error.ExpectedObject;
        replace(call.engine, &held.lent.create_data, value);
    }

    fn collectionsData(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.Import) orelse return .undef;
        if (held.lent.collections_data.isUndefined())
            held.lent.collections_data = try call.engine.fromJson(.{ .array = event.items });
        return call.engine.dup(held.lent.collections_data);
    }
    fn setCollectionsData(held: *Held, call: *Call, value: Value) !void {
        if (http.eventOf(held, request_hooks.Import) == null) return;
        if (!value.isArray()) return error.ExpectedArray;
        replace(call.engine, &held.lent.collections_data, value);
    }

    /// The collections of the page. The answer is made of the rows, so changing these does not change it.
    fn collections(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.Collections) orelse return .undef;
        const arena = held.e.arena;
        const result = try call.engine.newArray();
        errdefer call.engine.free(result);
        var index: u32 = 0;
        for (event.result.items) |row| {
            const parsed = try json.parse(arena, row, .{});
            const id = parsed.get("id") orelse continue;
            if (id != .string) continue;
            const found = event.api.collections.find(id.string) orelse continue;
            try call.engine.setIndex(result, index, try bindings.wrapCollection(call.engine, arena, found));
            index += 1;
        }
        return result;
    }

    fn batch(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.Batch) orelse return .undef;
        if (!held.lent.batch.isUndefined()) return call.engine.dup(held.lent.batch);
        const engine = call.engine;
        const result = try engine.newArray();
        errdefer engine.free(result);
        for (event.requests, 0..) |request, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            const item = try engine.newObject();
            {
                errdefer engine.free(item);
                try engine.defineField(item, "method", try engine.newString(request.method));
                try engine.defineField(item, "url", try engine.newString(request.url));
                const headers = try engine.newObject();
                {
                    errdefer engine.free(headers);
                    for (request.headers) |pair| try engine.defineField(headers, pair.key, try engine.newString(pair.value));
                }
                try engine.defineField(item, "headers", headers);
                try engine.defineField(item, "body", try engine.fromJson(.{ .object = request.body }));
            }
            try engine.setIndex(result, index, item);
        }
        held.lent.batch = engine.dup(result);
        return result;
    }

    fn fileField(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.FileDownload) orelse return .undef;
        return bindings.fieldObject(call.engine, held.e.arena, event.field);
    }
    fn thumbError(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, request_hooks.FileDownload) orelse return .undef;
        const err = event.thumb_error orelse return .nil;
        return call.engine.newGoError(err, bindings.errorText(err) orelse @errorName(err));
    }

    fn providerClient(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, sign_in.WithOAuth2) orelse return .undef;
        const ref = try held.e.arena.create(ProviderRef);
        ref.* = .{ .provider = event.provider };
        return call.engine.wrap(bindings.State.of(call.engine).http.classes.extra.provider, ref);
    }

    fn oAuth2User(held: *Held, call: *Call) !Value {
        const event = http.eventOf(held, sign_in.WithOAuth2) orelse return .undef;
        if (!held.lent.user.isUndefined()) return call.engine.dup(held.lent.user);
        const engine = call.engine;
        const result = try engine.newObject();
        errdefer engine.free(result);
        inline for (user_texts) |item| try engine.defineField(result, item[0], try engine.newString(@field(event.user, item[1])));
        try engine.defineField(result, "avatarUrl", try engine.newString(event.user.avatar_url));
        try engine.defineField(result, "rawUser", try engine.fromJson(.{ .object = event.user.raw_user }));
        try engine.defineField(result, "expiry", try bindings.fromStored(engine, held.e.arena, .{ .date = event.user.expiry }));
        held.lent.user = engine.dup(result);
        return result;
    }
};

fn replace(engine: *Engine, slot: *Value, value: Value) void {
    const old = slot.*;
    slot.* = engine.dup(value);
    engine.free(old);
}

fn text(engine: *Engine, arena: Allocator, object: Value, name: Bytes) !Bytes {
    const value = try engine.get(object, name);
    defer engine.free(value);
    return if (value.isNil()) "" else engine.string(arena, value);
}

/// Takes what the script changed, before the handlers after it and the action run.
pub fn apply(held: *Held, call: *Call) !void {
    const engine = call.engine;
    const arena = held.e.arena;
    const lent = &held.lent;
    if (!lent.settings.isUndefined()) if (http.eventOf(held, request_hooks.Settings)) |event| {
        var next = try event.settings.clone(arena);
        try next.read(arena, .{ .object = try engine.fieldsJson(arena, lent.settings, 0) });
        event.settings.* = next;
    };
    if (!lent.create_data.isUndefined()) if (http.eventOf(held, sign_in.WithOAuth2)) |event| {
        const read = try engine.toJson(arena, lent.create_data);
        if (read == .object) event.create_data = read.object;
    };
    if (!lent.user.isUndefined()) if (http.eventOf(held, sign_in.WithOAuth2)) |event| {
        inline for (user_texts) |item| @field(event.user, item[1]) = try text(engine, arena, lent.user, item[0]);
        const raw = try engine.get(lent.user, "rawUser");
        defer engine.free(raw);
        const read = try engine.toJson(arena, raw);
        if (read == .object) event.user.raw_user = read.object;
    };
    if (!lent.collections_data.isUndefined()) if (http.eventOf(held, request_hooks.Import)) |event| {
        const read = try engine.toJson(arena, lent.collections_data);
        if (read == .array) event.items = read.array;
    };
    if (!lent.batch.isUndefined()) if (http.eventOf(held, request_hooks.Batch)) |event| {
        const count = try engine.length(lent.batch);
        if (count > 1 << 22) return error.TooLarge;
        const requests = try arena.alloc(std.meta.Elem(@TypeOf(event.requests)), count);
        for (requests, 0..) |*request, i| {
            const item = try engine.getIndex(lent.batch, @intCast(i)); // below the u32 count
            defer engine.free(item);
            // The uploaded files stay with the request at their place.
            request.* = if (i < event.requests.len) event.requests[i] else .{};
            request.method = try text(engine, arena, item, "method");
            request.url = try text(engine, arena, item, "url");
            const body = try engine.get(item, "body");
            defer engine.free(body);
            const read = try engine.toJson(arena, body);
            request.body = if (read == .object) read.object else .empty;
            const headers = try engine.get(item, "headers");
            defer engine.free(headers);
            if (!headers.isObject()) {
                request.headers = &.{};
                continue;
            }
            const names = try engine.ownKeys(arena, headers);
            const pairs = try arena.alloc(std.meta.Elem(@TypeOf(request.headers)), names.len);
            for (names, pairs) |header, *pair| pair.* = .{ .key = header, .value = try text(engine, arena, headers, header) };
            request.headers = pairs;
        }
        event.requests = requests;
    };
}
