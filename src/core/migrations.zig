// Partial port of: core/migrations_list.go (missing: the file name taken from the caller, pass `@src().file`;
// the global AppMigrations and SystemMigrations, go with the migration files)
// Partial port of: core/migrations_runner.go (missing: the transactions on both databases, which the
// caller opens; green terminal output)
//! The list of migrations and the runner that applies them inside a transaction.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = @import("../db/value.zig").Value;
const table = @import("../db/table.zig");
const Connection = @import("../db/sqlite.zig").Connection;

pub const default_table = "_migrations";

/// `Tx` is what migrations get; `tx.connection()` gives the `*Connection` of its transaction.
pub fn Migrations(comptime Tx: type) type {
    return struct {
        pub const Migration = struct {
            /// Borrowed, like everything here: it must outlive the list.
            file: []const u8,
            up: ?*const fn (tx: *Tx, context: ?*anyopaque) anyerror!void = null,
            down: ?*const fn (tx: *Tx, context: ?*anyopaque) anyerror!void = null,
            /// Whether an applied migration runs again.
            reapply_condition: ?*const fn (tx: *Tx, runner: *Runner, file: []const u8, context: ?*anyopaque) anyerror!bool = null,
            context: ?*anyopaque = null,
        };

        /// Sorted by file name.
        pub const List = struct {
            items: std.ArrayList(Migration) = .empty,

            pub fn deinit(list: *List, gpa: Allocator) void {
                list.items.deinit(gpa);
            }

            /// Goes after the ones with the same name.
            pub fn add(list: *List, gpa: Allocator, migration: Migration) Allocator.Error!void {
                var index = list.items.items.len;
                while (index > 0 and std.mem.lessThan(u8, migration.file, list.items.items[index - 1].file)) index -= 1;
                try list.items.insert(gpa, index, migration);
            }

            /// Takes `up`, `down`, the name and the context, not the reapply condition, as Go does.
            pub fn copy(list: *List, gpa: Allocator, other: List) Allocator.Error!void {
                for (other.items.items) |m| {
                    try list.add(gpa, .{ .file = m.file, .up = m.up, .down = m.down, .context = m.context });
                }
            }
        };

        pub const Runner = struct {
            list: *const List,
            table_name: []const u8 = default_table,
            /// The migration that failed in the last `up` or `down`, for the error message.
            failed: ?[]const u8 = null,
            last_applied: i64 = 0,

            /// Applies what is not applied yet. The names are in `arena`.
            pub fn up(runner: *Runner, arena: Allocator, tx: *Tx) ![]const []const u8 {
                runner.failed = null;
                try runner.initTable(arena, tx.connection());
                var applied: std.ArrayList([]const u8) = .empty;
                for (runner.list.items.items) |m| {
                    if (runner.isApplied(arena, tx.connection(), m.file)) {
                        const condition = m.reapply_condition orelse continue;
                        if (!try condition(tx, runner, m.file, m.context)) continue;
                        // It is saved again after it ran; a failure to delete shows up there.
                        runner.saveReverted(arena, tx.connection(), m.file) catch {};
                    }
                    errdefer runner.failed = m.file;
                    if (m.up) |func| try func(tx, m.context);
                    try runner.saveApplied(arena, tx.connection(), m.file);
                    try applied.append(arena, m.file);
                }
                return applied.items;
            }

            /// Reverts the last `count` applied migrations, the latest first. The names are in `arena`.
            pub fn down(runner: *Runner, arena: Allocator, tx: *Tx, count: usize) ![]const []const u8 {
                runner.failed = null;
                try runner.initTable(arena, tx.connection());
                const names = try runner.lastApplied(arena, tx.connection(), count);
                var reverted: std.ArrayList([]const u8) = .empty;
                for (names) |name| {
                    for (runner.list.items.items) |m| {
                        if (!std.mem.eql(u8, m.file, name)) continue;
                        if (reverted.items.len >= count) return reverted.items;
                        errdefer runner.failed = m.file;
                        if (m.down) |func| try func(tx, m.context);
                        try runner.saveReverted(arena, tx.connection(), m.file);
                        try reverted.append(arena, m.file);
                    }
                }
                return reverted.items;
            }

            /// Forgets the applied migrations that are not in the list (history-sync).
            pub fn removeMissingApplied(runner: *Runner, arena: Allocator, tx: *Tx) !void {
                var values: std.ArrayList(Value) = .empty;
                const names = try runner.fileCondition(arena, &values);
                const sql = try std.fmt.allocPrint(arena, "DELETE FROM {s} WHERE NOT ({s})", .{
                    try table.quoteName(arena, runner.table_name), names,
                });
                try tx.connection().exec(sql, values.items);
            }

            /// The commands "up" (the default), "down [n]" and "history-sync". `confirm` asks
            /// the user before reverting.
            pub fn run(
                runner: *Runner,
                arena: Allocator,
                tx: *Tx,
                args: []const []const u8,
                out: *Io.Writer,
                confirm: *const fn (question: []const u8) bool,
            ) !void {
                try runner.initTable(arena, tx.connection());
                const command = if (args.len > 0) args[0] else "up";
                if (std.mem.eql(u8, command, "up")) {
                    const applied = try runner.up(arena, tx);
                    if (applied.len == 0) try out.writeAll("No new migrations to apply.\n");
                    for (applied) |file| try out.print("Applied {s}\n", .{file});
                } else if (std.mem.eql(u8, command, "down")) {
                    var requested: i64 = 1;
                    if (args.len > 1) requested = std.fmt.parseInt(i64, args[1], 0) catch 0;
                    // A negative count reverts all.
                    const count: usize = if (requested < 0) runner.list.items.items.len else @intCast(requested);
                    const names = try runner.lastApplied(arena, tx.connection(), count);
                    const question = try std.fmt.allocPrint(arena, "\n{s}\nDo you really want to revert the last {d} applied migration(s)?", .{
                        try std.mem.join(arena, "\n", names), count,
                    });
                    if (!confirm(question)) return out.writeAll("The command has been cancelled\n");
                    const reverted = try runner.down(arena, tx, count);
                    if (reverted.len == 0) try out.writeAll("No migrations to revert.\n");
                    for (reverted) |file| try out.print("Reverted {s}\n", .{file});
                } else if (std.mem.eql(u8, command, "history-sync")) {
                    try runner.removeMissingApplied(arena, tx);
                    try out.print("The {s} table was synced with the available migrations.\n", .{runner.table_name});
                } else {
                    return error.UnsupportedCommand;
                }
            }

            fn initTable(runner: *Runner, arena: Allocator, connection: *Connection) !void {
                const sql = try std.fmt.allocPrint(
                    arena,
                    "CREATE TABLE IF NOT EXISTS {s} (file VARCHAR(255) PRIMARY KEY NOT NULL, applied INTEGER NOT NULL)",
                    .{try table.quoteName(arena, runner.table_name)},
                );
                try connection.exec(sql, &.{});
            }

            /// False on errors.
            pub fn isApplied(runner: *Runner, arena: Allocator, connection: *Connection, file: []const u8) bool {
                const name = table.quoteName(arena, runner.table_name) catch return false;
                const sql = std.fmt.allocPrint(arena, "SELECT (1) FROM {s} WHERE `file`=? LIMIT 1", .{name}) catch return false;
                const statement = connection.prepare(sql) catch return false;
                defer statement.finish();
                statement.bindAll(&.{.{ .text = file }}) catch return false;
                return statement.step() catch false;
            }

            fn saveApplied(runner: *Runner, arena: Allocator, connection: *Connection, file: []const u8) !void {
                const sql = try std.fmt.allocPrint(arena, "INSERT INTO {s} (`applied`, `file`) VALUES (?, ?)", .{
                    try table.quoteName(arena, runner.table_name),
                });
                const now: i64 = @intCast(@divFloor(Io.Timestamp.now(connection.io, .real).nanoseconds, std.time.ns_per_us));
                // `down` reverts by this time: it must grow even when the clock steps back.
                runner.last_applied = @max(now, runner.last_applied + 1);
                try connection.exec(sql, &.{ .{ .integer = runner.last_applied }, .{ .text = file } });
            }

            fn saveReverted(runner: *Runner, arena: Allocator, connection: *Connection, file: []const u8) !void {
                const sql = try std.fmt.allocPrint(arena, "DELETE FROM {s} WHERE `file`=?", .{
                    try table.quoteName(arena, runner.table_name),
                });
                try connection.exec(sql, &.{.{ .text = file }});
            }

            /// "`file` IN (...)" for the names of the list, "0=1" without any, as dbx writes it.
            fn fileCondition(runner: *Runner, arena: Allocator, values: *std.ArrayList(Value)) ![]const u8 {
                if (runner.list.items.items.len == 0) return "0=1";
                var sql: std.ArrayList(u8) = .empty;
                try sql.appendSlice(arena, "`file` IN (");
                for (runner.list.items.items, 0..) |m, i| {
                    try sql.appendSlice(arena, if (i == 0) "?" else ", ?");
                    try values.append(arena, .{ .text = m.file });
                }
                try sql.append(arena, ')');
                return sql.items;
            }

            fn lastApplied(runner: *Runner, arena: Allocator, connection: *Connection, limit: usize) ![]const []const u8 {
                var values: std.ArrayList(Value) = .empty;
                const names = try runner.fileCondition(arena, &values);
                // Microseconds and the seconds of old versions compare alike.
                const sql = try std.fmt.allocPrint(
                    arena,
                    "SELECT `file` FROM {s} WHERE (NOT (`applied` IS NULL)) AND ({s}) " ++
                        "ORDER BY substr(applied||'0000000000000000', 0, 17) DESC, `file` DESC LIMIT {d}",
                    .{ try table.quoteName(arena, runner.table_name), names, limit },
                );
                const statement = try connection.prepare(sql);
                defer statement.finish();
                try statement.bindAll(values.items);
                var files: std.ArrayList([]const u8) = .empty;
                while (try statement.step()) {
                    try files.append(arena, try arena.dupe(u8, statement.column(0).text));
                }
                return files.items;
            }
        };
    };
}

