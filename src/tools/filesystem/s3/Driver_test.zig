// Ported from: tools/filesystem/internal/s3blob/s3blob_test.go
const std = @import("std");
const testing = std.testing;
const DateTime = @import("../../types/DateTime.zig");
const S3 = @import("S3.zig");
const Driver = @import("Driver.zig");
const mock_client = @import("mock.zig");
const Mock = mock_client.Mock;
const Stub = mock_client.Stub;
const Header = S3.http.Header;
const expectEqual = testing.expectEqual;
const expectString = testing.expectEqualStrings;

const host = "https://test_bucket.example.com/";

fn expectDate(expected: []const u8, date: DateTime) !void {
    var buffer: [48]u8 = undefined;
    try expectString(expected, date.string(&buffer));
}

const md5 = [16]u8{ 0xce, 0x5b, 0xe8, 0xb6, 0xf5, 0x36, 0x45, 0xc5, 0x96, 0x30, 0x6c, 0x45, 0x72, 0xec, 0xe5, 0x21 };

test "New" {
    var mock: Mock = .{ .stubs = &.{} };
    for ([_]struct { []const u8, []const u8, []const u8, ?anyerror }{
        .{ "", "", "", error.MissingBucket },
        .{ "", "b", "c", error.MissingBucket },
        .{ "a", "b", "", error.MissingEndpoint },
        .{ "a", "", "c", error.MissingRegion },
        .{ "a", "b", "c", null },
    }) |case| {
        const s3: S3 = .{ .client = mock.client(), .io = testing.io, .bucket = case[0], .region = case[1], .endpoint = case[2] };
        if (case[3]) |err| try testing.expectError(err, Driver.init(&s3)) else _ = try Driver.init(&s3);
    }
}

test "DriverNormilizeError" {
    for ([_]struct { anyerror, ?S3.ResponseError, bool }{
        .{ error.Test, null, false },
        .{ error.S3Response, .{ .status = 123 }, false },
        .{ error.S3Response, .{ .status = 404 }, true },
        .{ error.S3Response, .{ .code = "test" }, false },
        .{ error.S3Response, .{ .code = "NoSuchBucket" }, true },
        .{ error.S3Response, .{ .code = "NoSuchKey" }, true },
        .{ error.S3Response, .{ .code = "NotFound" }, true },
        .{ error.NotFound, null, true },
    }) |case| {
        try expectEqual(case[2], Driver.normalizeError(case[0], case[1]) == error.NotFound);
    }
}

const Env = struct {
    arena: std.heap.ArenaAllocator,
    mock: Mock,
    s3: S3,
    call: S3.Call,

    fn init(env: *Env, stubs: []const Stub) !Driver {
        env.arena = .init(testing.allocator);
        env.mock = .{ .stubs = stubs };
        env.s3 = env.mock.s3("https://example.com");
        env.call = .{ .arena = env.arena.allocator() };
        return .init(&env.s3);
    }
};

test "DriverDeleteEscaping" {
    var env: Env = undefined;
    const driver = try env.init(&.{.{ .method = .DELETE, .url = host ++ "..__0x2f__abc/test/" }});
    defer env.arena.deinit();
    try driver.delete(&env.call, "../abc/test/");
    try env.mock.expectNoRemaining();
}

test "DriverCopyEscaping" {
    var env: Env = undefined;
    const driver = try env.init(&.{.{
        .method = .PUT,
        .url = host ++ "..__0x2f__a/",
        .expect = &.{.{ .name = "x-amz-copy-source", .value = "test_bucket%2F..__0x2f__b%2F" }},
        .answer = "<CopyObjectResult></CopyObjectResult>",
    }});
    defer env.arena.deinit();
    try driver.copy(&env.call, "../a/", "../b/");
    try env.mock.expectNoRemaining();
}

