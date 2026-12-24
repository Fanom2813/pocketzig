// Ported from: tools/filesystem/file_test.go
const std = @import("std");
const testing = std.testing;
const File = @import("file.zig");
const Mock = @import("s3/mock.zig").Mock;
const Regexp = @import("../regexp/Regexp.zig");
const Bytes = []const u8;

fn expectName(a: std.mem.Allocator, name: Bytes, pattern: Bytes) !void {
    var re = try Regexp.compile(a, pattern);
    defer re.deinit();
    testing.expect(try re.isMatch(a, name)) catch |err| {
        std.debug.print("{s} does not match {s}\n", .{ name, pattern });
        return err;
    };
}

fn content(file: *const File, out: []u8) ![]const u8 {
    var buffer: [16]u8 = undefined;
    var open = try file.open(testing.io, &buffer);
    defer open.close(testing.io);
    const len = try open.reader().readSliceShort(out);
    return out[0..len];
}

test "new file from path, bytes and a multipart part" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "image_! noext", .data = "test" });
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    try testing.expectError(error.FileNotFound, File.fromPath(a, testing.io, "missing"));
    const from_path = try File.fromPath(a, testing.io, try std.mem.concat(a, u8, &.{ dir, "/image_! noext" }));
    const from_bytes = try File.fromBytes(a, testing.io, "test", "image_! noext");
    try testing.expectError(error.EmptyFile, File.fromBytes(a, testing.io, "", "photo.jpg"));
    const from_part = try File.init(a, testing.io, .{ .bytes = "test" }, "image_! noext", 4);
    var out: [8]u8 = undefined;
    for ([_]*File{ from_path, from_bytes, from_part }) |file| {
        try testing.expectEqualStrings("image_! noext", file.original_name);
        try testing.expectEqual(4, file.size);
        try expectName(a, file.name, "^image_noext_\\w{10}\\.txt$");
        try testing.expectEqualStrings("test", try content(file, &out));
    }
}

test "file name normalizations" { // TestFileNameNormalizations
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ten = "\\w{10}";
    const long_a: [101]u8 = @splat('a');
    const long_b: [21]u8 = @splat('b');
    const long_d: [290]u8 = @splat('d');
    const Case = struct { Bytes, Bytes };
    const cases = [_]Case{
        .{ "", "^" ++ ten ++ "_" ++ ten ++ "\\.txt$" },
        .{ ".png", "^" ++ ten ++ "_" ++ ten ++ "\\.png$" },
        .{ ".tar.gz", "^" ++ ten ++ "_" ++ ten ++ "\\.tar\\.gz$" },
        .{ "a.tar.gz", "^a" ++ ten ++ "_" ++ ten ++ "\\.tar\\.gz$" },
        .{ "....abc", "^" ++ ten ++ "_" ++ ten ++ "\\.abc$" },
        .{ "abcd", "^abcd_" ++ ten ++ "\\.txt$" },
        .{ "a.b.c.?.?.?.2", "^a_b_c_" ++ ten ++ "\\.2$" },
        .{ "a.b.c.d.tar.gz", "^a_b_c_d_" ++ ten ++ "\\.tar\\.gz$" },
        .{ ".abcd.123.", "^abcd_" ++ ten ++ "\\.123$" },
        .{ "a  b! c d  . 456", "^a_b_c_d_" ++ ten ++ "\\.456$" },
        .{ &long_a ++ "." ++ &long_b, "^a{100}_" ++ ten ++ "\\.b{20}$" },
        .{ "abc" ++ &long_d ++ "." ++ long_b[0..9], "^d{100}_" ++ ten ++ "\\.b{9}$" },
    };
    for (cases) |s| try expectName(a, (try File.fromBytes(a, testing.io, "abc", s[0])).name, s[1]);
}

test "NewFileFromURL" { // NewFileFromURLTimeout; the canceled case is a client that fails.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mock: Mock = .{ .quiet = true, .stubs = &.{
        .{ .method = .GET, .url = "http://127.0.0.1/error", .status = 500, .answer = "test" },
        .{ .method = .GET, .url = "http://127.0.0.1/image_!@ special", .answer = "test" },
        .{ .method = .GET, .url = "http://127.0.0.1/large", .answer = "test" },
        .{ .method = .GET, .url = "http://127.0.0.1/empty" },
    } };
    const client = mock.client();
    try testing.expectError(error.NoStub, File.fromUrl(a, testing.io, client, "http://127.0.0.1/cancel", .unlimited));
    try testing.expectEqual(500, (try File.fromUrl(a, testing.io, client, "http://127.0.0.1/error", .unlimited)).failed);

    const file = (try File.fromUrl(a, testing.io, client, "http://127.0.0.1/image_!@ special", .unlimited)).file;
    try testing.expectEqualStrings("image_!@ special", file.original_name);
    try expectName(testing.allocator, file.name, "image_special_\\w{10}\\.txt");
    try testing.expectEqual(4, file.size);
    try testing.expect(file.source == .bytes);

    try testing.expectError(error.StreamTooLong, File.fromUrl(a, testing.io, client, "http://127.0.0.1/large", .limited(3)));
    try testing.expectError(error.EmptyFile, File.fromUrl(a, testing.io, client, "http://127.0.0.1/empty", .unlimited));
    try mock.expectNoRemaining();
}
