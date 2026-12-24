// Partial port of: core/db_connect.go (missing: DBConnect hook of the app config, goes with the App)
//! The only file that calls `sqlite3_*`.
//!
//! A `Connection` has no mutex (NOMUTEX): one caller uses it at a time. It may move between
//! threads when the handover synchronizes, as the pool's does.
const std = @import("std");
const c = @import("c");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;

pub const Error = error{
    /// "database is locked"
    Busy,
    /// "database table is locked"
    Locked,
    Constraint,
    /// The cancel flag of the connection was set.
    Interrupted,
    /// The query ran longer than `Connection.timeout`.
    Timeout,
    OutOfMemory,
    /// The number of values does not fit the placeholders.
    Range,
    /// SQLite rolled the transaction back by itself; nothing more may run in it.
    TransactionAborted,
    /// `prepare` takes one statement; `exec` takes several.
    MultipleStatements,
    EmptySql,
    Sqlite,
};

/// A copy of an error message that outlives the connection's next call.
pub const Diagnostic = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buffer[0..d.len];
    }

    /// As Go's driver (modernc.org/sqlite) writes it: "<text of the code>: <message> (<code>)".
    pub fn setSqlite(d: *Diagnostic, rc: c_int, text: []const u8) void {
        const kind = std.mem.span(c.sqlite3_errstr(rc));
        const busy: []const u8 = if (rc == c.SQLITE_BUSY) " (SQLITE_BUSY)" else "";
        var writer: std.Io.Writer = .fixed(&d.buffer);
        // A message that is too long is cut.
        if (std.mem.eql(u8, kind, text)) {
            writer.print("{s} ({d}){s}", .{ kind, rc, busy }) catch {};
        } else writer.print("{s}: {s} ({d}){s}", .{ kind, text, rc, busy }) catch {};
        d.len = writer.end;
    }

    pub fn set(d: *Diagnostic, text: []const u8) void {
        d.len = @min(text.len, d.buffer.len);
        @memcpy(d.buffer[0..d.len], text[0..d.len]);
    }
};

pub const Options = struct {
    busy_timeout_ms: u31 = 10_000,
    cache_size_kib: u31 = 32_000,
    /// Longest time of one query, from its first step to `finish`. Waiting on a locked
    /// database is not covered: that is `busy_timeout_ms`.
    timeout: ?Io.Duration = null,
    /// Limit of the prepared statement cache.
    statement_limit: u32 = 128,
};

/// SQLite takes its memory from mimalloc, as everything else does.
const memory = struct {
    fn alloc(size: c_int) callconv(.c) ?*anyopaque {
        return c.mi_malloc(@intCast(size)); // SQLite asks for 1 byte or more
    }
    fn realloc(pointer: ?*anyopaque, size: c_int) callconv(.c) ?*anyopaque {
        return c.mi_realloc(pointer, @intCast(size)); // as in `alloc`
    }
    fn usableSize(pointer: ?*anyopaque) callconv(.c) c_int {
        return std.math.lossyCast(c_int, c.mi_usable_size(pointer));
    }
    fn roundUp(size: c_int) callconv(.c) c_int {
        return (size +| 7) & ~@as(c_int, 7);
    }
    fn init(_: ?*anyopaque) callconv(.c) c_int {
        return c.SQLITE_OK;
    }
    fn shutdown(_: ?*anyopaque) callconv(.c) void {}

    const methods: c.sqlite3_mem_methods = .{
        .xMalloc = alloc,
        .xFree = c.mi_free,
        .xRealloc = realloc,
        .xSize = usableSize,
        .xRoundup = roundUp,
        .xInit = init,
        .xShutdown = shutdown,
        .pAppData = null,
    };
};

const Start = enum(u8) { none, running, done, failed };
var start: std.atomic.Value(Start) = .init(.none);

/// Once for the program: `sqlite3_config` must come before anything else, and from one thread. OMIT_AUTOINIT leaves
/// `sqlite3_initialize` to us.
fn initialize() Error!void {
    if (start.load(.acquire) == .none and start.cmpxchgStrong(.none, .running, .acquire, .monotonic) == null) {
        const ok = c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &memory.methods) == c.SQLITE_OK and c.sqlite3_initialize() == c.SQLITE_OK;
        start.store(if (ok) .done else .failed, .release);
    }
    while (true) switch (start.load(.acquire)) {
        .none, .running => std.atomic.spinLoopHint(), // another thread is at it, for microseconds
        .done => return,
        .failed => return error.Sqlite,
    };
}

pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    db: *c.sqlite3,
    cache: std.StringHashMapUnmanaged(*Statement) = .empty,
    /// Cached statements, the most recently used first.
    used: std.DoublyLinkedList = .{},
    statement_limit: u32,
    timeout: ?Io.Duration,
    /// When set and true, the running query stops with `error.Interrupted`.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Set by the owner of a transaction, so that nothing runs outside it after an automatic rollback.
    expect_transaction: bool = false,
    /// Free for the owner; the pool keeps its slot number here.
    owner_index: u32 = 0,
    deadline: ?Io.Timestamp = null,
    stopped: ?Error = null,
    last_error: Diagnostic = .{},

    /// Opens with the pragmas of PocketBase. The result is owned by the caller: `close` it.
    pub fn open(gpa: Allocator, io: Io, path: []const u8, options: Options) Error!*Connection {
        try initialize();

        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);

        const conn = try gpa.create(Connection);
        errdefer gpa.destroy(conn);

        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX | c.SQLITE_OPEN_EXRESCODE;
        const rc = c.sqlite3_open_v2(path_z.ptr, &db, flags, null);
        // A handle comes back also on most failures.
        errdefer _ = c.sqlite3_close_v2(db);
        if (rc != c.SQLITE_OK) return errorOf(rc);

        conn.* = .{
            .gpa = gpa,
            .io = io,
            .db = db.?, // SQLITE_OK comes with a handle.
            .statement_limit = options.statement_limit,
            .timeout = null,
        };

        // busy_timeout must be first, so that the switch to WAL waits for other connections.
        var buffer: [64]u8 = undefined;
        try conn.pragma(&buffer, "PRAGMA busy_timeout({d})", .{options.busy_timeout_ms});
        try conn.pragma(&buffer, "PRAGMA journal_mode(WAL)", .{});
        try conn.pragma(&buffer, "PRAGMA journal_size_limit(200000000)", .{});
        try conn.pragma(&buffer, "PRAGMA synchronous(NORMAL)", .{});
        try conn.pragma(&buffer, "PRAGMA foreign_keys(ON)", .{});
        try conn.pragma(&buffer, "PRAGMA temp_store(MEMORY)", .{});
        try conn.pragma(&buffer, "PRAGMA cache_size(-{d})", .{options.cache_size_kib});
        if (c.sqlite3_db_config(conn.db, c.SQLITE_DBCONFIG_DEFENSIVE, @as(c_int, 1), @as(?*c_int, null)) != c.SQLITE_OK) {
            return error.Sqlite;
        }

        conn.timeout = options.timeout;
        c.sqlite3_progress_handler(conn.db, 1000, progress, conn);
        return conn;
    }

    fn pragma(conn: *Connection, buffer: []u8, comptime format: []const u8, args: anytype) Error!void {
        const sql = std.fmt.bufPrint(buffer, format, args) catch unreachable; // constant texts and two integers
        try conn.runScript(sql, &.{});
    }

    /// Every statement must be finished.
    pub fn close(conn: *Connection) void {
        while (conn.used.first) |node| {
            const statement: *Statement = @alignCast(@fieldParentPtr("node", node));
            std.debug.assert(!statement.in_use);
            conn.evict(statement);
        }
        conn.cache.deinit(conn.gpa);
        _ = c.sqlite3_close_v2(conn.db);
        conn.gpa.destroy(conn);
    }

    /// A statement from the cache, or a new one when the cached one is in use. `finish` it.
    pub fn prepare(conn: *Connection, sql: []const u8) Error!*Statement {
        if (conn.cache.get(sql)) |statement| {
            if (!statement.in_use) {
                conn.used.remove(&statement.node);
                conn.used.prepend(&statement.node);
                statement.in_use = true;
                return statement;
            }
            return conn.create(sql, false);
        }

        if (conn.cache.count() >= conn.statement_limit) conn.evictOldest();
        const room = conn.cache.count() < conn.statement_limit;
        const statement = try conn.create(sql, room);
        errdefer statement.destroy();
        if (room) {
            try conn.cache.put(conn.gpa, statement.sql, statement);
            conn.used.prepend(&statement.node);
        }
        return statement;
    }

    fn create(conn: *Connection, sql: []const u8, cached: bool) Error!*Statement {
        const length = std.math.cast(c_int, sql.len) orelse return error.Sqlite;
        const statement = try conn.gpa.create(Statement);
        errdefer conn.gpa.destroy(statement);
        const key = try conn.gpa.dupe(u8, sql);
        errdefer conn.gpa.free(key);

        var handle: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        const flags: c_uint = if (cached) c.SQLITE_PREPARE_PERSISTENT else 0;
        const rc = c.sqlite3_prepare_v3(conn.db, key.ptr, length, flags, &handle, &tail);
        if (rc != c.SQLITE_OK) return conn.fail(rc);
        errdefer _ = c.sqlite3_finalize(handle);
        const prepared = handle orelse return error.EmptySql;
        if (!isBlank(key[@intFromPtr(tail) - @intFromPtr(key.ptr) ..])) return error.MultipleStatements;

        statement.* = .{ .conn = conn, .handle = prepared, .sql = key, .cached = cached };
        return statement;
    }

    fn evictOldest(conn: *Connection) void {
        var node = conn.used.last;
        while (node) |n| : (node = n.prev) {
            const statement: *Statement = @alignCast(@fieldParentPtr("node", n));
            if (!statement.in_use) return conn.evict(statement);
        }
    }

    fn evict(conn: *Connection, statement: *Statement) void {
        conn.used.remove(&statement.node);
        _ = conn.cache.remove(statement.sql);
        statement.destroy();
    }

    /// Runs one or several statements to their end. Each statement binds `values` from the first one on.
    pub fn exec(conn: *Connection, sql: []const u8, values: []const Value) Error!void {
        return conn.execOne(sql, values) catch |err| switch (err) {
            error.MultipleStatements => return conn.runScript(sql, values),
            error.EmptySql => return,
            else => |e| return e,
        };
    }

    /// Like `exec`, but refuses several statements.
    pub fn execOne(conn: *Connection, sql: []const u8, values: []const Value) Error!void {
        const statement = try conn.prepare(sql);
        defer statement.finish();
        try statement.bindAll(values);
        while (try statement.step()) {}
    }

    /// Runs every statement of `sql` but the last, which is returned for the caller to read.
    pub fn lastStatement(conn: *Connection, sql: []const u8) Error![]const u8 {
        var rest = sql;
        while (true) {
            const length = std.math.cast(c_int, rest.len) orelse return error.Sqlite;
            var handle: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            const rc = c.sqlite3_prepare_v3(conn.db, rest.ptr, length, 0, &handle, &tail);
            if (rc != c.SQLITE_OK) return conn.fail(rc);
            const after = rest[@intFromPtr(tail) - @intFromPtr(rest.ptr) ..];
            const prepared = handle orelse {
                if (isBlank(after)) return rest;
                rest = after;
                continue;
            };
            var statement: Statement = .{ .conn = conn, .handle = prepared, .sql = "", .cached = false };
            defer {
                _ = c.sqlite3_finalize(handle);
                conn.deadline = null;
            }
            if (isBlank(after)) return rest;
            while (try statement.step()) {}
            rest = after;
        }
    }

    fn runScript(conn: *Connection, sql: []const u8, values: []const Value) Error!void {
        var rest = sql;
        while (!isBlank(rest)) {
            const length = std.math.cast(c_int, rest.len) orelse return error.Sqlite;
            var handle: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            const rc = c.sqlite3_prepare_v3(conn.db, rest.ptr, length, 0, &handle, &tail);
            if (rc != c.SQLITE_OK) return conn.fail(rc);
            rest = rest[@intFromPtr(tail) - @intFromPtr(rest.ptr) ..];
            const prepared = handle orelse continue;

            var statement: Statement = .{ .conn = conn, .handle = prepared, .sql = "", .cached = false };
            defer {
                _ = c.sqlite3_finalize(handle);
                conn.deadline = null;
            }
            const count: usize = @intCast(c.sqlite3_bind_parameter_count(handle));
            try statement.bindAll(values[0..@min(count, values.len)]);
            while (try statement.step()) {}
        }
    }

    /// Rows changed by the last insert, update or delete.
    pub fn changes(conn: *Connection) i64 {
        return c.sqlite3_changes64(conn.db);
    }

    pub fn lastInsertRowId(conn: *Connection) i64 {
        return c.sqlite3_last_insert_rowid(conn.db);
    }

    /// SQLite's message for the last failed call. Valid until the next failure.
    pub fn errorMessage(conn: *const Connection) []const u8 {
        return conn.last_error.message();
    }

    pub fn inTransaction(conn: *Connection) bool {
        return c.sqlite3_get_autocommit(conn.db) == 0;
    }

    fn fail(conn: *Connection, rc: c_int) Error {
        const err = errorOf(rc);
        if (err == error.Interrupted) {
            const reason = conn.stopped orelse error.Interrupted;
            conn.last_error.set(if (reason == error.Timeout) "context deadline exceeded" else "interrupted");
            return reason;
        }
        conn.last_error.setSqlite(rc, std.mem.span(c.sqlite3_errmsg(conn.db)));
        return err;
    }

    /// Why the running query must stop, if it must.
    fn mustStop(conn: *Connection) ?Error {
        if (conn.cancel) |flag| {
            if (flag.load(.acquire)) return error.Interrupted;
        }
        if (conn.deadline) |deadline| {
            if (Io.Timestamp.now(conn.io, .awake).nanoseconds >= deadline.nanoseconds) return error.Timeout;
        }
        return null;
    }

    fn progress(context: ?*anyopaque) callconv(.c) c_int {
        const conn: *Connection = @ptrCast(@alignCast(context.?)); // The connection, as registered.
        conn.stopped = conn.mustStop();
        return @intFromBool(conn.stopped != null);
    }
};

