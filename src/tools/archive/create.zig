// Ported from: tools/archive/create.go
const std = @import("std");
const worker = @import("../worker.zig");
const Writer = @import("Writer.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bytes = []const u8;

/// Creates a zip archive of the files below `src` in `dest`, without `skip_paths` (relative to `src`) and
/// what is below them. The work runs on a worker thread.
pub fn create(gpa: Allocator, io: std.Io, src: Bytes, dest: Bytes, skip_paths: []const Bytes) !void {
    const run = worker.io(io);
    var task = try run.concurrent(createNow, .{ gpa, io, src, dest, skip_paths });
    return task.await(run);
}

fn createNow(gpa: Allocator, io: std.Io, src: Bytes, dest: Bytes, skip_paths: []const Bytes) !void {
    if (std.fs.path.dirname(dest)) |dir| try Dir.cwd().createDirPath(io, dir);
    const target = try Dir.cwd().createFile(io, dest, .{});
    errdefer Dir.cwd().deleteFile(io, dest) catch {};
    defer target.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var out = target.writer(io, &buffer);
    var zip: Writer = .init(gpa, &out);
    defer zip.deinit();

    var source = try Dir.cwd().openDir(io, src, .{ .iterate = true });
    defer source.close(io);
    const Each = struct {
        io: std.Io,
        source: Dir,
        zip: *Writer,
        skip_paths: []const Bytes,

        pub fn skip(_: @This(), _: Bytes) bool {
            return false;
        }

        pub fn file(each: @This(), name: Bytes) !void {
            for (each.skip_paths) |ignore| if (isBelow(name, ignore)) return;
            try addFile(each.io, each.zip, each.source, name, name);
        }
    };
    try walk(gpa, io, source, "", Each{ .io = io, .source = source, .zip = &zip, .skip_paths = skip_paths });
    try zip.finish();
}

/// Whether `name` is `prefix` or below it.
pub fn isBelow(name: Bytes, prefix: Bytes) bool {
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    return std.mem.startsWith(u8, name, trimmed) and (name.len == trimmed.len or name[trimmed.len] == '/');
}

/// Calls `each.file` with every entry below `prefix` of `root` that is not a directory, in the order of
/// Go's WalkDir. `each.skip` is asked about each entry first and leaves out a whole directory.
pub fn walk(gpa: Allocator, io: std.Io, root: Dir, prefix: Bytes, each: anytype) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try root.openDir(io, if (prefix.len == 0) "." else prefix, .{ .iterate = true });
    defer dir.close(io);
    const Item = struct {
        name: Bytes,
        directory: bool,

        fn less(_: void, a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };
    var items: std.ArrayList(Item) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        try items.append(arena, .{ .name = try arena.dupe(u8, entry.name), .directory = entry.kind == .directory });
    }
    std.mem.sort(Item, items.items, {}, Item.less);
    for (items.items) |item| {
        const name = if (prefix.len == 0) item.name else try arena.print("{s}/{s}", .{ prefix, item.name });
        if (each.skip(name)) continue;
        if (item.directory) try walk(gpa, io, root, name, each) else try each.file(name);
    }
}

/// Adds the file at `path` of `dir` under `name`. A link gives the content of its target and stays a link
/// by its mode, so that extraction leaves it out, as in Go.
pub fn addFile(io: std.Io, zip: *Writer, dir: Dir, path: Bytes, name: Bytes) !void {
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    const kind: u32 = switch (stat.kind) {
        .sym_link => 0o120000,
        .named_pipe => 0o010000,
        .unix_domain_socket => 0o140000,
        .directory => return error.IsDir,
        else => 0o100000,
    };
    // Opening a pipe would wait for its writer.
    if (stat.kind == .named_pipe or stat.kind == .unix_domain_socket) return;
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const mode = kind | (@as(u32, @intCast(@backingInt(stat.permissions))) & 0o777);
    try zip.add(name, mode, stat.mtime.toSeconds(), &reader.interface);
}

// Ported from: tools/archive/create_test.go
const testing = std.testing;

/// createTestDir: empty files and a link to one of them.
pub fn testDir(io: std.Io, dir: Dir) !void {
    try dir.createDirPath(io, "src/a/b/c");
    for ([_]Bytes{ "src/test", "src/test2", "src/a/test", "src/a/b/sub1", "src/a/b/c/sub2", "src/a/b/c/sub3" }) |name| {
        try dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    try dir.symLink(io, "test", "src/test_symlink", .{});
}

test "TestCreateFailure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][128]u8 = undefined;
    const missing = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/missing", .{tmp.sub_path});
    const zip = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/pb_test.zip", .{tmp.sub_path});
    try testing.expectError(error.FileNotFound, create(testing.allocator, testing.io, missing, zip, &.{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "pb_test.zip", .{}));
}

test "TestCreateSuccess" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testDir(testing.io, tmp.dir);
    var buffers: [2][128]u8 = undefined;
    const src = try std.fmt.bufPrint(&buffers[0], ".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    const zip = try std.fmt.bufPrint(&buffers[1], ".zig-cache/tmp/{s}/pb_test.zip", .{tmp.sub_path});
    try create(testing.allocator, testing.io, src, zip, &.{ "a/b/c", "test" });
    // The size of Go's archive: the same records, and two bytes for each empty deflate stream.
    try testing.expectEqual(532, (try tmp.dir.statFile(testing.io, "pb_test.zip", .{})).size);
}
