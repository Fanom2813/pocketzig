// Partial port of: tools/filesystem/filesystem_test.go (missing: NewWriter, the multipart request answers)
//! Go runs them on the local disk; here they also run on S3, with the fake of s3/Fake.zig.
const std = @import("std");
const testing = std.testing;
const Filesystem = @import("Filesystem.zig");
const Hook = @import("../hook.zig").Hook;
const File = @import("file.zig");
const Fake = @import("s3/Fake.zig");
const thumb_test = @import("thumb_test.zig");
const Bytes = []const u8;

const png = "\x89PNG\r\n\x1a\n" ++ @as([70]u8, @splat(0));
const jpg = "\xFF\xD8\xFF\xE0" ++ @as([16]u8, @splat(0));
const webp = "RIFF\x24\x00\x00\x00WEBPVP8 ";

const Kind = enum { local, s3 };
const kinds = [_]Kind{ .local, .s3 };

const Env = struct {
    fake: Fake,
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    fs: Filesystem,

    /// createTestDir.
    fn init(env: *Env, kind: Kind) !void {
        env.arena = .init(testing.allocator);
        errdefer env.arena.deinit();
        env.fake = .init(testing.allocator);
        errdefer env.fake.deinit();
        env.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer env.tmp.cleanup();
        const dir = env.tmp.dir;
        try dir.createDirPath(testing.io, "empty");
        try dir.createDirPath(testing.io, "test");
        const attrs = "{{\"user.cache_control\":\"\",\"user.content_disposition\":\"\",\"user.content_encoding\":\"\",\"user.content_language\":\"\",\"user.content_type\":\"{s}\",\"user.metadata\":null}}";
        const files = [_]struct { Bytes, Bytes, Bytes }{
            .{ "test/sub1.txt", "sub1", "" },   .{ "test/sub2.txt", "sub2", "" },
            .{ "image.png", png, "image/png" }, .{ "image.jpg", jpg, "image/jpeg" },
            .{ "image.svg", "", "" },           .{ "image.webp", webp, "" },
            .{ "image_!@ special", png, "" },   .{ "image_noext", jpg, "image/jpeg" },
            .{ "style.css", "", "" },           .{ "main.js", "", "" },
            .{ "main.mjs", "", "" },            .{ "dummy.docx", "", "" },
            .{ "dummy.xlsx", "", "" },          .{ "dummy.pptx", "", "" },
        };
        if (kind == .s3) {
            for (files) |file| try env.fake.put(file[0], file[1], if (file[2].len > 0) file[2] else "application/octet-stream", &.{});
            env.fs = try .openS3(env.arena.allocator(), testing.allocator, testing.io, env.fake.client(), .{
                .bucket = "test_bucket",
                .region = "test_region",
                .endpoint = "https://example.com",
                .access_key = "123",
                .secret_key = "abc",
            });
            return;
        }
        for (files) |file| {
            try dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
            if (file[2].len == 0) continue;
            const name = try std.mem.concat(env.arena.allocator(), u8, &.{ file[0], ".attrs" });
            try dir.writeFile(testing.io, .{ .sub_path = name, .data = try env.arena.allocator().print(attrs, .{file[2]}) });
        }
        env.fs = try .openLocal(testing.io, try env.arena.allocator().print(".zig-cache/tmp/{s}", .{env.tmp.sub_path}));
    }

    fn deinit(env: *Env) void {
        env.fs.close();
        // Every response was closed.
        testing.expectEqual(0, env.fake.open) catch @panic("a response was not closed");
        env.fake.deinit();
        env.tmp.cleanup();
        env.arena.deinit();
    }

    fn a(env: *Env) std.mem.Allocator {
        return env.arena.allocator();
    }

    fn content(env: *Env, key: Bytes) !Bytes {
        var buffer: [16]u8 = undefined;
        var reader = try env.fs.reader(env.a(), key, &buffer);
        defer reader.close();
        return reader.interface().allocRemaining(env.a(), .limited(1 << 20));
    }
};

test "exists, attributes and reader" { // Exists, Attributes, GetReader
    for (kinds) |kind| try existsAndRead(kind);
}