const testing = std.testing;
const Pool = @import("../db/Pool.zig");
const Tested = Migrations(Pool.Transaction);

// Ported from: core/migrations_list_test.go
test "list" {
    const gpa = testing.allocator;
    const this_file = std.fs.path.basename(@src().file);
    var first: Tested.List = .{};
    defer first.deinit(gpa);
    for ([_][]const u8{ "5_test.go", this_file, "3_test.go", "1_test.go", "2_test.go", this_file }) |file| {
        try first.add(gpa, .{ .file = file });
    }
    var second: Tested.List = .{};
    defer second.deinit(gpa);
    try second.add(gpa, .{ .file = "4_test.go" });
    try second.copy(gpa, first);

    const expected = [_][]const u8{ "1_test.go", "2_test.go", "3_test.go", "4_test.go", "5_test.go", this_file, this_file };
    try testing.expectEqual(expected.len, second.items.items.len);
    for (expected, second.items.items) |name, m| try testing.expectEqualStrings(name, m.file);
}

// Ported from: core/migrations_runner_test.go
const Calls = struct {
    buffer: [128]u8 = undefined,
    len: usize = 0,

    fn add(context: ?*anyopaque, name: []const u8) void {
        const calls: *Calls = @ptrCast(@alignCast(context.?));
        const text = std.fmt.bufPrint(calls.buffer[calls.len..], "{s};", .{name}) catch return;
        calls.len += text.len;
    }

    fn record(comptime name: []const u8) *const fn (*Pool.Transaction, ?*anyopaque) anyerror!void {
        return struct {
            fn call(_: *Pool.Transaction, context: ?*anyopaque) anyerror!void {
                add(context, name);
            }
        }.call;
    }

    fn migration(calls: *Calls, comptime n: []const u8) Tested.Migration {
        return .{ .file = n ++ "_test", .up = record("up" ++ n), .down = record("down" ++ n), .context = calls };
    }
};

