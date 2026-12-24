// Partial port of: apis/base_test.go (missing: Go http.Handler, http middleware and fs.SubFS)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const base = @import("base.zig");
const Bytes = []const u8;

fn check(dir: std.Io.Dir, arena: std.mem.Allocator, path: Bytes, fallback: bool, status: u10, expected: Bytes) !void {
    var e: Event = .{ .arena = arena, .io = std.testing.io, .path = try arena.print("/{s}", .{path}) };
    defer e.deinit();
    const result = base.static(&e, dir, path, fallback);
    if (status == 404) {
        try std.testing.expectError(error.Api, result);
        const failure = e.failure orelse return error.MissingError;
        try std.testing.expect(failure.status == status);
    } else {
        try result;
        try std.testing.expect(e.code == status);
    }
    try std.testing.expectEqualStrings(expected, e.output);
}

test "TestStatic" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub/sub2");
    for ([_]struct { Bytes, Bytes }{
        .{ "testroot", "root" }, .{ "sub/index.html", "sub index.html" },
        .{ "sub/test", "sub test" }, .{ "sub/sub2/index.html", "sub2 index.html" }, .{ "sub/sub2/test", "sub2 test" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    var dir = try tmp.dir.openDir(io, "sub", .{});
    defer dir.close(io);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { Bytes, bool, u10, Bytes }{
        .{ "", false, 200, "sub index.html" }, .{ "missing/a/b/c", false, 404, "" },
        .{ "missing/a/b/c", true, 200, "sub index.html" }, .{ "testroot", false, 404, "" },
        .{ "test", false, 200, "sub test" }, .{ "sub2", false, 301, "" },
        .{ "sub2/", false, 200, "sub2 index.html" }, .{ "sub2/test", false, 200, "sub2 test" },
        .{ "sub2/test/", false, 301, "" },
    }) |row| try check(dir, arena.allocator(), row[0], row[1], row[2], row[3]);
    for ([_]Bytes{
        "/../", "\\../", "../", "../../", "..\\", "..\\..\\", "../..\\", "..\\..//",
        "%2e%2e%2f", "%2e%2e%2f%2e%2e%2f", "%2e%2e/", "%2e%2e/%2e%2e/", "..%2f", "..%2f..%2f",
        "%2e%2e%5c", "%2e%2e%5c%2e%2e%5c", "%2e%2e\\", "%2e%2e\\%2e%2e\\", "..%5c", "..%5c..%5c",
        "%252e%252e%255c", "%252e%252e%255c%252e%252e%255c", "..%255c", "..%255c..%255c",
    }) |prefix| {
        const path = try arena.allocator().print("{s}testroot", .{prefix});
        try check(dir, arena.allocator(), path, false, 404, "");
        try check(dir, arena.allocator(), path, true, 200, "sub index.html");
    }
}
