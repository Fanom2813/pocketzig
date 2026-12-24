// Ported from: tools/filesystem/file.go
//! A file that is to be stored: its generated name and where its content is. A multipart part is a file made with
//! `init` from the bytes or the temporary file that the request reader wrote. It owns nothing: the strings live in
//! the arena that made it or are borrowed, and the content is opened only when it is read.
const std = @import("std");
const inflector = @import("../inflector.zig");
const random = @import("../security/random.zig");
const mimetype = @import("mimetype.zig");
const http = @import("s3/http.zig");
const S3 = @import("s3/S3.zig");
const Stored = @import("s3/Source.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const File = @This();

/// Generated from the original name, with a random part.
name: Bytes,
original_name: Bytes,
size: i64,
source: Source,

pub const Source = union(enum) {
    bytes: Bytes,
    /// The request owns the temporary file, including any in-memory prefix.
    multipart: @import("../router/multipart.zig").File,
    /// A local file, relative to the working directory or absolute.
    path: Bytes,
    /// An object of S3. `arena` is the one of the file and takes what the requests need.
    stored: struct { client: *const S3, arena: Allocator, key: Bytes, size: u64 },
};

/// The file in `arena`; `source` and `original_name` are borrowed.
pub fn init(arena: Allocator, io: std.Io, source: Source, original_name: Bytes, size: i64) !*File {
    const file = try arena.create(File);
    file.* = .{ .name = try normalizeName(arena, io, source, original_name), .original_name = original_name, .size = size, .source = source };
    return file;
}

/// NewFileFromBytes.
pub fn fromBytes(arena: Allocator, io: std.Io, bytes: Bytes, original_name: Bytes) !*File {
    if (bytes.len == 0) return error.EmptyFile;
    const size = std.math.cast(i64, bytes.len) orelse return error.FileTooLarge;
    return init(arena, io, .{ .bytes = bytes }, original_name, size);
}

/// NewFileFromPath. The path is copied into `arena`.
pub fn fromPath(arena: Allocator, io: std.Io, path: Bytes) !*File {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .directory) return error.IsDir;
    const size = std.math.cast(i64, stat.size) orelse return error.FileTooLarge;
    const owned = try arena.dupe(u8, path);
    return init(arena, io, .{ .path = owned }, std.fs.path.basename(owned), size);
}

pub const Downloaded = union(enum) {
    file: *File,
    /// The status of an answer below 200 or above 399.
    failed: u16,
};

/// NewFileFromURL: the whole body in `arena`, named after the last part of the URL. The client follows
/// redirects, and canceling the task cancels the request. Go has no limit: `.unlimited` is that;
/// error.StreamTooLong past another one.
pub fn fromUrl(arena: Allocator, io: std.Io, client: http.Client, url: Bytes, limit: std.Io.Limit) !Downloaded {
    const response = try client.send(client.ctx, arena, .{ .method = .GET, .url = url });
    defer response.close();
    if (response.status < 200 or response.status > 399) return .{ .failed = response.status };
    const body = try response.body.allocRemaining(arena, limit);
    return .{ .file = try fromBytes(arena, io, body, try arena.dupe(u8, baseName(url))) };
}

/// path.Base.
fn baseName(path: Bytes) Bytes {
    if (path.len == 0) return ".";
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return "/";
    return trimmed[if (std.mem.findScalarLast(u8, trimmed, '/')) |i| i + 1 else 0..];
}

const Upload = struct {
    part: @import("../router/multipart.zig").File,
    io: std.Io,
    offset: usize = 0,
    interface: std.Io.Reader,

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        // Only the embedded interface below uses this callback.
        const upload: *Upload = @alignCast(@fieldParentPtr("interface", reader));
        if (upload.offset >= upload.part.size) return error.EndOfStream;
        var buffer: [8192]u8 = undefined;
        const bytes = limit.slice(&buffer);
        if (bytes.len == 0) return 0;
        const n = upload.part.readAt(upload.io, upload.offset, bytes) catch return error.ReadFailed;
        if (n == 0) return error.ReadFailed;
        const written = try writer.write(buffer[0..n]);
        upload.offset += written;
        return written;
    }
};

