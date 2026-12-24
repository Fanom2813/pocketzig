// Ported from: plugins/jsvm/binds.go ($os.openRoot and $os.openInRoot path resolution)
const std = @import("std");
const Io = std.Io;
const Bytes = []const u8;
const builtin = @import("builtin");

/// Caller closes the handle. Scratch storage belongs to the call arena.
pub fn open(arena: std.mem.Allocator, io: Io, root: Io.Dir, path: Bytes) !Io.File {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null)
        return error.InvalidPath;
    if (path.len >= Io.Dir.max_path_bytes) return error.NameTooLong;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        // Zig exposes the syscall number but no wrapper for Linux's open_how.
        const How = extern struct { flags: u64, mode: u64 = 0, resolve: u64 };
        const flags: linux.O = .{ .CLOEXEC = true, .NONBLOCK = true };
        const how: How = .{ .flags = @as(u32, @bitCast(flags)), .resolve = 0x08 }; // RESOLVE_BENEATH
        const name = try arena.dupeSentinel(u8, path, 0);
        const rc = linux.syscall4(.openat2, @as(u32, @bitCast(root.handle)), @intFromPtr(name.ptr), @intFromPtr(&how), @sizeOf(How));
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .handle = std.math.cast(i32, rc) orelse return error.InvalidHandle, .flags = .{ .nonblocking = true } },
            .NOSYS => {},
            .LOOP => return error.SymLinkLoop,
            .XDEV => return error.AccessDenied,
            else => return error.FileNotFound,
        }
    }
    return walk(arena, io, root, path);
}

pub fn directory(arena: std.mem.Allocator, io: Io, root: Io.Dir, path: Bytes) ?bool {
    const file = open(arena, io, root, path) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    return stat.kind == .directory;
}

fn relative(path: Bytes) bool {
    if (std.fs.path.isAbsolute(path)) return false;
    if (builtin.os.tag == .windows and std.mem.findAny(u8, path, "\\:") != null) return false;
    return true;
}

fn walk(arena: std.mem.Allocator, io: Io, root: Io.Dir, path: Bytes) !Io.File {
    if (!relative(path)) return error.AccessDenied;
    var dirs: std.ArrayList(Io.Dir) = .empty;
    defer for (dirs.items) |dir| dir.close(io);
    var rest = path;
    var links: usize = 0;
    while (true) {
        const parent = if (dirs.items.len == 0) root else dirs.items[dirs.items.len - 1];
        if (rest.len == 0) return parent.openFile(io, ".", .{ .follow_symlinks = false });
        const slash = std.mem.findScalar(u8, rest, '/');
        const part = rest[0..(slash orelse rest.len)];
        rest = if (slash) |i| rest[i + 1 ..] else "";
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            const dir = dirs.pop() orelse return error.AccessDenied;
            dir.close(io);
            continue;
        }
        // Never follow a link in the kernel after inspecting it. A rename
        // between stat and open must fail or open a non-link in this parent.
        const stat = try parent.statFile(io, part, .{ .follow_symlinks = false });
        if (stat.kind == .sym_link) {
            if (links == 40) return error.SymLinkLoop;
            links += 1;
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const n = try parent.readLink(io, part, &buffer);
            if (n == 0 or n >= buffer.len) return error.InvalidPath;
            const target = buffer[0..n];
            if (!relative(target)) return error.AccessDenied;
            if (n + rest.len + 1 > buffer.len) return error.NameTooLong;
            rest = try std.mem.concat(arena, u8, &.{ target, if (slash == null) "" else "/", rest });
            continue;
        }
        if (slash == null) return parent.openFile(io, part, .{ .follow_symlinks = false });
        const dir = try parent.openDir(io, part, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        try dirs.append(arena, dir);
    }
}

test "os.Root follows relative links and parents inside the boundary" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    try tmp.dir.createDirPath(io, "root/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "private" });
    try tmp.dir.symLink(io, "root", "alias", .{ .is_directory = true });
    const root = try tmp.dir.openDir(io, "alias", .{});
    defer root.close(io);
    try root.writeFile(io, .{ .sub_path = "file", .data = "ok" });
    try root.symLink(io, "../file", "sub/inside", .{});
    try root.symLink(io, "../outside", "escape", .{});
    try root.symLink(io, try root.realPathFileAlloc(io, "file", a), "absolute", .{});
    try root.symLink(io, "loop", "loop", .{});
    inline for (.{ open, walk }) |resolve| {
        for ([_]Bytes{ "sub/inside", "sub/../file" }) |name| {
            const file = try resolve(a, io, root, name);
            defer file.close(io);
            var buf: [2]u8 = undefined;
            try std.testing.expectEqualStrings("ok", buf[0..try file.readPositionalAll(io, &buf, 0)]);
        }
        for ([_]Bytes{ "escape", "absolute", "../outside", "loop" }) |name| {
            const file = resolve(a, io, root, name) catch continue;
            file.close(io);
            return error.EscapedRoot;
        }
    }
}
