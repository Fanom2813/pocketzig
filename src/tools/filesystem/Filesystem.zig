// Partial port of: tools/filesystem/filesystem.go (missing: NewWriter as a writer of its own, UploadMultipart,
// which is uploadFile here), tools/filesystem/internal/fileblob/fileblob.go and attrs.go (with
// code of gocloud.dev/blob/fileblob, Apache 2.0, Copyright 2018 The Go Cloud Development Kit Authors: the escaping
// of keys and the side files with the attributes)
//! The files of the app, on the local disk or in S3. Local: a key is a path below the root, and "<file>.attrs"
//! keeps its content type, original name and checksum as PocketBase writes them; a file is written under a
//! temporary name and renamed, through a buffer of fixed size. S3: see s3/Driver.zig. All calls wait on `std.Io`.
const std = @import("std");
const json = @import("../json.zig");
const File = @import("file.zig");
const mimetype = @import("mimetype.zig");
const serving = @import("serve.zig");
const thumbs = @import("thumb.zig");
const hook = @import("../hook.zig");
const S3 = @import("s3/S3.zig");
const Driver = @import("s3/Driver.zig");
const Source = @import("s3/Source.zig");
const Allocator = std.mem.Allocator;
const DateTime = @import("../types/DateTime.zig");
const Md5 = std.crypto.hash.Md5;
const Dir = std.Io.Dir;
const Bytes = []const u8;

const Filesystem = @This();

io: std.Io,
backend: Backend,
/// When set, an S3 failure leaves the text of Go's error here.
diagnostic: ?*Diagnostic = null,
/// OnNewWriter and OnDelete. Null, or borrowed from the app, which outlives this.
on_new_writer: ?*hook.Hook(NewWriterEvent) = null,
on_delete: ?*hook.Hook(DeleteEvent) = null,

/// A file is about to be written by `upload` or `uploadFile`. A handler may change the key and, after
/// `chain.next`, knows that the file is there.
pub const NewWriterEvent = struct {
    filesystem: *const Filesystem,
    file_key: Bytes,
    content: *std.Io.Reader,
    content_type: Bytes,
    original_name: ?Bytes,
};

pub const DeleteEvent = struct {
    filesystem: *const Filesystem,
    file_key: Bytes,
};

const attrs_extension = ".attrs";
const original_name_key = "original-filename";
/// How much of a file is in memory while it is written.
const buffer_size = 16 * 1024;
const max_path = 4096;
const max_attrs_size = 64 * 1024;

pub const Backend = union(enum) {
    local: Local,
    s3: Remote,
};

const Local = struct {
    root: Dir,
    /// As given to `openLocal`; borrowed, for the paths of `getFile`.
    root_path: Bytes,
};

const Remote = struct {
    /// In the arena given to `openS3`, so that files of `getFile` can outlive the filesystem.
    client: *const S3,
    /// Thread safe: for what an operation without an arena needs, and for the parts of an upload.
    gpa: Allocator,
};

pub const Diagnostic = struct {
    arena: Allocator,
    message: Bytes = "",
};

pub const S3Config = struct {
    bucket: Bytes,
    region: Bytes,
    endpoint: Bytes,
    access_key: Bytes,
    secret_key: Bytes,
    use_path_style: bool = false,
};

pub const Attributes = struct {
    content_type: Bytes,
    /// "" when the file has none.
    original_name: Bytes,
    size: u64,
    /// Nanoseconds since 1970.
    mod_time: i96,
    /// Null for a file that was not written through here or PocketBase.
    md5: ?[Md5.digest_length]u8,
};

pub const Entry = struct {
    key: Bytes,
    size: u64,
    mod_time: i96,
};

/// NewLocal: makes the directory when it is not there.
pub fn openLocal(io: std.Io, path: Bytes) !Filesystem {
    try Dir.cwd().createDirPath(io, path);
    return .{ .io = io, .backend = .{ .local = .{ .root = try Dir.cwd().openDir(io, path, .{ .iterate = true }), .root_path = path } } };
}

