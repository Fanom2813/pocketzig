// Ported from: core/mfa_model.go (the proxy is a struct around its record. The hourly job
// "__pbMFACleanup__" is `mfa_query.deleteExpired`, which the caller schedules)
//! `_mfas`.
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
const query = @import("mfa_query.zig");

pub const collection_name = "_mfas";

pub const method_password = "password";
pub const method_oauth2 = "oauth2";
pub const method_otp = "otp";

pub const Mfa = struct {
    record: *Record,

    pub fn init(app: App, arena: Allocator) !Mfa {
        return .{ .record = try origins.newRecord(app, arena, collection_name) };
    }
    pub fn collectionRef(m: Mfa) !Bytes {
        return m.record.getString("collectionRef");
    }
    pub fn setCollectionRef(m: Mfa, value: Bytes) !void {
        return m.record.set("collectionRef", .{ .text = value });
    }
    pub fn recordRef(m: Mfa) !Bytes {
        return m.record.getString("recordRef");
    }
    pub fn setRecordRef(m: Mfa, value: Bytes) !void {
        return m.record.set("recordRef", .{ .text = value });
    }
    pub fn method(m: Mfa) !Bytes {
        return m.record.getString("method");
    }
    pub fn setMethod(m: Mfa, value: Bytes) !void {
        return m.record.set("method", .{ .text = value });
    }
    pub fn created(m: Mfa) !DateTime {
        return m.record.getDateTime("created");
    }
    pub fn updated(m: Mfa) !DateTime {
        return m.record.getDateTime("updated");
    }
    pub fn validate(m: Mfa, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.validate(app, arena, .{ .record = m.record }, failure);
    }
    pub fn save(m: Mfa, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.save(app, arena, .{ .record = m.record }, failure);
    }
    /// Whether it was created more than `max_elapsed` nanoseconds before `now`.
    pub fn hasExpired(m: Mfa, now: DateTime, max_elapsed: i128) !bool {
        return now.sub(try m.created()) > max_elapsed;
    }
};

pub fn bind(hooks: *events.Hooks) !void {
    try origins.recordRefHooks(hooks, collection_name);
    _ = try hooks.on_record_update.bind(.{ .priority = 99, .call = clearOnPasswordChange });
}

fn clearOnPasswordChange(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    try chain.next();
    if (!e.record.collection.isAuth() or !try origins.passwordChanged(e.record)) return;
    query.deleteAllByRecord(e.app, e.arena, e.record) catch |err| {
        e.failure.message = try e.arena.print("[{s}] failed to delete all previous MFAs for record \"{s}\": {t}", .{
            e.record.collection.name, e.record.id, err,
        });
        return err;
    };
}

// Ported from: core/mfa_model_test.go
const testing = std.testing;
const proxy_test = @import("proxy_test.zig");

fn fill(m: Mfa) !void {
    try m.setMethod("test123");
}

test "TestNewMFA, the accessors and TestMFAProxyRecord" {
    try proxy_test.accessors(Mfa, collection_name, &.{
        .{ "collectionRef", Mfa.collectionRef, Mfa.setCollectionRef },
        .{ "recordRef", Mfa.recordRef, Mfa.setRecordRef },
        .{ "method", Mfa.method, Mfa.setMethod },
    });
}

test "TestMFAPreValidate" {
    try proxy_test.preValidation(Mfa, collection_name, fill);
}

test "TestMFAValidateHook" {
    try proxy_test.refValidation(Mfa, "method", fill);
}

test "TestMFAHasExpired" {
    try proxy_test.expiry(Mfa);
}

test "TestMFAClearOnPasswordChange" {
    try proxy_test.clearOnChange(Mfa, query.findAllByRecord, struct {
        fn fillIt(m: Mfa, _: usize) !void {
            try m.setMethod(method_password);
        }
    }.fillIt, struct {
        fn change(record: *Record) !void {
            try record.setPassword("new_password_123");
        }
    }.change);
}
