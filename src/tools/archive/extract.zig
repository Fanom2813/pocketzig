// Ported from: tools/archive/extract.go (entries are read here, not by std.zip, which refuses the zip64
// entries of Go; the checksum and size are checked as Go does)
const std = @import("std");
const zip = std.zip;
const flate = std.compress.flate;
const worker = @import("../worker.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Bytes = []const u8;

/// Extracts the directories and regular files of the zip at `src` into `dest`. Links, pipes, sockets and
/// devices are left out, and a name that leads out of `dest` is an error. The work runs on a worker thread.
pub fn extract(gpa: Allocator, io: std.Io, src: Bytes, dest: Bytes) !void {
    const run = worker.io(io);
    var task = try run.concurrent(extractNow, .{ gpa, io, src, dest });
    return task.await(run);
}

fn extractNow(gpa: Allocator, io: std.Io, src: Bytes, dest: Bytes) !void {
    const file = try Dir.cwd().openFile(io, src, .{});
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var iterator: zip.Iterator = try .init(&reader);

    const names = try gpa.alloc(u8, 2 * std.math.maxInt(u16));
    defer gpa.free(names);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);

    var root: ?Dir = null;
    defer if (root) |*dir| dir.close(io);
    while (try iterator.next()) |entry| {
        try reader.seekTo(entry.header_zip_offset);
        const header = try reader.interface.takeStruct(zip.CentralDirectoryFileHeader, .little);
        const name = names[0..entry.filename_len];
        try reader.interface.readSliceAll(name);
        const path = try clean(name, names[std.math.maxInt(u16)..]);
        const mode = unixMode(header.version_made_by, header.external_file_attributes);
        const is_dir = std.mem.endsWith(u8, name, "/") or mode & 0o170000 == 0o040000;
        if (!is_dir and mode & 0o170000 != 0 and mode & 0o170000 != 0o100000) continue;

        if (root == null) root = try Dir.cwd().createDirPathOpen(io, dest, .{});
        if (is_dir) {
            try root.?.createDirPath(io, path);
            continue;
        }
        if (std.fs.path.dirname(path)) |parent| try root.?.createDirPath(io, parent);
        const out = try root.?.createFile(io, path, .{ .permissions = @fromBackingInt(@intCast(mode & 0o777)) });
        defer out.close(io);
        try copy(io, &reader, entry, out, window);
    }
}

/// The path that Go's filepath.Join gives below the destination, or an error when it is not below.
fn clean(name: Bytes, buffer: []u8) !Bytes {
    if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidFilePath;
    var len: usize = 0;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (len == 0) return error.InvalidFilePath;
            len = std.mem.findScalarLast(u8, buffer[0..len], '/') orelse 0;
            continue;
        }
        if (len > 0) {
            buffer[len] = '/';
            len += 1;
        }
        // Never longer than the name.
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    if (len == 0) return error.InvalidFilePath;
    return buffer[0..len];
}

/// FileHeader.Mode: Unix and macOS keep the mode in the high half; MS-DOS has a directory and a read only bit.
fn unixMode(made_by: u16, attributes: u32) u32 {
    switch (made_by >> 8) {
        3, 19 => return attributes >> 16,
        0, 11, 14 => {
            const bits: u32 = if (attributes & 0x10 != 0) 0o040777 else 0o100666;
            return if (attributes & 0x01 != 0) bits & ~@as(u32, 0o222) else bits;
        },
        else => return 0o100666,
    }
}

fn copy(io: std.Io, reader: *File.Reader, entry: zip.Iterator.Entry, out: File, window: []u8) !void {
    try reader.seekTo(entry.file_offset);
    const local = try reader.interface.takeStruct(zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &local.signature, &zip.local_file_header_sig)) return error.ZipBadFileOffset;
    try reader.seekTo(entry.file_offset + @sizeOf(zip.LocalFileHeader) + local.filename_len + local.extra_len);

    var buffer: [4096]u8 = undefined;
    var writer = out.writer(io, &buffer);
    var hashed_buffer: [4096]u8 = undefined;
    var hashed = writer.interface.hashed(std.hash.Crc32.init(), &hashed_buffer);
    switch (entry.compression_method) {
        .store => try reader.interface.streamExact64(&hashed.writer, entry.uncompressed_size),
        .deflate => {
            var decompress: flate.Decompress = .init(&reader.interface, .raw, window);
            try decompress.reader.streamExact64(&hashed.writer, entry.uncompressed_size);
        },
        else => return error.UnsupportedCompressionMethod,
    }
    try hashed.writer.flush();
    try writer.end();
    if (hashed.hasher.final() != entry.crc32) return error.ZipMismatchCrc32;
}

