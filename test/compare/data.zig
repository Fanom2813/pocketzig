//! Compares every collection and record with the JSON of the real PocketBase, made by gen_data.go, and measures reading them.
//! compare-data <answers> <data directory, will be written to> <rounds of the measurement>
const std = @import("std");
const pz = @import("pocketzig");
const core = pz.core;

const Answers = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
    total: usize = 0,
    wrong: usize = 0,

    fn check(a: *Answers, arena: std.mem.Allocator, kind: []const u8, key: []const u8, got: []const u8) !void {
        a.total += 1;
        const want = a.map.get(try std.fmt.allocPrint(arena, "{s}\t{s}", .{ kind, key })) orelse "(missing)";
        if (std.mem.eql(u8, want, got)) return;
        a.wrong += 1;
        if (a.wrong > 12) return;
        const at = std.mem.findDiff(u8, want, got).?;
        const from = at -| 80;
        std.debug.print("{s} {s}\n   go   {s}\n   zig  {s}\n", .{ kind, key, want[from..@min(want.len, at + 160)], got[from..@min(got.len, at + 160)] });
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var answers: Answers = .{};
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const first = std.mem.findScalar(u8, line, '\t') orelse continue;
        const second = std.mem.findScalarPos(u8, line, first + 1, '\t').?;
        try answers.map.put(arena, line[0..second], line[second + 1 ..]);
    }

    const app = try core.App.open(std.heap.smp_allocator, init.io, args[2], .{});
    defer app.close();
    const snapshot = try app.collections();
    defer snapshot.release();
    for (snapshot.all) |c| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try c.writeJson(arena, &out.writer);
        try answers.check(arena, "collection", c.name, out.written());
        for (try core.record_query.findAllRecords(app, arena, c, &.{})) |record| {
            const key = try std.fmt.allocPrint(arena, "{s}/{s}", .{ c.name, record.id });
            out = .init(arena);
            try record.writeJson(&out.writer);
            try answers.check(arena, "record", key, out.written());
            record.ignore_email_visibility = true;
            for (c.fields.items()) |*f| try record.unhide(&.{f.name()});
            record.export_custom = true;
            try record.set("zCustom", .{ .any = try pz.tools.json.parse(arena, "[1,\"a<b\",null,1.5]", .{}) });
            try record.set("a_custom", .{ .text = "x" });
            out = .init(arena);
            try record.writeJson(&out.writer);
            try answers.check(arena, "full", key, out.written());
        }
    }
    std.debug.print("{d} of {d} differ ({d} answers)\n", .{ answers.wrong, answers.total, answers.map.count() });

    const rounds = try std.fmt.parseInt(usize, args[3], 10);
    var request: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer request.deinit();
    var records: usize = 0;
    var bytes: usize = 0;
    const start: std.Io.Timestamp = .now(init.io, .awake);
    for (0..rounds) |_| for (snapshot.all) |c| {
        _ = request.reset(.retain_capacity);
        var out: std.Io.Writer.Allocating = .init(request.allocator());
        for (try core.record_query.findAllRecords(app, request.allocator(), c, &.{})) |record| {
            try record.writeJson(&out.writer);
            records += 1;
        }
        bytes += out.written().len;
    };
    const ns = start.durationTo(.now(init.io, .awake)).nanoseconds;
    if (records > 0) std.debug.print("{d} records, {d} bytes, {d} ns for each record\n", .{ records, bytes, @divTrunc(ns, @as(i96, @intCast(records))) });
    if (answers.wrong != 0 or answers.total != answers.map.count()) return error.Different;
}