/// NewS3. The settings are copied into `arena`; `gpa` must be thread safe.
pub fn openS3(arena: Allocator, gpa: Allocator, io: std.Io, client: S3.http.Client, config: S3Config) !Filesystem {
    const s3 = try arena.create(S3);
    s3.* = .{
        .client = client,
        .io = io,
        .bucket = try arena.dupe(u8, config.bucket),
        .region = try arena.dupe(u8, config.region),
        .endpoint = try arena.dupe(u8, config.endpoint),
        .access_key = try arena.dupe(u8, config.access_key),
        .secret_key = try arena.dupe(u8, config.secret_key),
        .use_path_style = config.use_path_style,
    };
    _ = try Driver.init(s3);
    return .{ .io = io, .backend = .{ .s3 = .{ .client = s3, .gpa = gpa } } };
}

pub fn close(fs: *Filesystem) void {
    switch (fs.backend) {
        .local => |local| local.root.close(fs.io),
        .s3 => {},
    }
}

/// What a failed request of S3 is for the caller: error.NotFound, or itself with its text in `diagnostic`.
fn remoteError(fs: Filesystem, call: S3.Call, err: anyerror) anyerror {
    if (fs.diagnostic) |diagnostic| {
        // Without memory the text is left out; the error stays.
        diagnostic.message = if (call.message(err)) |text| diagnostic.arena.dupe(u8, text) catch "" else |_| "";
    }
    return Driver.normalizeError(err, call.response_error);
}

/// The key as the blob package takes it.
fn checkKey(key: Bytes) !void {
    if (!std.unicode.utf8ValidateSlice(key)) return error.InvalidKey;
}

/// The path of a key below the root: escaped as fileblob does it, then without "." and "..". A key that would
/// leave the root is an error.
fn keyPath(key: Bytes, buffer: *[max_path]u8) !Bytes {
    if (!std.unicode.utf8ValidateSlice(key)) return error.InvalidKey;
    var escaped: [max_path]u8 = undefined;
    var out: std.Io.Writer = .fixed(&escaped);
    for (key, 0..) |c, i| {
        const escape = c < 32 or (c == '/' and ((i > 1 and key[i - 1] == '.' and key[i - 2] == '.') or
            (i > 0 and key[i - 1] == '/') or i == key.len - 1));
        if (escape) out.print("__0x{x}__", .{c}) catch return error.NameTooLong else out.writeByte(c) catch return error.NameTooLong;
    }
    var len: usize = 0;
    var parts = std.mem.splitScalar(u8, out.buffered(), '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (len == 0) return error.InvalidKey;
            len = std.mem.findScalarLast(u8, buffer[0..len], '/') orelse 0;
            continue;
        }
        // The result is never longer than what it is made of.
        if (len > 0) {
            buffer[len] = '/';
            len += 1;
        }
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    if (len == 0) return error.InvalidKey;
    if (std.mem.endsWith(u8, buffer[0..len], attrs_extension)) return error.ReservedExtension;
    return buffer[0..len];
}

/// The key of a path: the escapes "__0x..__" read back.
fn unescape(arena: Allocator, path: Bytes) !Bytes {
    var out: std.ArrayList(u8) = try .initCapacity(arena, path.len);
    var i: usize = 0;
    while (i < path.len) {
        if (std.mem.startsWith(u8, path[i..], "__0x")) {
            if (std.mem.findPos(u8, path, i + 4, "__")) |end| {
                if (std.fmt.parseInt(u21, path[i + 4 .. end], 16)) |rune| {
                    var encoded: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(rune, &encoded)) |len| {
                        // An encoded rune is never longer than its escape.
                        out.appendSliceAssumeCapacity(encoded[0..len]);
                        i = end + 2;
                        continue;
                    } else |_| {}
                } else |_| {}
            }
        }
        out.appendAssumeCapacity(path[i]);
        i += 1;
    }
    return out.items;
}

fn statPath(fs: Filesystem, local: Local, path: Bytes) !std.Io.File.Stat {
    const stat = local.root.statFile(fs.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        else => return err,
    };
    if (stat.kind == .directory) return error.NotFound;
    return stat;
}

