// Ported from: core/external_auth_model.go (the proxy is a struct around its record)
//! `_externalAuths`.
const std = @import("std");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const origins = @import("auth_origin_model.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const RecordEvent = events.RecordEvent;
const RecordHook = events.RecordHook;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const query = @import("external_auth_query.zig");
const validation = @import("../tools/validation/validation.zig");

pub const collection_name = "_externalAuths";

/// The names of tools/auth.Providers.
pub const provider_names = [_]Bytes{
    "apple",
    "bitbucket",
    "box",
    "discord",
    "facebook",
    "gitea",
    "gitee",
    "github",
    "gitlab",
    "google",
    "instagram2",
    "kakao",
    "lark",
    "linear",
    "livechat",
    "mailcow",
    "microsoft",
    "monday",
    "notion",
    "oidc",
    "oidc2",
    "oidc3",
    "patreon",
    "planningcenter",
    "spotify",
    "strava",
    "trakt",
    "twitch",
    "twitter",
    "vk",
    "wakatime",
    "yandex",
};

pub const ExternalAuth = struct {
    record: *Record,

    pub fn init(app: App, arena: Allocator) !ExternalAuth {
        return .{ .record = try origins.newRecord(app, arena, collection_name) };
    }
    pub fn collectionRef(m: ExternalAuth) !Bytes {
        return m.record.getString("collectionRef");
    }
    pub fn setCollectionRef(m: ExternalAuth, value: Bytes) !void {
        return m.record.set("collectionRef", .{ .text = value });
    }
    pub fn recordRef(m: ExternalAuth) !Bytes {
        return m.record.getString("recordRef");
    }
    pub fn setRecordRef(m: ExternalAuth, value: Bytes) !void {
        return m.record.set("recordRef", .{ .text = value });
    }
    pub fn provider(m: ExternalAuth) !Bytes {
        return m.record.getString("provider");
    }
    pub fn setProvider(m: ExternalAuth, value: Bytes) !void {
        return m.record.set("provider", .{ .text = value });
    }
    pub fn providerId(m: ExternalAuth) !Bytes {
        return m.record.getString("providerId");
    }
    pub fn setProviderId(m: ExternalAuth, value: Bytes) !void {
        return m.record.set("providerId", .{ .text = value });
    }
    pub fn created(m: ExternalAuth) !DateTime {
        return m.record.getDateTime("created");
    }
    pub fn updated(m: ExternalAuth) !DateTime {
        return m.record.getDateTime("updated");
    }
    pub fn validate(m: ExternalAuth, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.validate(app, arena, .{ .record = m.record }, failure);
    }
    pub fn save(m: ExternalAuth, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.save(app, arena, .{ .record = m.record }, failure);
    }
};

pub fn bind(hooks: *events.Hooks) !void {
    try origins.recordRefHooks(hooks, collection_name);
    _ = try hooks.on_record_validate.bind(.{ .priority = 99, .tags = &.{collection_name}, .call = validateProvider });
    _ = try hooks.on_record_update_execute.bind(.{ .priority = 99, .call = clearOnVerified });
}

fn validateProvider(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    const provider = try e.record.getString("provider");
    if (validation.required(provider.len == 0) orelse if (@import("collection_model_auth_options.zig").isProvider(provider)) null else validation.membership(provider, &provider_names, false)) |issue| {
        e.failure.errors = .{};
        try e.failure.errors.field(e.arena, "provider", issue);
        return error.Validation;
    }
    return chain.next();
}

/// A record that becomes verified loses the external auths from before, and its tokens.
fn clearOnVerified(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    if (!e.record.collection.isAuth()) return chain.next();
    const old = try e.record.original();
    if (old.isNew() or old.verified() or !e.record.verified()) return chain.next();
    const Run = struct {
        e: *RecordEvent,
        chain: *RecordHook.Chain,

        fn run(r: @This(), app: App) anyerror!void {
            r.e.app = app;
            const found = try query.findAllByRecord(app, r.e.arena, r.e.record);
            if (found.len > 0) {
                try query.deleteAllByRecord(app, r.e.arena, r.e.record);
                try r.e.record.refreshTokenKey();
            }
            return r.chain.next();
        }
    };
    const original = e.app;
    defer e.app = original;
    try original.runInTransaction(Run{ .e = e, .chain = chain }, Run.run);
}

// Ported from: core/external_auth_model_test.go
const testing = std.testing;
const proxy_test = @import("proxy_test.zig");

fn fill(m: ExternalAuth) !void {
    try m.setProvider("gitlab");
    try m.setProviderId("test_id");
}

test "TestNewExternalAuth, the accessors and TestExternalAuthProxyRecord" {
    try proxy_test.accessors(ExternalAuth, collection_name, &.{
        .{ "collectionRef", ExternalAuth.collectionRef, ExternalAuth.setCollectionRef },
        .{ "recordRef", ExternalAuth.recordRef, ExternalAuth.setRecordRef },
        .{ "provider", ExternalAuth.provider, ExternalAuth.setProvider },
        .{ "providerId", ExternalAuth.providerId, ExternalAuth.setProviderId },
    });
}

test "TestExternalAuthPreValidate" {
    try proxy_test.preValidation(ExternalAuth, collection_name, fill);
}

test "TestExternalAuthValidateHook" {
    try proxy_test.refValidation(ExternalAuth, "provider", fill);
}

test "TestExternalAuthClearOnVerfiedUpgrade" {
    var t = try @import("test_app.zig").TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const cases = [_]struct { Bytes, bool, bool }{
        .{ "test@example.com", false, false },
        .{ "test@example.com", true, true },
        .{ "test3@example.com", false, false },
    };
    for (cases) |case| {
        const user = try proxy_test.find(&t, "users", case[0]);
        try testing.expectEqual(std.mem.eql(u8, case[0], "test3@example.com"), user.verified());
        const before = (try query.findAllByRecord(t.app, arena, user)).len;
        try testing.expect(before > 0);
        const old_key = try arena.dupe(u8, try user.tokenKey());
        if (case[1]) try user.setVerified(true);
        var failure: events.Failure = .{};
        try db.save(t.app, arena, .{ .record = user }, &failure);
        try testing.expectEqual(case[2], !std.mem.eql(u8, old_key, try user.tokenKey()));
        try testing.expectEqual(if (case[2]) 0 else before, (try query.findAllByRecord(t.app, arena, user)).len);
    }
}