fn always(_: *Pool.Transaction, _: *Tested.Runner, _: []const u8, _: ?*anyopaque) anyerror!bool {
    return true;
}

const Fixture = struct {
    tmp: testing.TmpDir,
    pool: *Pool,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/data.db", .{tmp.sub_path});
        const pool = try Pool.init(testing.allocator, testing.io, path, .{});
        errdefer pool.deinit();
        _ = try pool.write(
            "CREATE TABLE _migrations (file VARCHAR(255) PRIMARY KEY NOT NULL, applied INTEGER NOT NULL)",
            &.{},
            null,
        );
        return .{ .tmp = tmp, .pool = pool, .arena = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.pool.deinit();
        f.tmp.cleanup();
    }

    /// `age` seconds ago.
    fn mock(f: *Fixture, file: []const u8, age: i64) !void {
        const now: i64 = @intCast(@divFloor(Io.Timestamp.now(testing.io, .real).nanoseconds, std.time.ns_per_us));
        _ = try f.pool.write("INSERT INTO _migrations (file, applied) VALUES (?, ?)", &.{
            .{ .text = file }, .{ .integer = now - age * std.time.us_per_s },
        }, null);
    }
};

test "runner up and down" {
    const gpa = testing.allocator;
    var f: Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();

    var calls: Calls = .{};
    var list: Tested.List = .{};
    defer list.deinit(gpa);
    try list.add(gpa, calls.migration("2"));
    try list.add(gpa, calls.migration("3"));
    try list.add(gpa, calls.migration("1"));
    try list.add(gpa, calls.migration("4"));
    var fifth = calls.migration("5");
    fifth.reapply_condition = always;
    try list.add(gpa, fifth);
    var runner: Tested.Runner = .{ .list = &list };

    // Partially applied, out of order. Further apart than Go's, so a clock step changes nothing.
    try f.mock("4_test", 30);
    try f.mock("5_test", 20);
    try f.mock("2_test", 10);

    {
        var tx = try f.pool.begin();
        defer tx.rollback();
        const applied = try runner.up(arena, &tx);
        try testing.expectEqual(3, applied.len);
        try tx.commit();
    }
    // 2 and 4 were applied already, 5 has a reapply condition.
    try testing.expectEqualStrings("up1;up3;up5;", calls.buffer[0..calls.len]);

    calls.len = 0;
    try list.add(gpa, .{ .file = "6_test", .down = Calls.record("down6"), .context = &calls });
    // Applied from another list.
    try f.mock("from_different_list", 0);
    {
        var tx = try f.pool.begin();
        defer tx.rollback();
        _ = try runner.down(arena, &tx, 2);
        try tx.commit();
    }
    try testing.expectEqualStrings("down5;down3;", calls.buffer[0..calls.len]);
}