/// An open content. It must stay where it is while its reader is used.
pub const Content = union(enum) {
    bytes: std.Io.Reader,
    multipart: Upload,
    file: std.Io.File.Reader,
    stored: Stored,

    pub fn reader(content: *Content) *std.Io.Reader {
        return switch (content.*) {
            .bytes => |*r| r,
            .multipart => |*upload| &upload.interface,
            .file => |*r| &r.interface,
            .stored => |*source| &source.interface,
        };
    }

    pub fn close(content: *Content, io: std.Io) void {
        switch (content.*) {
            .bytes, .multipart => {},
            .file => |r| r.file.close(io),
            .stored => |*source| source.close(),
        }
    }
};

/// The content from its start. `buffer` is what a local file is read through.
pub fn open(file: *const File, io: std.Io, buffer: []u8) !Content {
    return switch (file.source) {
        .bytes => |bytes| .{ .bytes = .fixed(bytes) },
        .multipart => |part| .{ .multipart = .{
            .part = part, .io = io,
            .interface = .{ .vtable = &.{ .stream = Upload.stream }, .buffer = buffer, .seek = 0, .end = 0 },
        } },
        .path => |path| .{ .file = (try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false })).reader(io, buffer) },
        .stored => |s| .{ .stored = .init(s.client, s.arena, s.key, s.size, buffer) },
    };
}

/// The type of the content of `source`, from its first bytes.
pub fn detect(io: std.Io, source: Source) !mimetype.Found {
    switch (source) {
        .bytes => |bytes| return mimetype.detect(bytes),
        .multipart => |part| {
            var head: [mimetype.read_limit]u8 = undefined;
            const n = try part.readAt(io, 0, &head);
            return mimetype.detect(head[0..n]);
        },
        .path => |path| {
            var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
            defer file.close(io);
            var head: [mimetype.read_limit]u8 = undefined;
            const len = try file.readPositionalAll(io, &head, 0);
            return mimetype.detect(head[0..len]);
        },
        .stored => |s| {
            var buffer: [1024]u8 = undefined;
            var object: Stored = .init(s.client, s.arena, s.key, s.size, &buffer);
            defer object.close();
            var head: [mimetype.read_limit]u8 = undefined;
            const len = try object.interface.readSliceShort(&head);
            return mimetype.detect(head[0..len]);
        },
    }
}

const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";

/// `normalizeName`: the cleaned name and extension with a random part between them.
pub fn normalizeName(arena: Allocator, io: std.Io, source: Source, original: Bytes) !Bytes {
    const name = original[original.len -| 300..];

    var original_ext: Bytes = "";
    if (std.mem.findScalarLast(u8, name, '.')) |last| {
        // Two extensions such as ".tar.gz" stay together.
        original_ext = name[std.mem.findScalarLast(u8, name[0..last], '.') orelse last ..];
    }
    var allowed: std.ArrayList(u8) = .empty;
    for (original_ext) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "_.*-+=#", c) != null) try allowed.append(arena, c);
    }
    var ext: Bytes = try std.mem.concat(arena, u8, &.{ ".", std.mem.trim(u8, allowed.items, ".") });
    // Go drops the error of the detection too: the name then has no extension.
    if (ext.len == 1) ext = if (detect(io, source)) |found| found.extension else |_| "";
    if (ext.len > 20) ext = try std.mem.concat(arena, u8, &.{ ".", std.mem.trim(u8, ext[ext.len - 20 ..], ".") });

    var clean: Bytes = try inflector.snakecase(arena, std.mem.trim(u8, name[0 .. name.len - original_ext.len], "."));
    var part: [10]u8 = undefined;
    if (clean.len < 3) {
        try random.randomString(io, &part, alphabet);
        clean = try std.mem.concat(arena, u8, &.{ clean, &part });
    } else clean = clean[0..@min(clean.len, 100)];
    try random.randomString(io, &part, alphabet);
    return std.mem.concat(arena, u8, &.{ clean, "_", &part, ext });
}

test {
    _ = @import("file_test.zig");
}