fn existsAndRead(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    for ([_]struct { Bytes, bool }{ .{ "sub1.txt", false }, .{ "test/sub1.txt", true }, .{ "test/sub2.txt", true }, .{ "image.png", true }, .{ "test", false } }) |s| {
        try testing.expectEqual(s[1], try env.fs.exists(s[0]));
    }
    try testing.expectError(error.NotFound, env.fs.attributes(env.a(), "sub1.txt"));
    for ([_]struct { Bytes, Bytes }{ .{ "test/sub1.txt", "application/octet-stream" }, .{ "test/sub2.txt", "application/octet-stream" }, .{ "image.png", "image/png" } }) |s| {
        try testing.expectEqualStrings(s[1], (try env.fs.attributes(env.a(), s[0])).content_type);
    }
    try testing.expectError(error.NotFound, env.content("test/missing.txt"));
    try testing.expectEqualStrings("sub1", try env.content("test/sub1.txt"));
}

test "keys stay below the root" {
    var env: Env = undefined;
    try env.init(.local);
    defer env.deinit();
    for ([_]Bytes{ "", ".", "..", "a/..", "\xff" }) |key| try testing.expectError(error.InvalidKey, env.fs.exists(key));
    try testing.expectError(error.ReservedExtension, env.fs.exists("image.png.attrs"));
    // "../" is escaped, as fileblob does it, so it is a name and not a step up.
    try env.fs.upload("x", "../up.txt");
    try testing.expect(try env.fs.exists("../up.txt"));
    const found = try env.fs.list(env.a(), "..");
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("../up.txt", found[0].key);
}

test "delete and delete by prefix" { // Delete, DeletePrefixWithoutTrailingSlash, DeletePrefixWithTrailingSlash
    for (kinds) |kind| try deleting(kind);
}

fn deleting(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    // S3 does not say that there was nothing.
    if (kind == .local) try testing.expectError(error.NotFound, env.fs.delete("missing.txt")) else try env.fs.delete("missing.txt");
    try env.fs.delete("image.png");
    try testing.expect(!try env.fs.exists("image.png"));
    if (kind == .local) try testing.expectError(error.FileNotFound, env.tmp.dir.access(testing.io, "image.png.attrs", .{}));

    try testing.expectError(error.EmptyPrefix, env.fs.deletePrefix(env.a(), ""));
    try env.fs.deletePrefix(env.a(), "missing");
    try env.fs.deletePrefix(env.a(), "missing/");
    try env.fs.deletePrefix(env.a(), "test");
    try testing.expect(!try env.fs.exists("test/sub1.txt"));
    try testing.expect(!try env.fs.exists("test/sub2.txt"));
    // Without the slash the folder remains.
    if (kind == .local) try env.tmp.dir.access(testing.io, "test", .{});

    try env.fs.upload("sub1", "test/deep/sub1.txt");
    try env.fs.deletePrefix(env.a(), "test/");
    try testing.expectEqual(0, (try env.fs.list(env.a(), "test")).len);
    if (kind == .local) try testing.expectError(error.FileNotFound, env.tmp.dir.access(testing.io, "test", .{}));
}

test "is empty dir" {
    for (kinds) |kind| try emptyDirs(kind);
}

fn emptyDirs(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    for ([_]struct { Bytes, bool }{
        .{ "", false },     .{ "/", true },      .{ "missing", true }, .{ "missing/", true },
        .{ "test", false }, .{ "test/", false }, .{ "empty", true },   .{ "empty/", true },
    }) |s| try testing.expectEqual(s[1], try env.fs.isEmptyDir(env.a(), s[0]));
}

test "upload and upload file" { // Upload, UploadFile, UploadMultipart
    for (kinds) |kind| try uploading(kind);
}