test "DriverAttributes" {
    var env: Env = undefined;
    const driver = try env.init(&.{.{ .method = .HEAD, .url = host ++ "..__0x2f__a/", .headers = &.{
        .{ .name = "Last-Modified", .value = "Mon, 01 Feb 2025 03:04:05 GMT" },
        .{ .name = "Cache-Control", .value = "test_cache" },
        .{ .name = "Content-Disposition", .value = "test_disposition" },
        .{ .name = "Content-Encoding", .value = "test_encoding" },
        .{ .name = "Content-Language", .value = "test_language" },
        .{ .name = "Content-Type", .value = "test_type" },
        .{ .name = "Content-Range", .value = "test_range" },
        .{ .name = "Etag", .value = "\"ce5be8b6f53645c596306c4572ece521\"" },
        .{ .name = "Content-Length", .value = "100" },
        .{ .name = "x-amz-meta-AbC%40", .value = "%40test_meta_a" },
        .{ .name = "x-amz-meta-Def", .value = "test_meta_b" },
    } }});
    defer env.arena.deinit();
    const attributes = try driver.attributes(&env.call, "../a/");
    try expectString("test_cache", attributes.cache_control);
    try expectString("test_disposition", attributes.content_disposition);
    try expectString("test_encoding", attributes.content_encoding);
    try expectString("test_language", attributes.content_language);
    try expectString("test_type", attributes.content_type);
    try expectEqual(2, attributes.metadata.len);
    try expectString("abc@", attributes.metadata[0].name);
    try expectString("@test_meta_a", attributes.metadata[0].value);
    try expectString("def", attributes.metadata[1].name);
    try expectString("test_meta_b", attributes.metadata[1].value);
    try expectDate("2025-02-01 03:04:05.000Z", attributes.mod_time);
    try expectEqual(100, attributes.size);
    try expectEqual(md5, attributes.md5.?);
    try expectString("\"ce5be8b6f53645c596306c4572ece521\"", attributes.etag);
    try env.mock.expectNoRemaining();
}

const page_answer =
    \\
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
    \\  <Name>example</Name>
    \\  <ContinuationToken>ct</ContinuationToken>
    \\  <NextContinuationToken>test_next</NextContinuationToken>
    \\  <StartAfter>example0.txt</StartAfter>
    \\  <KeyCount>1</KeyCount>
    \\  <MaxKeys>3</MaxKeys>
    \\  <Contents>
    \\    <Key>..__0x2f__prefixB/test/example.txt</Key>
    \\    <LastModified>2025-01-01T01:02:03.123Z</LastModified>
    \\    <ETag>"ce5be8b6f53645c596306c4572ece521"</ETag>
    \\    <Size>123</Size>
    \\  </Contents>
    \\  <Contents>
    \\    <Key>prefixA/..__0x2f__escape.txt</Key>
    \\    <LastModified>2025-01-02T01:02:03.123Z</LastModified>
    \\    <Size>456</Size>
    \\  </Contents>
    \\  <CommonPrefixes>
    \\    <Prefix>prefixA</Prefix>
    \\  </CommonPrefixes>
    \\  <CommonPrefixes>
    \\    <Prefix>..__0x2f__prefixB</Prefix>
    \\  </CommonPrefixes>
    \\</ListBucketResult>
;

test "DriverListPaged" {
    var env: Env = undefined;
    const driver = try env.init(&.{
        .{ .method = .GET, .url = host ++ "?list-type=2&max-keys=1000", .answer = page_answer },
        .{ .method = .GET, .url = host ++ "?continuation-token=test_token&delimiter=test_delimiter&list-type=2&max-keys=123&prefix=test_prefix", .answer = page_answer },
    });
    defer env.arena.deinit();
    for ([_]Driver.ListOptions{
        .{},
        .{ .prefix = "test_prefix", .delimiter = "test_delimiter", .page_size = 123, .page_token = "test_token" },
    }) |options| {
        const page = try driver.listPaged(&env.call, options);
        try expectString("test_next", page.next_page_token);
        try expectEqual(4, page.objects.len);
        for (page.objects, [_]struct { []const u8, []const u8, i64, ?[16]u8, bool }{
            .{ "../prefixB", "", 0, null, true },
            .{ "../prefixB/test/example.txt", "2025-01-01 01:02:03.123Z", 123, md5, false },
            .{ "prefixA", "", 0, null, true },
            .{ "prefixA/../escape.txt", "2025-01-02 01:02:03.123Z", 456, null, false },
        }) |object, expected| {
            try expectString(expected[0], object.key);
            try expectDate(expected[1], object.mod_time);
            try expectEqual(expected[2], object.size);
            try expectEqual(expected[3], object.md5);
            try expectEqual(expected[4], object.is_dir);
        }
    }
    try env.mock.expectNoRemaining();
}