pub fn exists(fs: Filesystem, key: Bytes) !bool {
    switch (fs.backend) {
        .local => |local| {
            var buffer: [max_path]u8 = undefined;
            _ = fs.statPath(local, try keyPath(key, &buffer)) catch |err| switch (err) {
                error.NotFound => return false,
                else => return err,
            };
        },
        .s3 => |remote| {
            var arena: std.heap.ArenaAllocator = .init(remote.gpa);
            defer arena.deinit();
            _ = fs.remoteAttributes(remote, arena.allocator(), key) catch |err| switch (err) {
                error.NotFound => return false,
                else => return err,
            };
        },
    }
    return true;
}

/// `error.NotFound` when there is no such file. The strings live in `arena`.
pub fn attributes(fs: Filesystem, arena: Allocator, key: Bytes) !Attributes {
    const local = switch (fs.backend) {
        .local => |local| local,
        .s3 => |remote| return fs.remoteAttributes(remote, arena, key),
    };
    var buffer: [max_path]u8 = undefined;
    const path = try keyPath(key, &buffer);
    const stat = try fs.statPath(local, path);
    var result = try fs.sideFile(local, arena, path);
    result.size = stat.size;
    result.mod_time = stat.mtime.nanoseconds;
    return result;
}

fn remoteAttributes(fs: Filesystem, remote: Remote, arena: Allocator, key: Bytes) !Attributes {
    try checkKey(key);
    const driver: Driver = .{ .s3 = remote.client };
    var call: S3.Call = .{ .arena = arena };
    const found = driver.attributes(&call, key) catch |err| return fs.remoteError(call, err);
    return .{
        .content_type = found.content_type,
        .original_name = S3.http.find(found.metadata, original_name_key) orelse "",
        .size = std.math.cast(u64, found.size) orelse 0,
        .mod_time = nanoseconds(found.mod_time),
        .md5 = found.md5,
    };
}

/// 0 for a time that is not known.
fn nanoseconds(time: DateTime) i96 {
    return if (time.isZero()) 0 else std.math.lossyCast(i96, time.ns);
}

/// What "<path>.attrs" says, without size and time.
fn sideFile(fs: Filesystem, local: Local, arena: Allocator, path: Bytes) !Attributes {
    var result: Attributes = .{ .content_type = "application/octet-stream", .original_name = "", .size = 0, .mod_time = 0, .md5 = null };
    var buffer: [max_path + attrs_extension.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "{s}" ++ attrs_extension, .{path});
    const text = local.root.readFileAlloc(fs.io, name, arena, .limited(max_attrs_size)) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    const parsed = try json.parse(arena, text, .{});
    if (parsed != .object) return error.InvalidAttributes;
    result.content_type = if (parsed.object.get("user.content_type")) |v| (if (v == .string) v.string else "") else "";
    if (parsed.object.get("user.metadata")) |metadata| {
        if (metadata == .object) if (metadata.object.get(original_name_key)) |v| {
            if (v == .string) result.original_name = v.string;
        };
    }
    if (parsed.object.get("md5")) |v| if (v == .string) {
        const decoder = std.base64.standard.Decoder;
        if ((decoder.calcSizeForSlice(v.string) catch 0) == Md5.digest_length) {
            var digest: [Md5.digest_length]u8 = undefined;
            if (decoder.decode(&digest, v.string)) |_| result.md5 = digest else |_| {}
        }
    };
    return result;
}

/// An open file. It must stay where it is while its reader is used.
pub const Reader = struct {
    content: union(enum) { file: std.Io.File.Reader, object: Source },
    attributes: Attributes,

    pub fn interface(r: *Reader) *std.Io.Reader {
        return switch (r.content) {
            .file => |*file| &file.interface,
            .object => |*object| &object.interface,
        };
    }

    /// For ranges: the next read starts here.
    pub fn seekTo(r: *Reader, offset: u64) !void {
        switch (r.content) {
            .file => |*file| try file.seekTo(offset),
            .object => |*object| object.seekTo(offset),
        }
    }

    pub fn close(r: *Reader) void {
        switch (r.content) {
            .file => |file| file.file.close(file.io),
            .object => |*object| object.close(),
        }
    }
};