fn uploading(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    try env.fs.upload("demo", "newdir/newkey.txt");
    try testing.expectEqualStrings("demo", try env.content("newdir/newkey.txt"));
    const uploaded = try env.fs.attributes(env.a(), "newdir/newkey.txt");
    try testing.expectEqualStrings("text/plain; charset=utf-8", uploaded.content_type);
    var md5: [16]u8 = undefined;
    std.crypto.hash.Md5.hash("demo", &md5, .{});
    try testing.expectEqualSlices(u8, &md5, &uploaded.md5.?);

    const path = try env.a().print(".zig-cache/tmp/{s}/source.jpg", .{env.tmp.sub_path});
    try env.tmp.dir.writeFile(testing.io, .{ .sub_path = "source.jpg", .data = jpg });
    const from_path = try File.fromPath(env.a(), testing.io, path);
    from_path.original_name = "test.txt";
    // A large part, to go through the buffer more than once.
    const large = try env.a().alloc(u8, 100_000);
    @memset(large, 'a');
    for ([_]struct { *File, Bytes }{ .{ from_path, jpg }, .{ try File.fromBytes(env.a(), testing.io, large, "test.txt"), large } }) |s| {
        try env.fs.uploadFile(s[0], "newdir/newkey.txt");
        try testing.expectEqualStrings(s[1], try env.content("newdir/newkey.txt"));
        try testing.expectEqualStrings("test.txt", (try env.fs.attributes(env.a(), "newdir/newkey.txt")).original_name);
    }
    if (kind == .s3) return;
    // Only the file and its attributes are left, no temporary ones.
    var dir = try env.tmp.dir.openDir(testing.io, "newdir", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| count += 1;
    try testing.expectEqual(2, count);
}

test "reuploadable file and copy" { // GetReuploadableFile, Copy
    for (kinds) |kind| try reuploading(kind);
}

fn reuploading(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    try testing.expectError(error.NotFound, env.fs.getFile(env.a(), "missing.txt", false));
    for ([_]bool{ true, false }) |preserve| {
        const file = try env.fs.getFile(env.a(), "test/sub1.txt", preserve);
        try testing.expectEqualStrings("sub1.txt", file.original_name);
        try testing.expectEqual(4, file.size);
        if (preserve) {
            try testing.expectEqualStrings("sub1.txt", file.name);
        } else try testing.expect(file.name.len > "sub1.txt.png".len);
        var buffer: [16]u8 = undefined;
        var open = try file.open(testing.io, &buffer);
        defer open.close(testing.io);
        try testing.expectEqualStrings("sub1", try open.reader().takeArray(4));
    }
    try testing.expectError(error.NotFound, env.fs.copy(env.a(), "image.png_copy", "image.png"));
    try env.fs.copy(env.a(), "image.png", "image.png_copy");
    const copied = try env.fs.attributes(env.a(), "image.png_copy");
    try testing.expectEqual(78, copied.size);
    try testing.expectEqualStrings("image/png", copied.content_type);

    // A file of one place, stored again.
    const file = try env.fs.getFile(env.a(), "image_noext", false);
    try testing.expect(std.mem.endsWith(u8, file.name, ".jpg"));
    try env.fs.uploadFile(file, "again.jpg");
    try testing.expectEqualStrings(jpg, try env.content("again.jpg"));
}

test "list" {
    for (kinds) |kind| try listing(kind);
}

fn listing(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    // Several pages.
    env.fake.page_size = 3;
    for ([_]struct { Bytes, []const Bytes }{
        .{ "", &.{ "dummy.docx", "dummy.pptx", "dummy.xlsx", "image.jpg", "image.png", "image.svg", "image.webp", "image_!@ special", "image_noext", "main.js", "main.mjs", "style.css", "test/sub1.txt", "test/sub2.txt" } },
        .{ "test", &.{ "test/sub1.txt", "test/sub2.txt" } },
        .{ "missing", &.{} },
    }) |s| {
        const got = try env.fs.list(env.a(), s[0]);
        try testing.expectEqual(s[1].len, got.len);
        for (s[1], got) |want, entry| try testing.expectEqualStrings(want, entry.key);
    }
}

test "serve" { // Serve, ServeSingleRange
    for (kinds) |kind| try serving(kind);
}

fn serving(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    try testing.expectError(error.NotFound, env.fs.serve(env.a(), "missing.txt", "test_name.txt", .{}));
    const Case = struct { Bytes, Bytes, Bytes, Bytes, Bytes, Bytes };
    for ([_]Case{
        .{ "test/sub1.txt", "test_name.txt", "", "attachment", "application/octet-stream", "4" },
        .{ "image.png", "test_name.png", "", "inline", "image/png", "78" },
        .{ "image.png", "test_name_download.png", "1", "attachment", "image/png", "78" },
        .{ "image.svg", "test_name.abc", "", "attachment", "image/svg+xml", "0" },
        .{ "style.css", "test_name", "", "attachment", "text/css", "0" },
        .{ "main.js", "test_name.abc", "", "attachment", "text/javascript", "0" },
        .{ "main.mjs", "test_name.abc", "", "attachment", "text/javascript", "0" },
        .{ "dummy.xlsx", "test_name.abc", "", "attachment", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "0" },
        .{ "dummy.docx", "test_name.abc", "", "attachment", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "0" },
        .{ "dummy.pptx", "test_name.abc", "", "attachment", "application/vnd.openxmlformats-officedocument.presentationml.presentation", "0" },
    }) |s| {
        const got = try env.fs.serve(env.a(), s[0], s[1], .{ .download = s[2] });
        try testing.expectEqual(200, got.status);
        try testing.expectEqualStrings(try env.a().print("{s}; filename=\"{s}\"", .{ s[3], s[1] }), got.header("Content-Disposition").?);
        try testing.expectEqualStrings(s[4], got.header("Content-Type").?);
        try testing.expectEqualStrings(s[5], got.header("Content-Length").?);
        try testing.expectEqualStrings("default-src 'none'; media-src 'self'; style-src 'unsafe-inline'; sandbox", got.header("Content-Security-Policy").?);
        try testing.expectEqualStrings("max-age=2592000, stale-while-revalidate=86400", got.header("Cache-Control").?);
    }
    // "custom header": which headers give way to ones that are set already.
    const got = try env.fs.serve(env.a(), "test/sub2.txt", "test_name.txt", .{});
    for (got.headers) |header| {
        const keeps = for ([_]Bytes{ "Content-Disposition", "Content-Type", "Content-Security-Policy", "Cache-Control" }) |name| {
            if (std.mem.eql(u8, name, header.name)) break true;
        } else false;
        try testing.expectEqual(keeps, header.if_missing);
    }
    const part = try env.fs.serve(env.a(), "image.png", "image.png", .{ .range = "bytes=0-20" });
    try testing.expectEqual(206, part.status);
    try testing.expectEqualStrings("bytes 0-20/78", part.header("Content-Range").?);
    try testing.expectEqualStrings("21", part.header("Content-Length").?);
}

test "serve several ranges" { // ServeMultiRange
    for (kinds) |kind| try severalRanges(kind);
}

fn severalRanges(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    const got = try env.fs.serve(env.a(), "image.png", "test.png", .{ .range = "bytes=0-20, 25-30" });
    try testing.expectEqual(206, got.status);
    try testing.expect(std.mem.startsWith(u8, got.header("Content-Type").?, "multipart/byteranges; boundary="));
    var reader_buffer: [16]u8 = undefined;
    var file = try env.fs.reader(env.a(), "image.png", &reader_buffer);
    defer file.close();
    var whole: std.Io.Writer.Allocating = .init(env.a());
    try file.interface().streamExact64(&whole.writer, file.attributes.size);
    var body: std.Io.Writer.Allocating = .init(env.a());
    try Filesystem.writeBody(&file, got, &body.writer);
    try testing.expectEqual(got.length, body.written().len);
    const first = try std.mem.concat(env.a(), u8, &.{ "Content-Range: bytes 0-20/78\r\nContent-Type: image/png\r\n\r\n", whole.written()[0..21], "\r\n--" });
    try testing.expect(std.mem.find(u8, body.written(), first) != null);
    try testing.expect(std.mem.find(u8, body.written(), "bytes 25-30/78") != null);
}

fn Counter(comptime Event: type) type {
    return struct {
        fn call(ctx: ?*anyopaque, _: *Event, chain: *Hook(Event).Chain) anyerror!void {
            const calls: *usize = @ptrCast(@alignCast(ctx.?)); // Bound with one.
            calls.* += 1;
            try chain.next();
        }
    };
}

test "the hooks of writing and deleting" { // checkHooks of the Go tests
    for (kinds) |kind| try hooked(kind);
}

fn hooked(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    var writers: Hook(Filesystem.NewWriterEvent) = .init(testing.allocator, testing.io);
    defer writers.deinit();
    var deletes: Hook(Filesystem.DeleteEvent) = .init(testing.allocator, testing.io);
    defer deletes.deinit();
    var written: usize = 0;
    var deleted: usize = 0;
    _ = try writers.bind(.{ .ctx = &written, .call = Counter(Filesystem.NewWriterEvent).call });
    _ = try deletes.bind(.{ .ctx = &deleted, .call = Counter(Filesystem.DeleteEvent).call });
    env.fs.on_new_writer = &writers;
    env.fs.on_delete = &deletes;

    try env.fs.upload("demo", "newdir/newkey.txt");
    try testing.expectEqualStrings("demo", try env.content("newdir/newkey.txt"));
    try env.fs.uploadFile(try File.fromBytes(env.a(), testing.io, "text", "test.txt"), "newdir/other.txt");
    try testing.expectEqual(2, written);
    // A copy is no new writer.
    try env.fs.copy(env.a(), "image.png", "image_copy.png");
    try testing.expectEqual(2, written);
    try testing.expectEqual(0, deleted);

    env.fs.delete("missing.txt") catch |err| try testing.expectEqual(error.NotFound, err);
    try env.fs.delete("image.png");
    try testing.expectEqual(2, deleted);
    deleted = 0;
    try testing.expectError(error.EmptyPrefix, env.fs.deletePrefix(env.a(), ""));
    try env.fs.deletePrefix(env.a(), "missing");
    try env.fs.deletePrefix(env.a(), "test");
    try testing.expectEqual(2, deleted);
    deleted = 0;
    try env.fs.upload("a", "test/sub1.txt");
    try env.fs.upload("b", "test/sub2.txt");
    try env.fs.deletePrefix(env.a(), "missing/");
    try env.fs.deletePrefix(env.a(), "test/");
    // The two files and the folder of each prefix.
    try testing.expectEqual(4, deleted);
}

test "S3 failures and the text of them" {
    var env: Env = undefined;
    try env.init(.s3);
    defer env.deinit();
    var diagnostic: Filesystem.Diagnostic = .{ .arena = env.a() };
    env.fs.diagnostic = &diagnostic;
    env.fake.status = 403;
    const text = "403 Broken\n(RAW: <Error><Code>Broken</Code></Error>)";
    try testing.expectError(error.S3Response, env.fs.upload("x", "a"));
    try testing.expectEqualStrings(text, diagnostic.message);
    try testing.expectError(error.S3Response, env.fs.exists("a"));
    try testing.expectError(error.S3Response, env.fs.list(env.a(), ""));
    try testing.expectError(error.S3Response, env.fs.copy(env.a(), "a", "b"));
    try testing.expectError(error.S3Response, env.fs.delete("a"));
    try testing.expect(!try env.fs.isEmptyDir(env.a(), "missing"));
    env.fake.status = 404;
    try testing.expectError(error.NotFound, env.fs.attributes(env.a(), "a"));
    try testing.expect(!try env.fs.exists("a"));
}

test "an S3 filesystem needs its settings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .init(testing.allocator);
    defer fake.deinit();
    var config: Filesystem.S3Config = .{ .bucket = "", .region = "r", .endpoint = "e", .access_key = "", .secret_key = "" };
    try testing.expectError(error.MissingBucket, Filesystem.openS3(arena.allocator(), testing.allocator, testing.io, fake.client(), config));
    config.bucket = "b";
    var fs = try Filesystem.openS3(arena.allocator(), testing.allocator, testing.io, fake.client(), config);
    fs.close();
}