pub const ColumnType = enum { integer, float, text, blob, null };

pub const Statement = struct {
    conn: *Connection,
    handle: *c.sqlite3_stmt,
    /// Owned; the key in the cache.
    sql: []const u8,
    cached: bool,
    in_use: bool = true,
    running: bool = false,
    done: bool = false,
    deadline: ?Io.Timestamp = null,
    node: std.DoublyLinkedList.Node = .{},

    fn destroy(statement: *Statement) void {
        const gpa = statement.conn.gpa;
        _ = c.sqlite3_finalize(statement.handle);
        gpa.free(statement.sql);
        gpa.destroy(statement);
    }

    /// Back to before the first step. The bindings stay.
    pub fn reset(statement: *Statement) void {
        _ = c.sqlite3_reset(statement.handle); // repeats the error that `step` already gave
        statement.running = false;
        statement.done = false;
        statement.conn.deadline = null;
    }

    /// Gives the statement back to the cache. It must not be used after this.
    pub fn finish(statement: *Statement) void {
        statement.reset();
        _ = c.sqlite3_clear_bindings(statement.handle);
        if (statement.cached) statement.in_use = false else statement.destroy();
    }

    /// Binds positions 1..n. Text and blobs are not copied: they must live until `finish`
    /// or the next `bindAll`.
    pub fn bindAll(statement: *Statement, values: []const Value) Error!void {
        const count: usize = @intCast(c.sqlite3_bind_parameter_count(statement.handle));
        if (count != values.len) {
            var buffer: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "expected {d} arguments, got {d}", .{ count, values.len }) catch unreachable; // fits
            statement.conn.last_error.set(text);
            return error.Range;
        }
        for (values, 1..) |value, position| try statement.bind(@intCast(position), value);
    }

    pub fn bind(statement: *Statement, position: c_int, value: Value) Error!void {
        const handle = statement.handle;
        const rc = switch (value) {
            .null => c.sqlite3_bind_null(handle, position),
            .boolean => |v| c.sqlite3_bind_int64(handle, position, @intFromBool(v)),
            .integer => |v| c.sqlite3_bind_int64(handle, position, v),
            .float => |v| c.sqlite3_bind_double(handle, position, v),
            // A null destructor is SQLITE_STATIC.
            .text => |v| c.sqlite3_bind_text64(handle, position, v.ptr, v.len, null, c.SQLITE_UTF8),
            .blob => |v| c.sqlite3_bind_blob64(handle, position, v.ptr, v.len, null),
        };
        if (rc != c.SQLITE_OK) return statement.conn.fail(rc);
    }

    /// True: a row is ready. After false it stays false until `reset`.
    pub fn step(statement: *Statement) Error!bool {
        if (statement.done) return false;
        const conn = statement.conn;
        if (!statement.running) {
            if (conn.expect_transaction and !conn.inTransaction()) {
                conn.last_error.set("the transaction was rolled back");
                return error.TransactionAborted;
            }
            statement.deadline = if (conn.timeout) |timeout|
                .{ .nanoseconds = Io.Timestamp.now(conn.io, .awake).nanoseconds +| timeout.nanoseconds }
            else
                null;
        }
        // An outer and an inner loop on one connection each have their own deadline.
        conn.deadline = statement.deadline;
        conn.stopped = null;
        if (!statement.running) {
            // A short query may end before the progress handler is ever called.
            if (conn.mustStop()) |reason| {
                conn.stopped = reason;
                return conn.fail(c.SQLITE_INTERRUPT);
            }
            statement.running = true;
        }
        switch (c.sqlite3_step(statement.handle)) {
            c.SQLITE_ROW => return true,
            c.SQLITE_DONE => {
                statement.done = true;
                return false;
            },
            else => |rc| {
                const err = conn.fail(rc);
                statement.done = true;
                return err;
            },
        }
    }

    pub fn columnCount(statement: *Statement) usize {
        return @intCast(c.sqlite3_column_count(statement.handle));
    }

    pub fn columnName(statement: *Statement, index: usize) []const u8 {
        const name = c.sqlite3_column_name(statement.handle, @intCast(index));
        return if (name == null) "" else std.mem.span(name);
    }

    /// The type written in CREATE TABLE, or null for an expression.
    pub fn declaredType(statement: *Statement, index: usize) ?[]const u8 {
        const name = c.sqlite3_column_decltype(statement.handle, @intCast(index));
        return if (name == null) null else std.mem.span(name);
    }

    pub fn columnType(statement: *Statement, index: usize) ColumnType {
        return switch (c.sqlite3_column_type(statement.handle, @intCast(index))) {
            c.SQLITE_INTEGER => .integer,
            c.SQLITE_FLOAT => .float,
            c.SQLITE_TEXT => .text,
            c.SQLITE_BLOB => .blob,
            else => .null,
        };
    }

    /// Text and blobs are borrowed from SQLite until the next `step`, `reset` or `finish`.
    pub fn column(statement: *Statement, index: usize) Value {
        const handle = statement.handle;
        const i: c_int = @intCast(index);
        return switch (statement.columnType(index)) {
            .null => .null,
            .integer => .{ .integer = c.sqlite3_column_int64(handle, i) },
            .float => .{ .float = c.sqlite3_column_double(handle, i) },
            .text => text: {
                const pointer = c.sqlite3_column_text(handle, i);
                if (pointer == null) break :text .{ .text = "" };
                break :text .{ .text = pointer[0..@intCast(c.sqlite3_column_bytes(handle, i))] };
            },
            .blob => blob: {
                // Null for an empty blob.
                const pointer: ?[*]const u8 = @ptrCast(c.sqlite3_column_blob(handle, i));
                const bytes = pointer orelse break :blob .{ .blob = "" };
                break :blob .{ .blob = bytes[0..@intCast(c.sqlite3_column_bytes(handle, i))] };
            },
        };
    }
};