// Ported from: tools/archive/extract_test.go
const testing = std.testing;
const create = @import("create.zig");
const Writer = @import("Writer.zig");

test "TestExtractFailure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][128]u8 = undefined;
    const missing = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/missing.zip", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/extracted", .{tmp.sub_path});
    try testing.expectError(error.FileNotFound, extract(testing.allocator, testing.io, missing, out));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "extracted", .{}));
}

fn countFiles(dir: Dir) !usize {
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .directory) count += 1;
    }
    return count;
}

test "TestExtractSuccess" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try create.testDir(testing.io, tmp.dir);
    var buffers: [3][128]u8 = undefined;
    const src = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    const path = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/pb_test.zip", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&buffers[2], ".zig-cache/tmp/{s}/extracted", .{tmp.sub_path});
    try create.create(testing.allocator, testing.io, src, path, &.{ "a/b/c", "test2", "sub2" });
    try extract(testing.allocator, testing.io, path, out);

    var dir = try tmp.dir.openDir(testing.io, "extracted", .{ .iterate = true });
    defer dir.close(testing.io);
    // The link is left out.
    try testing.expectEqual(3, try countFiles(dir));
    for ([_]Bytes{ "test", "a/test", "a/b/sub1" }) |name| try dir.access(testing.io, name, .{});
}

/// A zip of the names, each with its name as content, or with zip64 records for all.
fn testZip(dir: Dir, names: []const Bytes, mode: u32, small: bool) !void {
    const file = try dir.createFile(testing.io, "t.zip", .{});
    defer file.close(testing.io);
    var buffer: [256]u8 = undefined;
    var out = file.writer(testing.io, &buffer);
    var writer: Writer = .init(testing.allocator, &out);
    defer writer.deinit();
    if (small) {
        writer.max32 = 1;
        writer.max16 = 1;
    }
    for (names) |name| {
        var content: std.Io.Reader = .fixed(name);
        try writer.add(name, mode, 1_700_000_000, &content);
    }
    try writer.finish();
}

test "names cannot lead out of the destination, and zip64 records are read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/t.zip", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    for ([_]Bytes{ "../evil", "a/../../evil", "..", "a/..", "" }) |name| {
        try testZip(tmp.dir, &.{name}, 0o100644, false);
        try testing.expectError(error.InvalidFilePath, extract(testing.allocator, testing.io, path, out));
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "evil", .{}));
    }
    // An absolute name lands inside, as with Go's Join.
    try testZip(tmp.dir, &.{ "/abs", "d/x/../y", "links/../z" }, 0o100644, true);
    try extract(testing.allocator, testing.io, path, out);
    var content: [64]u8 = undefined;
    for ([_][2]Bytes{ .{ "out/abs", "/abs" }, .{ "out/d/y", "d/x/../y" }, .{ "out/z", "links/../z" } }) |case| {
        try testing.expectEqualStrings(case[1], try tmp.dir.readFile(testing.io, case[0], &content));
    }
    // A link entry is not made.
    try testZip(tmp.dir, &.{"link"}, 0o120777, false);
    try extract(testing.allocator, testing.io, path, out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "out/link", .{}));
}

fn writeAndExtract(gpa: Allocator, src: Bytes, path: Bytes, out: Bytes) !void {
    try create.create(gpa, testing.io, src, path, &.{});
    try extract(gpa, testing.io, path, out);
}

test "create and extract free everything when an allocation fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src/a");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a/b", .data = "content" });
    var buffers: [3][128]u8 = undefined;
    const src = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    const path = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/pb_test.zip", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&buffers[2], ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    try testing.checkAllAllocationFailures(testing.allocator, writeAndExtract, .{ src, path, out });
}
