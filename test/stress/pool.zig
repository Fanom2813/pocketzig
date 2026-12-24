//! Many zio fibers share few connections. Money moves between accounts, so every reader must always see the same total.
//! stress-pool <directory for the database> <fibers> <rounds per fiber> <readers>
const std = @import("std");
const zio = @import("zio");
const Pool = @import("pocketzig").db.Pool;

const accounts = 50;
var failures: std.atomic.Value(u32) = .init(0);
var reads: std.atomic.Value(u32) = .init(0);
var moves: std.atomic.Value(u32) = .init(0);
var undone: std.atomic.Value(u32) = .init(0);
var singles: std.atomic.Value(u32) = .init(0);
var given_up: std.atomic.Value(u32) = .init(0);

fn fiber(io: std.Io, pool: *Pool, number: usize, rounds: usize) std.Io.Cancelable!void {
    var random: std.Random.DefaultPrng = .init(number);
    for (0..rounds) |_| {
        work(io, pool, random.random()) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                _ = failures.fetchAdd(1, .monotonic);
                std.debug.print("fiber {d}: {t}\n", .{ number, err });
            },
        };
    }
}

fn work(io: std.Io, pool: *Pool, random: std.Random) !void {
    switch (random.uintLessThan(u8, 20)) {
        0...15 => {
            const connection = try pool.acquire();
            defer pool.release(connection);
            // The fiber may go on in another thread, with the connection still its own.
            if (random.boolean()) try zio.yield();
            const statement = try connection.prepare("SELECT sum(money), count(*) FROM account");
            defer statement.finish();
            if (!try statement.step()) return error.NoRow;
            if (statement.column(0).integer != accounts * 100 or statement.column(1).integer != accounts) return error.WrongTotal;
            _ = reads.fetchAdd(1, .monotonic);
        },
        16, 17 => {
            var tx = try pool.begin();
            defer tx.rollback();
            const amount: i64 = random.intRangeAtMost(i64, 1, 9);
            try tx.exec("UPDATE account SET money = money - ? WHERE id = ?", &.{ .{ .integer = amount }, .{ .integer = random.uintLessThan(u32, accounts) } });
            // Waiting inside a transaction must not let anybody else in.
            try zio.yield();
            if (random.boolean()) {
                _ = undone.fetchAdd(1, .monotonic);
                return;
            }
            try tx.exec("UPDATE account SET money = money + ? WHERE id = ?", &.{ .{ .integer = amount }, .{ .integer = random.uintLessThan(u32, accounts) } });
            try tx.commit();
            _ = moves.fetchAdd(1, .monotonic);
        },
        18 => {
            _ = try pool.write("INSERT INTO log (text) VALUES (?)", &.{.{ .text = "entry" }}, null);
            _ = singles.fetchAdd(1, .monotonic);
        },
        else => {
            // Give up waiting for the writer at a random moment. It must not get lost.
            var task = io.async(hold, .{pool});
            for (0..random.uintLessThan(u32, 20)) |_| try zio.yield();
            task.cancel(io) catch |err| if (err != error.Canceled) return err;
            _ = given_up.fetchAdd(1, .monotonic);
        },
    }
}

fn hold(pool: *Pool) !void {
    const writer = try pool.acquireWriter();
    defer pool.releaseWriter(writer);
    try zio.yield();
}

/// How long the single steps take with nobody else around.
fn speed(io: std.Io, pool: *Pool) !void {
    const Step = enum { sleep_200us, acquire, read, write, transaction };
    for (std.enums.values(Step)) |step| {
        const start: std.Io.Timestamp = .now(io, .awake);
        for (0..100) |_| switch (step) {
            .sleep_200us => try io.sleep(.fromMicroseconds(200), .awake),
            .acquire => pool.release(try pool.acquire()),
            .read => {
                const connection = try pool.acquire();
                defer pool.release(connection);
                try connection.exec("SELECT sum(money), count(*) FROM account", &.{});
            },
            .write => _ = try pool.write("UPDATE account SET money = money WHERE id = 1", &.{}, null),
            .transaction => {
                var tx = try pool.begin();
                defer tx.rollback();
                try tx.exec("UPDATE account SET money = money WHERE id = 1", &.{});
                try tx.commit();
            },
        };
        std.debug.print("{t}: {d} us\n", .{ step, @divTrunc(start.durationTo(.now(io, .awake)).toMicroseconds(), 100) });
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const fibers = try std.fmt.parseInt(usize, args[2], 10);
    const rounds = try std.fmt.parseInt(usize, args[3], 10);
    const gpa = std.heap.smp_allocator;
    const runtime = try zio.Runtime.init(gpa, .{ .executors = .auto });
    defer runtime.deinit();
    const io = runtime.io();
    const path = try std.fmt.allocPrint(init.arena.allocator(), "{s}/stress.db", .{args[1]});
    const pool = try Pool.init(gpa, io, path, .{ .max_readers = try std.fmt.parseInt(u32, args[4], 10) });
    defer pool.deinit();
    _ = try pool.write("CREATE TABLE account (id INTEGER PRIMARY KEY, money INTEGER)", &.{}, null);
    _ = try pool.write("CREATE TABLE log (text TEXT)", &.{}, null);
    for (0..accounts) |id| _ = try pool.write("INSERT INTO account VALUES (?, 100)", &.{.{ .integer = @intCast(id) }}, null);

    try speed(io, pool);
    const start: std.Io.Timestamp = .now(io, .awake);
    var group: std.Io.Group = .init;
    for (0..fibers) |number| group.async(io, fiber, .{ io, pool, number, rounds });
    try group.await(io);
    const ms = start.durationTo(.now(io, .awake)).toMilliseconds();

    const writer = try pool.acquireWriter();
    defer pool.releaseWriter(writer);
    const statement = try writer.prepare("SELECT (SELECT count(*) FROM log), (SELECT sum(money) FROM account)");
    defer statement.finish();
    _ = try statement.step();
    std.debug.print("{d} ms: {d} reads, {d} moves, {d} undone, {d} single writes, {d} given up, {d} failures\n", .{
        ms, reads.raw, moves.raw, undone.raw, singles.raw, given_up.raw, failures.raw,
    });
    if (statement.column(0).integer != singles.raw or statement.column(1).integer != accounts * 100) return error.LostWrites;
    if (failures.raw != 0) return error.Failures;
    std.debug.print("ok\n", .{});
}