fn errorOf(rc: c_int) Error {
    return switch (rc & 0xff) {
        c.SQLITE_BUSY => error.Busy,
        c.SQLITE_LOCKED => error.Locked,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_INTERRUPT => error.Interrupted,
        c.SQLITE_NOMEM => error.OutOfMemory,
        c.SQLITE_RANGE => error.Range,
        else => error.Sqlite,
    };
}

/// Only white space, semicolons and comments.
fn isBlank(sql: []const u8) bool {
    var i: usize = 0;
    while (i < sql.len) {
        if (std.ascii.isWhitespace(sql[i]) or sql[i] == ';') {
            i += 1;
        } else if (std.mem.startsWith(u8, sql[i..], "--")) {
            i = std.mem.findScalarPos(u8, sql, i, '\n') orelse sql.len;
        } else if (std.mem.startsWith(u8, sql[i..], "/*")) {
            i = if (std.mem.findPos(u8, sql, i + 2, "*/")) |end| end + 2 else sql.len;
        } else return false;
    }
    return true;
}

const testing = std.testing;

fn openMemory(options: Options) !*Connection {
    return Connection.open(testing.allocator, testing.io, ":memory:", options);
}

const endless = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n) SELECT count(*) FROM n";

test "bind and read every type" {
    const conn = try openMemory(.{});
    defer conn.close();
    try conn.exec("CREATE TABLE t (a BOOLEAN, b INTEGER, c REAL, d TEXT, e BLOB, f TEXT)", &.{});
    try conn.exec("INSERT INTO t VALUES (?,?,?,?,?,?)", &.{
        .{ .boolean = true }, .{ .integer = -7 }, .{ .float = 1.5 }, .{ .text = "" }, .{ .blob = "" }, .null,
    });
    try testing.expectEqual(1, conn.changes());
    try testing.expectEqual(1, conn.lastInsertRowId());

    const statement = try conn.prepare("SELECT *, 1+1 AS sum FROM t");
    defer statement.finish();
    try testing.expect(try statement.step());
    try testing.expectEqual(7, statement.columnCount());
    try testing.expectEqualStrings("a", statement.columnName(0));
    try testing.expectEqualStrings("BOOLEAN", statement.declaredType(0).?);
    try testing.expectEqual(null, statement.declaredType(6));
    try testing.expectEqual(1, statement.column(0).integer);
    try testing.expectEqual(-7, statement.column(1).integer);
    try testing.expectEqual(1.5, statement.column(2).float);
    try testing.expectEqualStrings("", statement.column(3).text);
    try testing.expectEqualStrings("", statement.column(4).blob);
    try testing.expectEqual(Value.null, statement.column(5));
    try testing.expectEqual(ColumnType.integer, statement.columnType(6));
    try testing.expect(!try statement.step());
    try testing.expect(!try statement.step());
}

