// Ported from: core/auth_origin_model.go (the proxy is a struct around its record; NewAuthOrigin fails
// without the collection instead of making an invalid record)
// Partial port of: core/db.go (only validateCollectionId and validateRecordId)
//! `_authOrigins`, and the hooks of all records that point at another record with "collectionRef" and
//! "recordRef".
const std = @import("std");
const validation = @import("../tools/validation/validation.zig");
const expression = @import("../db/expression.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const query = @import("auth_origin_query.zig");
const App = @import("App.zig");
const Record = @import("Record.zig");
const RecordEvent = events.RecordEvent;
const RecordHook = events.RecordHook;
const CollectionEvent = events.CollectionEvent;
const CollectionHook = events.CollectionHook;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const collection_name = "_authOrigins";

pub const AuthOrigin = struct {
    record: *Record,

    pub fn init(app: App, arena: Allocator) !AuthOrigin {
        return .{ .record = try newRecord(app, arena, collection_name) };
    }
    pub fn collectionRef(m: AuthOrigin) !Bytes {
        return m.record.getString("collectionRef");
    }
    pub fn setCollectionRef(m: AuthOrigin, id: Bytes) !void {
        return m.record.set("collectionRef", .{ .text = id });
    }
    pub fn recordRef(m: AuthOrigin) !Bytes {
        return m.record.getString("recordRef");
    }
    pub fn setRecordRef(m: AuthOrigin, id: Bytes) !void {
        return m.record.set("recordRef", .{ .text = id });
    }
    pub fn fingerprint(m: AuthOrigin) !Bytes {
        return m.record.getString("fingerprint");
    }
    pub fn setFingerprint(m: AuthOrigin, value: Bytes) !void {
        return m.record.set("fingerprint", .{ .text = value });
    }
    pub fn created(m: AuthOrigin) !DateTime {
        return m.record.getDateTime("created");
    }
    pub fn updated(m: AuthOrigin) !DateTime {
        return m.record.getDateTime("updated");
    }
    pub fn validate(m: AuthOrigin, app: App, arena: Allocator, failure: *events.Failure) !void {
        try preValidate(m.record, collection_name, failure);
        return db.validate(app, arena, .{ .record = m.record }, failure);
    }
    pub fn save(m: AuthOrigin, app: App, arena: Allocator, failure: *events.Failure) !void {
        try preValidate(m.record, collection_name, failure);
        return db.save(app, arena, .{ .record = m.record }, failure);
    }
};

/// A blank record of a system collection, read from the database into `arena`.
pub fn newRecord(app: App, arena: Allocator, name: Bytes) !*Record {
    return Record.init(arena, app.io(), try collections.findByNameOrId(app, arena, name));
}

/// PreValidate of the proxies.
pub fn preValidate(record: *const Record, name: Bytes, failure: *events.Failure) !void {
    if (std.mem.eql(u8, record.collection.name, name)) return;
    failure.message = "missing or invalid ProxyRecord";
    return error.InvalidProxyRecord;
}

pub fn bind(hooks: *events.Hooks) !void {
    try recordRefHooks(hooks, collection_name);
    _ = try hooks.on_record_update.bind(.{ .priority = 99, .call = clearOnPasswordChange });
}

fn clearOnPasswordChange(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
    try chain.next();
    if (!e.record.collection.isAuth() or !try passwordChanged(e.record)) return;
    query.deleteAllByRecord(e.app, e.arena, e.record) catch |err| std.log.warn(
        "Failed to delete all previous auth origin fingerprints of record {s} ({s}): {t}",
        .{ e.record.id, e.record.collection.id, err },
    );
}

/// Whether the "password:hash" of the record differs from the one it was loaded with.
pub fn passwordChanged(record: *const Record) !bool {
    const old = try (try record.original()).getString("password:hash");
    return !std.mem.eql(u8, old, try record.getString("password:hash"));
}

fn check(app: App, arena: Allocator, record: *Record, failure: *events.Failure) !void {
    const collection_id = try record.getString("collectionRef");
    if (validation.required(collection_id.len == 0) orelse try collectionIssue(app, arena, collection_id)) |issue| {
        return refuse(arena, failure, "collectionRef", issue);
    }
    const record_id = try record.getString("recordRef");
    if (validation.required(record_id.len == 0) orelse try recordIssue(app, arena, collection_id, record_id)) |issue| {
        return refuse(arena, failure, "recordRef", issue);
    }
}

fn refuse(arena: Allocator, failure: *events.Failure, name: Bytes, issue: validation.Error) !void {
    failure.errors = .{};
    try failure.errors.field(arena, name, issue);
    return error.Validation;
}

/// validateCollectionId for auth collections.
fn collectionIssue(app: App, arena: Allocator, id: Bytes) !?validation.Error {
    const found = collections.findByNameOrId(app, arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (found) |c| if (std.mem.eql(u8, c.id, id)) {
        return if (c.isAuth()) null else validation.newError("validation_invalid_collection_type", "Invalid collection type - must be auth.");
    };
    return validation.newError("validation_invalid_collection_id", "Missing or invalid collection.");
}

/// validateRecordId.
fn recordIssue(app: App, arena: Allocator, collection_id: Bytes, id: Bytes) !?validation.Error {
    const collection = collections.findByNameOrId(app, arena, collection_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return validation.newError("validation_invalid_collection", "Missing or invalid collection."),
    };
    _ = record_query.findRecordById(app, arena, collection, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return validation.newError("validation_invalid_record", "Missing or invalid record."),
    };
    return null;
}

/// recordRefHooks for the auth collections: the refs of the records of `name` are validated, and the
/// records go with what they point at.
pub fn recordRefHooks(hooks: *events.Hooks, comptime name: Bytes) !void {
    const Impl = struct {
        fn validate(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
            try check(e.app, e.arena, e.record, e.failure);
            return chain.next();
        }

        fn collectionDelete(_: ?*anyopaque, e: *CollectionEvent, chain: *CollectionHook.Chain) anyerror!void {
            const c = e.collection;
            if (std.mem.eql(u8, c.name, name) or !c.isAuth()) return chain.next();
            const Run = struct {
                e: *CollectionEvent,
                chain: *CollectionHook.Chain,

                fn run(r: @This(), tx: App) anyerror!void {
                    r.e.app = tx;
                    try r.chain.next();
                    try deleteWhere(tx, r.e.arena, name, &.{
                        .{ .hash = &.{expression.field("collectionRef", r.e.collection.id)} },
                    }, r.e.failure);
                }
            };
            const original = e.app;
            defer e.app = original;
            try original.runInTransaction(Run{ .e = e, .chain = chain }, Run.run);
        }

        fn recordDelete(_: ?*anyopaque, e: *RecordEvent, chain: *RecordHook.Chain) anyerror!void {
            const c = e.record.collection;
            if (std.mem.eql(u8, c.name, name) or !c.isAuth()) return chain.next();
            const Run = struct {
                e: *RecordEvent,
                chain: *RecordHook.Chain,

                fn run(r: @This(), tx: App) anyerror!void {
                    r.e.app = tx;
                    try r.chain.next();
                    try deleteWhere(tx, r.e.arena, name, &.{.{ .hash = &.{
                        expression.field("collectionRef", r.e.record.collection.id),
                        expression.field("recordRef", r.e.record.id),
                    } }}, r.e.failure);
                }
            };
            const original = e.app;
            defer e.app = original;
            try original.runInTransaction(Run{ .e = e, .chain = chain }, Run.run);
        }
    };
    _ = try hooks.on_record_validate.bind(.{ .priority = 99, .tags = &.{name}, .call = Impl.validate });
    _ = try hooks.on_collection_delete_execute.bind(.{ .priority = 99, .call = Impl.collectionDelete });
    _ = try hooks.on_record_delete_execute.bind(.{ .priority = 99, .call = Impl.recordDelete });
}

fn deleteWhere(app: App, arena: Allocator, name: Bytes, where: []const expression.Expression, failure: *events.Failure) !void {
    const collection = try collections.findByNameOrId(app, arena, name);
    for (try record_query.findAllRecords(app, arena, collection, where)) |record| {
        try db.delete(app, arena, .{ .record = record }, failure);
    }
}

// Ported from: core/auth_origin_model_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;
const proxy_test = @import("proxy_test.zig");

test "TestNewAuthOrigin, the accessors and TestAuthOriginProxyRecord" {
    try proxy_test.accessors(AuthOrigin, collection_name, &.{
        .{ "recordRef", AuthOrigin.recordRef, AuthOrigin.setRecordRef },
        .{ "collectionRef", AuthOrigin.collectionRef, AuthOrigin.setCollectionRef },
        .{ "fingerprint", AuthOrigin.fingerprint, AuthOrigin.setFingerprint },
    });
}

test "TestAuthOriginPreValidate" {
    try proxy_test.preValidation(AuthOrigin, collection_name, struct {
        fn fill(m: AuthOrigin) !void {
            try m.setFingerprint("abc");
        }
    }.fill);
}

test "TestAuthOriginValidateHook" {
    try proxy_test.refValidation(AuthOrigin, "fingerprint", struct {
        fn fill(m: AuthOrigin) !void {
            try m.setFingerprint("abc");
        }
    }.fill);
}

test "TestAuthOriginPasswordChangeDeletion" {
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "users", "test@example.com", &.{} },
        .{ "_superusers", "test2@example.com", &.{ "5798yh833k6w6w0", "ic55o70g4f8pcl4", "dmy260k6ksjr4ib" } },
        .{ "clients", "test@example.com", &.{"9r2j0m74260ur8i"} },
    };
    for (cases) |case| {
        var t = try TestApp.init();
        defer t.deinit();
        const arena = t.arena.allocator();
        const record = try proxy_test.find(&t, case[0], case[1]);
        var deleted: proxy_test.Deleted = .{};
        _ = try t.app.hooks().on_record_delete.bind(deleted.handler());
        try record.setPassword("new_password_123");
        var failure: events.Failure = .{};
        try db.save(t.app, arena, .{ .record = record }, &failure);
        try deleted.expect(case[2]);
    }
}