/// GetReader. `buffer` is what the file is read through.
pub fn reader(fs: Filesystem, arena: Allocator, key: Bytes, buffer: []u8) !Reader {
    const found = try fs.attributes(arena, key);
    switch (fs.backend) {
        .local => |local| {
            var path_buffer: [max_path]u8 = undefined;
            const file = try local.root.openFile(fs.io, try keyPath(key, &path_buffer), .{ .allow_directory = false });
            return .{ .content = .{ .file = file.reader(fs.io, buffer) }, .attributes = found };
        },
        .s3 => |remote| return .{
            .content = .{ .object = .init(remote.client, arena, try arena.dupe(u8, key), found.size, buffer) },
            .attributes = found,
        },
    }
}

/// GetReuploadableFile: a stored file as one to store again, with its name or a new random one.
pub fn getFile(fs: Filesystem, arena: Allocator, key: Bytes, preserve_name: bool) !*File {
    const found = try fs.attributes(arena, key);
    var buffer: [max_path]u8 = undefined;
    const source: File.Source = switch (fs.backend) {
        .local => |local| .{ .path = try std.fs.path.join(arena, &.{ local.root_path, try keyPath(key, &buffer) }) },
        .s3 => |remote| .{ .stored = .{ .client = remote.client, .arena = arena, .key = try arena.dupe(u8, key), .size = found.size } },
    };
    const base = try arena.dupe(u8, std.fs.path.basename(key));
    const original = if (found.original_name.len > 0) found.original_name else base;
    const size = std.math.cast(i64, found.size) orelse return error.FileTooLarge;
    const file = try arena.create(File);
    file.* = .{
        .name = if (preserve_name) base else try File.normalizeName(arena, fs.io, source, original),
        .original_name = original,
        .size = size,
        .source = source,
    };
    return file;
}

/// Writes all of `content` under `key`, replacing a file that is there.
fn write(fs: Filesystem, key: Bytes, content: *std.Io.Reader, content_type: Bytes, original_name: ?Bytes) !void {
    const hooks = fs.on_new_writer orelse return fs.store(key, content, content_type, original_name);
    var event: NewWriterEvent = .{ .filesystem = &fs, .file_key = key, .content = content, .content_type = content_type, .original_name = original_name };
    // A trigger does not allocate.
    try hooks.trigger(.failing, &event, &.{}, &.{.{ .call = storeEvent }});
}

fn storeEvent(_: ?*anyopaque, event: *NewWriterEvent, _: *hook.Hook(NewWriterEvent).Chain) anyerror!void {
    try event.filesystem.store(event.file_key, event.content, event.content_type, event.original_name);
}