test "a statement in use is not handed out twice, and finish clears the bindings" {
    const conn = try openMemory(.{});
    defer conn.close();

    const outer = try conn.prepare("SELECT ?");
    const inner = try conn.prepare("SELECT ?");
    try testing.expect(outer != inner);
    try outer.bindAll(&.{.{ .integer = 1 }});
    try inner.bindAll(&.{.{ .integer = 2 }});
    try testing.expect(try outer.step());
    try testing.expect(try inner.step());
    try testing.expectEqual(1, outer.column(0).integer);
    try testing.expectEqual(2, inner.column(0).integer);
    inner.finish();
    outer.finish();

    const again = try conn.prepare("SELECT ?");
    defer again.finish();
    try testing.expectEqual(outer, again);
    try testing.expect(try again.step());
    try testing.expectEqual(Value.null, again.column(0));
    try testing.expectError(error.Range, again.bindAll(&.{}));
}

test "the cache drops the least recently used statement that is free" {
    const conn = try openMemory(.{ .statement_limit = 2 });
    defer conn.close();

    const held = try conn.prepare("SELECT 1");
    (try conn.prepare("SELECT 2")).finish();
    (try conn.prepare("SELECT 3")).finish();
    try testing.expect(conn.cache.contains("SELECT 1"));
    try testing.expect(!conn.cache.contains("SELECT 2"));
    try testing.expect(conn.cache.contains("SELECT 3"));

    const other = try conn.prepare("SELECT 4");
    // Both cached ones are in use: the next one is not cached.
    const extra = try conn.prepare("SELECT 5");
    try testing.expect(!extra.cached);
    extra.finish();
    other.finish();
    held.finish();
    try testing.expectEqual(2, conn.cache.count());
}