test "runner removes missing applied migrations" {
    const gpa = testing.allocator;
    var f: Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.mock("1_test", 0);
    try f.mock("2_test", 0);
    try f.mock("3_test", 0);

    var list: Tested.List = .{};
    defer list.deinit(gpa);
    var runner: Tested.Runner = .{ .list = &list };

    var tx = try f.pool.begin();
    defer tx.rollback();
    try testing.expect(runner.isApplied(arena, tx.connection(), "2_test"));
    try list.add(gpa, .{ .file = "1_test" });
    try list.add(gpa, .{ .file = "3_test" });
    try runner.removeMissingApplied(arena, &tx);
    try testing.expect(!runner.isApplied(arena, tx.connection(), "2_test"));
    try testing.expect(runner.isApplied(arena, tx.connection(), "1_test"));

    // With an empty list everything is missing.
    var empty: Tested.List = .{};
    runner.list = &empty;
    try runner.removeMissingApplied(arena, &tx);
    try testing.expect(!runner.isApplied(arena, tx.connection(), "1_test"));
}

test "runner commands and a failing migration" {
    const gpa = testing.allocator;
    var f: Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();

    const Failing = struct {
        fn up(tx: *Pool.Transaction, _: ?*anyopaque) anyerror!void {
            try tx.exec("CREATE TABLE half (x)", &.{});
            return error.Test;
        }
        fn no(_: []const u8) bool {
            return false;
        }
        fn yes(_: []const u8) bool {
            return true;
        }
    };
    var calls: Calls = .{};
    var list: Tested.List = .{};
    defer list.deinit(gpa);
    try list.add(gpa, calls.migration("1"));
    var runner: Tested.Runner = .{ .list = &list };
    var out: Io.Writer.Allocating = .init(arena);

    var tx = try f.pool.begin();
    defer tx.rollback();
    try runner.run(arena, &tx, &.{}, &out.writer, Failing.no);
    try runner.run(arena, &tx, &.{"up"}, &out.writer, Failing.no);
    try runner.run(arena, &tx, &.{"down"}, &out.writer, Failing.no);
    try runner.run(arena, &tx, &.{ "down", "-1" }, &out.writer, Failing.yes);
    try runner.run(arena, &tx, &.{ "down", "x" }, &out.writer, Failing.yes);
    try runner.run(arena, &tx, &.{"history-sync"}, &out.writer, Failing.no);
    try testing.expectEqualStrings(
        \\Applied 1_test
        \\No new migrations to apply.
        \\The command has been cancelled
        \\Reverted 1_test
        \\No migrations to revert.
        \\The _migrations table was synced with the available migrations.
        \\
    , out.written());
    try testing.expectError(error.UnsupportedCommand, runner.run(arena, &tx, &.{"sideways"}, &out.writer, Failing.no));
    try tx.commit();

    try list.add(gpa, .{ .file = "2_test", .up = Failing.up });
    var second = try f.pool.begin();
    defer second.rollback();
    try testing.expectError(error.Test, runner.up(arena, &second));
    try testing.expectEqualStrings("2_test", runner.failed.?);
    second.rollback();

    // Nothing of the failed run stayed, the first migration neither.
    const reader = try f.pool.acquire();
    defer f.pool.release(reader);
    try testing.expect(!table.exists(reader, "half"));
    try testing.expect(!runner.isApplied(arena, reader, "1_test"));
}