/// The write itself; `copy` does not go through the hooks, as in Go.
fn store(fs: Filesystem, key: Bytes, content: *std.Io.Reader, content_type: Bytes, original_name: ?Bytes) !void {
    const local = switch (fs.backend) {
        .local => |local| local,
        .s3 => |remote| return fs.remoteStore(remote, key, content, content_type, original_name),
    };
    var path_buffer: [max_path]u8 = undefined;
    const path = try keyPath(key, &path_buffer);
    var atomic = try local.root.createFileAtomic(fs.io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(fs.io);

    var buffer: [buffer_size]u8 = undefined;
    var hash: Md5 = .init(.{});
    while (true) {
        const len = try content.readSliceShort(&buffer);
        hash.update(buffer[0..len]);
        try atomic.file.writeStreamingAll(fs.io, buffer[0..len]);
        if (len < buffer.len) break;
    }
    var digest: [Md5.digest_length]u8 = undefined;
    hash.final(&digest);
    // The attributes first, as fileblob does: a file is never there without them.
    try fs.writeSideFile(local, path, content_type, original_name, &digest);
    try atomic.replace(fs.io);
}

fn remoteStore(fs: Filesystem, remote: Remote, key: Bytes, content: *std.Io.Reader, content_type: Bytes, original_name: ?Bytes) !void {
    try checkKey(key);
    var arena: std.heap.ArenaAllocator = .init(remote.gpa);
    defer arena.deinit();
    const driver: Driver = .{ .s3 = remote.client };
    var call: S3.Call = .{ .arena = arena.allocator() };
    const metadata: []const S3.http.Header = if (original_name) |name| &.{.{ .name = original_name_key, .value = name }} else &.{};
    driver.upload(&call, remote.gpa, key, content, content_type, .{ .metadata = metadata }) catch |err| return fs.remoteError(call, err);
}

fn writeSideFile(fs: Filesystem, local: Local, path: Bytes, content_type: Bytes, original_name: ?Bytes, digest: *const [Md5.digest_length]u8) !void {
    var name_buffer: [max_path + attrs_extension.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}" ++ attrs_extension, .{path});
    var atomic = try local.root.createFileAtomic(fs.io, name, .{ .replace = true });
    defer atomic.deinit(fs.io);
    var buffer: [1024]u8 = undefined;
    var file = atomic.file.writerStreaming(fs.io, &buffer);
    const out = &file.interface;
    try out.writeAll("{\"user.cache_control\":\"\",\"user.content_disposition\":\"\",\"user.content_encoding\":\"\",\"user.content_language\":\"\",\"user.content_type\":");
    try json.writeString(out, content_type);
    try out.writeAll(",\"user.metadata\":{");
    if (original_name) |original| {
        try out.writeAll("\"" ++ original_name_key ++ "\":");
        try json.writeString(out, original);
    }
    var encoded: [std.base64.standard.Encoder.calcSize(Md5.digest_length)]u8 = undefined;
    try out.print("}},\"md5\":\"{s}\"}}", .{std.base64.standard.Encoder.encode(&encoded, digest)});
    try out.flush();
    try atomic.replace(fs.io);
}

/// Upload: the content type is told by the content.
pub fn upload(fs: Filesystem, content: Bytes, key: Bytes) !void {
    var source: std.Io.Reader = .fixed(content);
    try fs.write(key, &source, mimetype.detect(content).mime, null);
}

/// UploadFile and UploadMultipart.
pub fn uploadFile(fs: Filesystem, file: *const File, key: Bytes) !void {
    const found = try File.detect(fs.io, file.source);
    var buffer: [buffer_size]u8 = undefined;
    var content = try file.open(fs.io, &buffer);
    defer content.close(fs.io);
    const original = file.original_name[0..@min(file.original_name.len, 255)];
    // Go's metadata must be UTF-8, so the write fails for a name that is cut inside a rune.
    if (!std.unicode.utf8ValidateSlice(original)) return error.InvalidMetadata;
    try fs.write(key, content.reader(), found.mime, original);
}

/// The most of an original that is read for its thumb.
const max_thumb_source = 256 << 20;

/// CreateThumb: writes the thumb of the picture at `original_key` to `thumb_key` (the sizes are in thumb.zig).
/// `gpa` must be thread safe; `max_pixels` is PB_THUMBS_MAX_SOURCE_PIXELS, 0 for its default.
pub fn createThumb(fs: Filesystem, arena: Allocator, gpa: Allocator, original_key: Bytes, thumb_key: Bytes, size: Bytes, max_pixels: u64) !void {
    const wanted = try thumbs.parseSize(size);
    var buffer: [buffer_size]u8 = undefined;
    var original = try fs.reader(arena, original_key, &buffer);
    defer original.close();
    const source = try original.interface().allocRemaining(gpa, .limited(max_thumb_source));
    defer gpa.free(source);
    const made = try thumbs.make(gpa, fs.io, source, .{ .size = wanted, .content_type = original.attributes.content_type, .max_pixels = max_pixels });
    defer gpa.free(made.bytes);
    var content: std.Io.Reader = .fixed(made.bytes);
    try fs.write(thumb_key, &content, made.content_type, null);
}

/// Overwrites the destination. `error.NotFound` without the source.
pub fn copy(fs: Filesystem, arena: Allocator, source_key: Bytes, destination_key: Bytes) !void {
    switch (fs.backend) {
        .local => {},
        // S3 copies on its side.
        .s3 => |remote| {
            try checkKey(source_key);
            try checkKey(destination_key);
            const driver: Driver = .{ .s3 = remote.client };
            var call: S3.Call = .{ .arena = arena };
            return driver.copy(&call, destination_key, source_key) catch |err| return fs.remoteError(call, err);
        },
    }
    var buffer: [buffer_size]u8 = undefined;
    var source = try fs.reader(arena, source_key, &buffer);
    defer source.close();
    const found = source.attributes;
    try fs.store(destination_key, source.interface(), found.content_type, if (found.original_name.len > 0) found.original_name else null);
}

/// Every file whose key starts with `prefix`, in the order of the keys. Everything lives in `arena`.
pub fn list(fs: Filesystem, arena: Allocator, prefix: Bytes) ![]const Entry {
    var found: std.ArrayList(Entry) = .empty;
    const local = switch (fs.backend) {
        .local => |local| local,
        // S3 gives them in order.
        .s3 => |remote| {
            try fs.remoteList(remote, arena, prefix, &found, std.math.maxInt(usize));
            return found.items;
        },
    };
    try fs.walk(local, arena, prefix, &found, std.math.maxInt(usize));
    std.mem.sort(Entry, found.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lessThan);
    return found.items;
}

/// Adds the objects that start with `prefix`, page after page, until there are at least `limit`.
fn remoteList(fs: Filesystem, remote: Remote, arena: Allocator, prefix: Bytes, found: *std.ArrayList(Entry), limit: usize) !void {
    try checkKey(prefix);
    const driver: Driver = .{ .s3 = remote.client };
    var call: S3.Call = .{ .arena = arena };
    var token: Bytes = "";
    while (true) {
        const page = driver.listPaged(&call, .{ .prefix = prefix, .page_token = token }) catch |err| return fs.remoteError(call, err);
        for (page.objects) |object| {
            try found.append(arena, .{ .key = object.key, .size = std.math.cast(u64, object.size) orelse 0, .mod_time = nanoseconds(object.mod_time) });
        }
        token = page.next_page_token;
        if (token.len == 0 or found.items.len >= limit) return;
    }
}

/// Adds the files below the folder of `prefix` that match it, until there are `limit`.
fn walk(fs: Filesystem, local: Local, arena: Allocator, prefix: Bytes, found: *std.ArrayList(Entry), limit: usize) !void {
    var folders: std.ArrayList(Bytes) = .empty;
    if (std.mem.findScalarLast(u8, prefix, '/')) |last| {
        var buffer: [max_path]u8 = undefined;
        const start: Bytes = if (std.mem.trim(u8, prefix[0..last], "/.").len == 0 and std.mem.find(u8, prefix[0..last], "..") == null)
            ""
        else
            try keyPath(prefix[0..last], &buffer);
        try folders.append(arena, try arena.dupe(u8, start));
    } else try folders.append(arena, "");

    while (folders.pop()) |folder| {
        // A folder that can not be read is skipped.
        var dir = local.root.openDir(fs.io, if (folder.len == 0) "." else folder, .{ .iterate = true }) catch continue;
        defer dir.close(fs.io);
        var entries = dir.iterate();
        while (try entries.next(fs.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, attrs_extension)) continue;
            const path = if (folder.len == 0) try arena.dupe(u8, entry.name) else try std.mem.concat(arena, u8, &.{ folder, "/", entry.name });
            const key = try unescape(arena, path);
            if (entry.kind == .directory) {
                const shared = @min(key.len, prefix.len);
                if (std.mem.eql(u8, key[0..shared], prefix[0..shared])) try folders.append(arena, path);
                continue;
            }
            if (!std.mem.startsWith(u8, key, prefix)) continue;
            const stat = dir.statFile(fs.io, entry.name, .{}) catch continue;
            try found.append(arena, .{ .key = key, .size = stat.size, .mod_time = stat.mtime.nanoseconds });
            if (found.items.len == limit) return;
        }
    }
}