test "scripts, comments and empty SQL" {
    const conn = try openMemory(.{});
    defer conn.close();

    try testing.expectError(error.MultipleStatements, conn.prepare("SELECT 1; SELECT 2"));
    try testing.expectError(error.EmptySql, conn.prepare(" -- nothing"));
    try conn.exec(" /* nothing */ ", &.{});
    (try conn.prepare("SELECT 1; -- one\n /* statement */ ")).finish();
    try conn.exec("CREATE TABLE a (x); CREATE TABLE b (x);\nINSERT INTO a VALUES (?); INSERT INTO b VALUES (?);", &.{.{ .integer = 3 }});
    const statement = try conn.prepare("SELECT a.x + b.x FROM a, b");
    defer statement.finish();
    try testing.expect(try statement.step());
    try testing.expectEqual(6, statement.column(0).integer);
}

test "errors keep the message of SQLite" {
    const conn = try openMemory(.{});
    defer conn.close();
    try conn.exec("CREATE TABLE demo (title TEXT UNIQUE)", &.{});
    try conn.exec("INSERT INTO demo VALUES ('a')", &.{});
    try testing.expectError(error.Constraint, conn.exec("INSERT INTO demo VALUES (?)", &.{.{ .text = "a" }}));
    try testing.expectEqualStrings("constraint failed: UNIQUE constraint failed: demo.title (2067)", conn.errorMessage());
    try testing.expectError(error.Sqlite, conn.exec("SELECT * FROM missing", &.{}));
    try testing.expectEqualStrings("SQL logic error: no such table: missing (1)", conn.errorMessage());
}