test "DriverNewRangeReader" {
    const modified: Header = .{ .name = "Last-Modified", .value = "Mon, 01 Feb 2025 03:04:05 GMT" };
    const content_type: Header = .{ .name = "Content-Type", .value = "test_ct" };
    const length: Header = .{ .name = "Content-Length", .value = "123" };
    for ([_]struct { i64, i64, []const u8, []const Header, i64 }{
        .{ 0, 0, "bytes=0-0", &.{ modified, content_type, length }, 123 },
        // The range takes precedence over the length.
        .{ 10, -1, "bytes=10-", &.{ modified, content_type, .{ .name = "Content-Range", .value = "bytes 1-1/456" }, length }, 456 },
        .{ 10, 0, "bytes=10-10", &.{ modified, content_type }, 0 },
        .{ 10, 20, "bytes=10-29", &.{ modified, content_type, .{ .name = "Content-Range", .value = "bytes invalid-456" }, length }, 123 },
    }) |case| {
        var env: Env = undefined;
        const driver = try env.init(&.{.{
            .method = .GET,
            .url = host ++ "..__0x2f__abc/test.txt",
            .expect = &.{.{ .name = "Range", .value = case[2] }},
            .headers = case[3],
            .answer = "test",
        }});
        defer env.arena.deinit();
        var reader = try driver.newRangeReader(&env.call, "../abc/test.txt", case[0], case[1]);
        const body = try reader.interface().allocRemaining(env.arena.allocator(), .unlimited);
        try expectString(if (case[1] == 0) "" else "test", body);
        try expectString("test_ct", reader.content_type);
        try expectDate("2025-02-01 03:04:05.000Z", reader.mod_time);
        try expectEqual(case[4], reader.size);
        reader.close();
        try env.mock.expectNoRemaining();
    }
}

test "DriverNewTypedWriter" {
    var env: Env = undefined;
    const driver = try env.init(&.{.{ .method = .PUT, .url = host ++ "..__0x2f__abc/test/", .body = "test", .expect = &.{
        .{ .name = "cache-control", .value = "test_cache_control" },
        .{ .name = "content-disposition", .value = "test_content_disposition" },
        .{ .name = "content-encoding", .value = "test_content_encoding" },
        .{ .name = "content-language", .value = "test_content_language" },
        .{ .name = "content-type", .value = "test_ct" },
        .{ .name = "content-md5", .value = "dGVzdA==" },
        .{ .name = "x-amz-meta-__0x40__test_meta_a", .value = "@test" },
    } }});
    defer env.arena.deinit();
    var content: std.Io.Reader = .fixed("test");
    try driver.upload(&env.call, testing.allocator, "../abc/test/", &content, "test_ct", .{
        .cache_control = "test_cache_control",
        .content_disposition = "test_content_disposition",
        .content_encoding = "test_content_encoding",
        .content_language = "test_content_language",
        .content_md5 = "test",
        .metadata = &.{.{ .name = "@test_meta_a", .value = "@test" }},
    });
    try env.mock.expectNoRemaining();
}

test "an empty upload" {
    var env: Env = undefined;
    const driver = try env.init(&.{.{ .method = .PUT, .url = host ++ "a", .body = "", .expect = &.{.{ .name = "Content-Length", .value = "0" }} }});
    defer env.arena.deinit();
    var content: std.Io.Reader = .fixed("");
    try driver.upload(&env.call, testing.allocator, "a", &content, "text/plain", .{});
    try env.mock.expectNoRemaining();
}