/// Also removes an empty folder. `error.NotFound` when there is nothing.
pub fn delete(fs: Filesystem, key: Bytes) !void {
    const hooks = fs.on_delete orelse return fs.remove(key);
    var event: DeleteEvent = .{ .filesystem = &fs, .file_key = key };
    try hooks.trigger(.failing, &event, &.{}, &.{.{ .call = removeEvent }});
}

fn removeEvent(_: ?*anyopaque, event: *DeleteEvent, _: *hook.Hook(DeleteEvent).Chain) anyerror!void {
    try event.filesystem.remove(event.file_key);
}

fn remove(fs: Filesystem, key: Bytes) !void {
    const local = switch (fs.backend) {
        .local => |local| local,
        // S3 takes a key that is not there as deleted.
        .s3 => |remote| {
            try checkKey(key);
            var arena: std.heap.ArenaAllocator = .init(remote.gpa);
            defer arena.deinit();
            const driver: Driver = .{ .s3 = remote.client };
            var call: S3.Call = .{ .arena = arena.allocator() };
            return driver.delete(&call, key) catch |err| return fs.remoteError(call, err);
        },
    };
    var buffer: [max_path]u8 = undefined;
    const path = try keyPath(key, &buffer);
    const stat = local.root.statFile(fs.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.NotFound,
        else => return err,
    };
    if (stat.kind == .directory) return local.root.deleteDir(fs.io, path);
    try local.root.deleteFile(fs.io, path);
    var side: [max_path + attrs_extension.len]u8 = undefined;
    local.root.deleteFile(fs.io, try std.fmt.bufPrint(&side, "{s}" ++ attrs_extension, .{path})) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Deletes every file that starts with `prefix`, and for a prefix that ends with "/" the folders that are left
/// empty. Tries all of them; `error.DeleteFailed` when some stayed.
pub fn deletePrefix(fs: Filesystem, arena: Allocator, prefix: Bytes) !void {
    if (prefix.len == 0) return error.EmptyPrefix;
    const is_folder = std.mem.endsWith(u8, prefix, "/");
    var folders: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (is_folder) try folders.put(arena, std.mem.trimEnd(u8, prefix, "/"), {});

    var failed = false;
    for (try fs.list(arena, prefix)) |entry| {
        fs.delete(entry.key) catch {
            failed = true;
            continue;
        };
        if (is_folder) if (std.mem.findScalarLast(u8, entry.key, '/')) |last| try folders.put(arena, entry.key[0..last], {});
    }

    // The deepest first. A folder that is not empty stays.
    const names = try arena.dupe(Bytes, folders.keys());
    std.mem.sort(Bytes, names, {}, struct {
        fn deeper(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.countScalar(u8, a, '/') > std.mem.countScalar(u8, b, '/');
        }
    }.deeper);
    for (names) |name| if (name.len > 0) fs.delete(name) catch {};
    if (failed) return error.DeleteFailed;
}

/// Whether no file is in the folder or below it.
pub fn isEmptyDir(fs: Filesystem, arena: Allocator, folder: Bytes) !bool {
    const prefix = if (folder.len == 0 or std.mem.endsWith(u8, folder, "/")) folder else try std.mem.concat(arena, u8, &.{ folder, "/" });
    var found: std.ArrayList(Entry) = .empty;
    const looked = switch (fs.backend) {
        .local => |local| fs.walk(local, arena, prefix, &found, 1),
        .s3 => |remote| fs.remoteList(remote, arena, prefix, &found, 1),
    };
    looked catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // As in Go: what can not be listed does not count as empty.
        else => return false,
    };
    return found.items.len == 0;
}