test "a query runs into its timeout" {
    const conn = try openMemory(.{ .timeout = .fromMilliseconds(50) });
    defer conn.close();
    try testing.expectError(error.Timeout, conn.exec(endless, &.{}));
    try testing.expectEqualStrings("context deadline exceeded", conn.errorMessage());

    // The next query has its own time.
    conn.timeout = .fromSeconds(60);
    try conn.exec("SELECT 1", &.{});

    conn.timeout = .zero;
    try testing.expectError(error.Timeout, conn.exec("SELECT 1", &.{}));
}

test "a query is cancelled from another thread" {
    const conn = try openMemory(.{ .timeout = .fromSeconds(60) });
    defer conn.close();
    var flag: std.atomic.Value(bool) = .init(false);
    conn.cancel = &flag;

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(f: *std.atomic.Value(bool)) void {
            testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
            f.store(true, .release);
        }
    }.run, .{&flag});
    defer thread.join();

    try testing.expectError(error.Interrupted, conn.exec(endless, &.{}));
    try testing.expectError(error.Interrupted, conn.exec("SELECT 1", &.{}));
    conn.cancel = null;
    try conn.exec("SELECT 1", &.{});
}

test "the pragmas of PocketBase and the defensive mode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/data.db", .{tmp.sub_path});
    const conn = try Connection.open(testing.allocator, testing.io, path, .{});
    defer conn.close();

    const expected = [_]struct { []const u8, []const u8 }{
        .{ "PRAGMA busy_timeout", "10000" },
        .{ "PRAGMA journal_mode", "wal" },
        .{ "PRAGMA journal_size_limit", "200000000" },
        .{ "PRAGMA synchronous", "1" },
        .{ "PRAGMA foreign_keys", "1" },
        .{ "PRAGMA temp_store", "2" },
        .{ "PRAGMA cache_size", "-32000" },
    };
    for (expected) |pair| {
        const statement = try conn.prepare(pair[0]);
        defer statement.finish();
        try testing.expect(try statement.step());
        var number: [32]u8 = undefined;
        const got = switch (statement.column(0)) {
            .integer => |v| try std.fmt.bufPrint(&number, "{d}", .{v}),
            .text => |v| v,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqualStrings(pair[1], got);
    }

    // Defensive mode: the schema table can not be written, even when asked to.
    try conn.exec("PRAGMA writable_schema=ON", &.{});
    try testing.expectError(error.Sqlite, conn.exec("DELETE FROM sqlite_schema", &.{}));
}

test "SQLite takes its memory from mimalloc" {
    try initialize();
    const pointer = c.sqlite3_malloc(100) orelse return error.OutOfMemory;
    defer c.sqlite3_free(pointer);
    try std.testing.expect(c.mi_is_in_heap_region(pointer));
}
