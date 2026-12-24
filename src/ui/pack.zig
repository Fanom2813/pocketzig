// Ported from: ui/embed.go (the files are embedded compressed, by this build step)
//! `pack <dist> <out>`: writes `files.zig` into `out`, a table of every file of `dist` with its path, MIME type,
//! ETag and bytes, which are gzip unless that does not make them smaller.
//! `pack --file <file> <out>` compresses one file.
const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Bytes = []const u8;

/// Go's mime.TypeByExtension, for what the UI has. The rest is plain text, as Go finds by sniffing.
const types = std.StaticStringMap(Bytes).initComptime(.{
    .{ ".css", "text/css; charset=utf-8" },
    .{ ".gif", "image/gif" },
    .{ ".html", "text/html; charset=utf-8" },
    .{ ".ico", "image/vnd.microsoft.icon" },
    .{ ".jpg", "image/jpeg" },
    .{ ".js", "text/javascript; charset=utf-8" },
    .{ ".json", "application/json" },
    .{ ".png", "image/png" },
    .{ ".svg", "image/svg+xml" },
    .{ ".ttf", "font/ttf" },
    .{ ".wasm", "application/wasm" },
    .{ ".webp", "image/webp" },
    .{ ".woff", "font/woff" },
    .{ ".woff2", "font/woff2" },
});

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;
    if (args.len == 4 and std.mem.eql(u8, args[1], "--file")) {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(64 << 20));
        return Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = try compress(arena, bytes) });
    }
    if (args.len != 3) return error.ExpectedDistAndOutput;
    var dist = try Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer dist.close(io);
    var out = try Io.Dir.cwd().createDirPathOpen(io, args[2], .{});
    defer out.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    var walker = try dist.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        try paths.append(arena, path);
    }
    std.mem.sort([]u8, paths.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var table: Writer.Allocating = .init(arena);
    const w = &table.writer;
    try w.writeAll(
        \\pub const File = struct { path: []const u8, mime: []const u8, etag: []const u8, bytes: []const u8, gzip: bool };
        \\
        \\/// In the order of their paths.
        \\pub const files = [_]File{
        \\
    );
    for (paths.items, 0..) |path, i| {
        const bytes = try dist.readFileAlloc(io, path, arena, .limited(64 << 20));
        const packed_bytes = try compress(arena, bytes);
        const gzip = packed_bytes.len < bytes.len;
        const file_name = try arena.print("{d}", .{i});
        try out.writeFile(io, .{ .sub_path = file_name, .data = if (gzip) packed_bytes else bytes });
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const etag = std.fmt.bytesToHex(digest[0..16].*, .lower);
        try w.print("    .{{ .path = \"{f}\", .mime = \"{s}\", .etag = \"\\\"{s}\\\"\", .bytes = @embedFile(\"{s}\"), .gzip = {} }},\n", .{
            std.zig.fmtString(path), types.get(std.fs.path.extension(path)) orelse "text/plain; charset=utf-8", &etag, file_name, gzip,
        });
    }
    try w.writeAll("};\n");
    try out.writeFile(io, .{ .sub_path = "files.zig", .data = table.written() });
}

fn compress(arena: Allocator, bytes: Bytes) ![]const u8 {
    var out: Writer.Allocating = try .initCapacity(arena, 1024);
    const buffer = try arena.alloc(u8, flate.max_window_len);
    var stream: flate.Compress = try .init(&out.writer, buffer, .gzip, .level_9);
    try stream.writer.writeAll(bytes);
    try stream.finish();
    return out.written();
}