/// The answer for a request of the file under `key` (Go's Serve): see serve.zig. `error.NotFound` without it.
pub fn serve(fs: Filesystem, arena: Allocator, key: Bytes, name: Bytes, request: serving.Request) !serving.Response {
    const found = try fs.attributes(arena, key);
    const seconds: i64 = std.math.lossyCast(i64, @divFloor(found.mod_time, std.time.ns_per_s));
    var filled = request;
    fs.io.random(&filled.boundary_random);
    return serving.serve(arena, .{ .content_type = found.content_type, .size = found.size, .mod_time = seconds }, key, name, filled);
}

/// The body of what `serve` gave, out of `reader` of the same key.
pub fn writeBody(file: *Reader, response: serving.Response, writer: *std.Io.Writer) !void {
    if (response.message.len > 0) return writer.writeAll(response.message);
    if (response.parts.len == 0) {
        try file.seekTo(response.start);
        return file.interface().streamExact64(writer, response.length);
    }
    for (response.parts) |part| {
        try writer.writeAll(part.head);
        try file.seekTo(part.start);
        try file.interface().streamExact64(writer, part.length);
    }
    try writer.writeAll(response.tail);
}

test {
    _ = thumbs;
    _ = @import("filesystem_test.zig");
    _ = serving;
}
