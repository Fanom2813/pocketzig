// Ported from: core/log_query.go (LogQuery is built in each function)
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const query = @import("../db/query.zig");
const expression = @import("../db/expression.zig");
const sqlite = @import("../db/sqlite.zig");
const App = @import("App.zig");
const log_model = @import("log_model.zig");
const Log = log_model.Log;
const Allocator = std.mem.Allocator;
const Expression = expression.Expression;
const Bytes = []const u8;

/// The statement of `q` on a connection of auxiliary.db. `finish` it before the lease is released.
fn prepare(arena: Allocator, connection: *sqlite.Connection, q: query.Select) !*sqlite.Statement {
    const built = try q.build(arena);
    const compiled = try built.compile(arena);
    const statement = try connection.prepare(compiled.sql);
    errdefer statement.finish();
    try statement.bindAll(compiled.values);
    return statement;
}

fn text(arena: Allocator, statement: *sqlite.Statement, i: usize) !Bytes {
    return switch (statement.column(i)) {
        .text, .blob => |x| try arena.dupe(u8, x),
        else => "",
    };
}

fn integer(statement: *sqlite.Statement, i: usize) i64 {
    return switch (statement.column(i)) {
        .integer => |x| x,
        else => 0,
    };
}

/// FindLogById. `error.NoRows` when there is none.
pub fn findById(app: App, arena: Allocator, id: Bytes) !*Log {
    var lease = try app.auxReader();
    defer lease.release();
    const statement = try prepare(arena, lease.connection, .{
        .columns = &.{ "id", "created", "data", "message", "level" },
        .from = &.{log_model.table_name},
        .where = .{ .hash = &.{expression.field("id", id)} },
        .limit = 1,
    });
    defer statement.finish();
    if (!try statement.step()) return error.NoRows;
    const log = try arena.create(Log);
    log.* = .{
        .id = try text(arena, statement, 0),
        .created = .parse(try text(arena, statement, 1)),
        .message = try text(arena, statement, 3),
        .level = integer(statement, 4),
    };
    const data = try text(arena, statement, 2);
    if (data.len > 0) {
        const parsed = try json.parse(arena, data, .strict);
        if (parsed != .null) {
            if (parsed != .object) return error.InvalidLogData;
            log.data = parsed;
        }
    }
    log.markAsNotNew();
    return log;
}

/// CountLogs. Null expressions are skipped.
pub fn count(app: App, arena: Allocator, expressions: []const ?Expression) !i64 {
    var lease = try app.auxReader();
    defer lease.release();
    var q: query.Select = .{ .columns = &.{"count(*)"}, .from = &.{log_model.table_name} };
    for (expressions) |maybe| if (maybe) |e| try q.andWhere(arena, e);
    const statement = try prepare(arena, lease.connection, q);
    defer statement.finish();
    return if (try statement.step()) integer(statement, 0) else 0;
}

pub const StatsItem = struct {
    date: DateTime,
    total: i64,

    pub fn write(item: StatsItem, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"date\":");
        try item.date.write(writer);
        try writer.print(",\"total\":{d}}}", .{item.total});
    }
};

/// LogsStats: the number of logs of each hour.
pub fn stats(app: App, arena: Allocator, where: ?Expression) ![]const StatsItem {
    var lease = try app.auxReader();
    defer lease.release();
    const statement = try prepare(arena, lease.connection, .{
        .columns = &.{ "count(id) as total", "strftime('%Y-%m-%d %H:00:00', created) as date" },
        .from = &.{log_model.table_name},
        .group_by = &.{"date"},
        .where = where,
    });
    defer statement.finish();
    var items: std.ArrayList(StatsItem) = .empty;
    while (try statement.step()) {
        try items.append(arena, .{ .total = integer(statement, 0), .date = .parse(try text(arena, statement, 1)) });
    }
    return items.items;
}

/// DeleteOldLogs: all that were created at or before `before`, with plain SQL and so without model hooks.
pub fn deleteOld(app: App, before: DateTime) !void {
    var buffer: [48]u8 = undefined;
    try app.auxExec("DELETE FROM `_logs` WHERE `created` <= ?", &.{.{ .text = before.string(&buffer) }}, null);
}

// Ported from: core/log_query_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;

/// tests.StubLogsData.
pub fn stubLogs(app: App) !void {
    try app.auxExec("delete from `_logs`", &.{}, null);
    try app.auxExec(
        \\insert into `_logs` (`id`, `level`, `message`, `data`, `created`, `updated`) values
        \\("873f2133-9f38-44fb-bf82-c8f53b310d91", 0, "test_message1", '{"status":200}', "2022-05-01 10:00:00.123Z", "2022-05-01 10:00:00.123Z"),
        \\("f2133873-44fb-9f38-bf82-c918f53b310d", 8, "test_message2", '{"status":400}', "2022-05-02 10:00:00.123Z", "2022-05-02 10:00:00.123Z")
    , &.{}, null);
}

test "TestFindLogById" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try stubLogs(t.app);
    for ([_]Bytes{ "", "invalid", "00000000-9f38-44fb-bf82-c8f53b310d91" }) |id| {
        try testing.expectError(error.NoRows, findById(t.app, arena, id));
    }
    const id = "873f2133-9f38-44fb-bf82-c8f53b310d91";
    const log = try findById(t.app, arena, id);
    try testing.expectEqualStrings(id, log.id);
}

test "TestCountLogs" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try stubLogs(t.app);
    const like: Expression = .{ .like = .{ .column = "message", .values = &.{"test"} } };
    try testing.expectEqual(2, try count(t.app, arena, &.{null}));
    try testing.expectEqual(0, try count(t.app, arena, &.{ null, like, .{ .hash = &.{expression.field("level", @as(i64, 1))} } }));
    try testing.expectEqual(1, try count(t.app, arena, &.{ null, like, .{ .hash = &.{expression.field("level", @as(i64, 0))} } }));
}

test "TestLogsStats" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try stubLogs(t.app);
    const result = try stats(t.app, arena, .{ .raw = .{
        .sql = "[[created]] <= {:date}",
        .params = &.{expression.param("date", "9999-01-01 00:00:00.000Z")},
    } });
    var out: std.Io.Writer.Allocating = .init(arena);
    for (result, 0..) |item, i| {
        try out.writer.writeByte(if (i == 0) '[' else ',');
        try item.write(&out.writer);
    }
    try out.writer.writeByte(']');
    try testing.expectEqualStrings("[{\"date\":\"2022-05-01 10:00:00.000Z\",\"total\":1},{\"date\":\"2022-05-02 10:00:00.000Z\",\"total\":1}]", out.written());
}

test "TestDeleteOldLogs" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try stubLogs(t.app);
    const cases = [_]struct { Bytes, i64 }{
        .{ "2022-01-01 10:00:00.000Z", 2 },
        .{ "2022-05-01 11:00:00.000Z", 1 },
        .{ "2022-05-03 11:00:00.000Z", 0 },
        .{ "2022-05-04 11:00:00.000Z", 0 },
    };
    for (cases) |case| {
        try deleteOld(t.app, .parse(case[0]));
        try testing.expectEqual(case[1], try count(t.app, arena, &.{}));
    }
}