test "a stored file is read from any place" {
    var env: Env = undefined;
    try env.init(.s3);
    defer env.deinit();
    try env.fs.upload("0123456789", "digits");
    var buffer: [4]u8 = undefined;
    var reader = try env.fs.reader(env.a(), "digits", &buffer);
    defer reader.close();
    const before = env.fake.requests;
    var two: [2]u8 = undefined;
    for ([_]struct { u64, Bytes }{ .{ 6, "67" }, .{ 1, "12" }, .{ 8, "89" } }) |case| {
        try reader.seekTo(case[0]);
        try reader.interface().readSliceAll(&two);
        try testing.expectEqualStrings(case[1], &two);
    }
    // One request for each place, none past the end.
    try testing.expectEqual(before + 3, env.fake.requests);
    try reader.seekTo(10);
    try testing.expectError(error.EndOfStream, reader.interface().readSliceAll(&two));
    try testing.expectEqual(before + 3, env.fake.requests);
}

test "create thumb" { // CreateThumb
    for (kinds) |kind| try thumbsOf(kind);
}

fn thumbsOf(kind: Kind) !void {
    var env: Env = undefined;
    try env.init(kind);
    defer env.deinit();
    const a = env.a();
    const color: [3]u8 = .{ 10, 20, 30 };
    // The last is a JPEG without extension: the stored type decides.
    for ([_]struct { Bytes, Bytes, Bytes }{
        .{ "picture.png", "image/png", try thumb_test.picture(a, .png, 5, 5, color) },
        .{ "picture.jpg", "image/jpeg", try thumb_test.picture(a, .jpeg, 5, 5, color) },
        .{ "picture.webp", "image/webp", &thumb_test.webp },
        .{ "picture_noext", "image/jpeg", try thumb_test.picture(a, .jpeg, 5, 5, color) },
    }) |s| {
        if (kind == .s3) {
            try env.fake.put(s[0], s[2], s[1], &.{});
        } else {
            try env.tmp.dir.writeFile(testing.io, .{ .sub_path = s[0], .data = s[2] });
            const name = try std.mem.concat(a, u8, &.{ s[0], ".attrs" });
            try env.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = try a.print("{{\"user.content_type\":\"{s}\"}}", .{s[1]}) });
        }
    }
    var writers: Hook(Filesystem.NewWriterEvent) = .init(testing.allocator, testing.io);
    defer writers.deinit();
    var written: usize = 0;
    _ = try writers.bind(.{ .ctx = &written, .call = Counter(Filesystem.NewWriterEvent).call });
    env.fs.on_new_writer = &writers;

    const gpa = testing.allocator;
    try testing.expectError(error.NotFound, env.fs.createThumb(a, gpa, "missing.txt", "t", "100x100", 0));
    try testing.expectError(error.UnknownImageFormat, env.fs.createThumb(a, gpa, "test/sub1.txt", "t", "100x100", 0));
    try testing.expectError(error.InvalidThumbSize, env.fs.createThumb(a, gpa, "picture.png", "t", "invalid", 0));
    // A folder is in the way.
    if (kind == .local) try testing.expect(std.meta.isError(env.fs.createThumb(a, gpa, "picture.png", "test", "100x100", 0)));
    written = 0;
    var count: usize = 0;
    for ([_][3]Bytes{
        .{ "picture.png", "0x100", "image/png" },      .{ "picture.png", "100x0", "image/png" },
        .{ "picture.png", "100x100", "image/png" },    .{ "picture.png", "100x100t", "image/png" },
        .{ "picture.png", "100x100b", "image/png" },   .{ "picture.png", "100x100f", "image/png" },
        .{ "picture.jpg", "100x100", "image/jpeg" },   .{ "picture.webp", "100x100", "image/png" },
        .{ "picture_noext", "100x100", "image/jpeg" },
    }) |s| {
        const target = try a.print("thumbs/{s}_{s}", .{ s[1], s[0] });
        try env.fs.createThumb(a, gpa, s[0], target, s[1], 0);
        try testing.expectEqualStrings(s[2], (try env.fs.attributes(a, target)).content_type);
        const made = try env.content(target);
        try testing.expectEqualStrings(if (std.mem.eql(u8, s[2], "image/png")) "\x89PNG" else "\xff\xd8\xff\xe0", made[0..4]);
        count += 1;
        try testing.expectEqual(count, written);
    }
}
