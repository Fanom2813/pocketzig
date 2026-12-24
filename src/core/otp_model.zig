// Ported from: core/otp_model.go (the proxy is a struct around its record. The hourly job
// "__pbOTPCleanup__" is `otp_query.deleteExpired`, which the caller schedules)
//! `_otps`.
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
const query = @import("otp_query.zig");

pub const collection_name = "_otps";

pub const Otp = struct {
    record: *Record,

    pub fn init(app: App, arena: Allocator) !Otp {
        return .{ .record = try origins.newRecord(app, arena, collection_name) };
    }
    pub fn collectionRef(m: Otp) !Bytes {
        return m.record.getString("collectionRef");
    }
    pub fn setCollectionRef(m: Otp, value: Bytes) !void {
        return m.record.set("collectionRef", .{ .text = value });
    }
    pub fn recordRef(m: Otp) !Bytes {
        return m.record.getString("recordRef");
    }
    pub fn setRecordRef(m: Otp, value: Bytes) !void {
        return m.record.set("recordRef", .{ .text = value });
    }
    pub fn sentTo(m: Otp) !Bytes {
        return m.record.getString("sentTo");
    }
    pub fn setSentTo(m: Otp, value: Bytes) !void {
        return m.record.set("sentTo", .{ .text = value });
    }
    pub fn setPassword(m: Otp, plain: Bytes) !void {
        return m.record.setPassword(plain);
    }
    pub fn created(m: Otp) !DateTime {
        return m.record.getDateTime("created");
    }
    pub fn updated(m: Otp) !DateTime {
        return m.record.getDateTime("updated");
    }
    pub fn validate(m: Otp, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.validate(app, arena, .{ .record = m.record }, failure);
    }
    pub fn save(m: Otp, app: App, arena: Allocator, failure: *events.Failure) !void {
        try origins.preValidate(m.record, collection_name, failure);
        return db.save(app, arena, .{ .record = m.record }, failure);
    }
    /// Whether it was created more than `max_elapsed` nanoseconds before `now`.
    pub fn hasExpired(m: Otp, now: DateTime, max_elapsed: i128) !bool {
        return now.sub(try m.created()) > max_elapsed;
    }
};

pub fn bind(hooks: *events.Hooks) !void {
    try origins.recordRefHooks(hooks, collection_name);
    _ = try hooks.on_record_update_execute.bind(.{ .priority = 99, .call = clearOnTokenKeyChange });
}

/// Against hijacking: a new token key removes the record's OTPs.
fn clearOnTokenKeyChange(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    try chain.next();
    if (!e.record.collection.isAuth()) return;
    const old = try e.record.original();
    if (old.isNew() or std.mem.eql(u8, try old.tokenKey(), try e.record.tokenKey())) return;
    query.deleteAllByRecord(e.app, e.arena, e.record) catch |err| {
        e.failure.message = try e.arena.print("[{s}] failed to delete all previous OTPs for record \"{s}\": {t}", .{
            e.record.collection.name, e.record.id, err,
        });
        return err;
    };
}

// Ported from: core/otp_model_test.go
const testing = std.testing;
const proxy_test = @import("proxy_test.zig");

fn fill(m: Otp) !void {
    try m.setPassword("test123");
}

test "TestNewOTP, the accessors and TestOTPProxyRecord" {
    try proxy_test.accessors(Otp, collection_name, &.{
        .{ "collectionRef", Otp.collectionRef, Otp.setCollectionRef },
        .{ "recordRef", Otp.recordRef, Otp.setRecordRef },
        .{ "sentTo", Otp.sentTo, Otp.setSentTo },
    });
}

test "TestOTPPreValidate" {
    try proxy_test.preValidation(Otp, collection_name, fill);
}

test "TestOTPValidateHook" {
    try proxy_test.refValidation(Otp, "password", fill);
}

test "TestOTPHasExpired" {
    try proxy_test.expiry(Otp);
}

test "TestOTPClearOnTokenKeyChange" {
    try proxy_test.clearOnChange(Otp, query.findAllByRecord, struct {
        fn fillIt(m: Otp, _: usize) !void {
            try m.setPassword("123456");
        }
    }.fillIt, struct {
        fn change(record: *Record) !void {
            try record.refreshTokenKey();
        }
    }.change);
}
