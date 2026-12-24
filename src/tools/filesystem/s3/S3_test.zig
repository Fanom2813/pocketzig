// Ported from: tools/filesystem/internal/s3blob/s3/s3_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/error_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/get_object_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/head_object_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/delete_object_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/copy_object_test.go
// Ported from: tools/filesystem/internal/s3blob/s3/list_objects_test.go
const std = @import("std");
const testing = std.testing;
const DateTime = @import("../../types/DateTime.zig");
const S3 = @import("S3.zig");
const mock_client = @import("mock.zig");
const Mock = mock_client.Mock;
const Header = S3.http.Header;
const expectEqual = testing.expectEqual;
const expectString = testing.expectEqualStrings;

const signed: Header = .{ .name = "Authorization", .value = "~Credential=123/" };
const extra: Header = .{ .name = "test_header", .value = "test" };

fn expectDate(expected: []const u8, date: DateTime) !void {
    var buffer: [48]u8 = undefined;
    try expectString(expected, date.string(&buffer));
}

test "S3URL" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const path = "/test_key/a/b c@d?a=@1&b=!2#@a b c";
    const escaped = "/test_key/a/b%20c%40d?a=@1&b=!2#@a b c";
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "example.com/", false, "https://test_bucket.example.com" },
        .{ "https://example.com/", false, "https://test_bucket.example.com" },
        .{ "http://example.com/", false, "http://test_bucket.example.com" },
        .{ "example.com/", true, "https://example.com/test_bucket" },
        .{ "http://example.com/", true, "http://example.com/test_bucket" },
    }) |case| {
        var mock: Mock = .{ .stubs = &.{} };
        var s3 = mock.s3(case[0]);
        s3.use_path_style = case[1];
        const expected = try std.mem.concat(arena.allocator(), u8, &.{ case[2], escaped });
        try expectString(expected, try s3.url(arena.allocator(), path));
    }
}

test "S3URL of targets that Go reads differently" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{} };
    const s3 = mock.s3("example.com");
    // As url.Parse does: an escape is read, a scheme takes the path, what can not be read stays.
    for ([_][2][]const u8{
        .{ "a%2Fb c", "a/b%20c" }, .{ "a:b", "" },             .{ "1:b c", "1:b c" },
        .{ "a%zz b", "a%zz b" },   .{ "//host/x y", "x%20y" }, .{ "a#frag", "a" },
    }) |case| {
        const expected = try std.mem.concat(arena.allocator(), u8, &.{ "https://test_bucket.example.com/", case[1] });
        try expectString(expected, try s3.url(arena.allocator(), case[0]));
    }
}

test "S3SignAndSend" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const date: Header = .{ .name = "x-amz-date", .value = "20250102T150405Z" };
    const scope = "/20250102/test_region/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=";
    const special = "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 -_.~!@&*():=$()?a=1&@b=@2#@a b c";
    const Case = struct { path: []const u8, url: []const u8, access: []const u8, secret: []const u8, headers: []const Header, expect: []const Header };
    const plain = [_]Header{
        .{ .name = "Host", .value = "test_bucket.example.com" },
        .{ .name = "Accept-Encoding", .value = "identity" },
        .{ .name = "X-Amz-Content-Sha256", .value = "UNSIGNED-PAYLOAD" },
        .{ .name = "X-Amz-Date", .value = "20250102T150405Z" },
    };
    for ([_]Case{
        .{ .path = "/test", .url = "https://test_bucket.example.com/test", .access = "123", .secret = "abc", .headers = &.{date}, .expect = &(plain ++ [_]Header{.{ .name = "Authorization", .value = "AWS4-HMAC-SHA256 Credential=123" ++ scope ++ "ea093662bc1deef08dfb4ac35453dfaad5ea89edf102e9dd3b7156c9a27e4c1f" }}) },
        .{ .path = "/test", .url = "https://test_bucket.example.com/test", .access = "456", .secret = "def", .headers = &.{date}, .expect = &(plain ++ [_]Header{.{ .name = "Authorization", .value = "AWS4-HMAC-SHA256 Credential=456" ++ scope ++ "17510fa1f724403dd0a563b61c9b31d1d718f877fcbd75455620d17a8afce5fb" }}) },
        .{ .path = special, .url = "https://test_bucket.example.com/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789%20-_.~%21%40%26%2A%28%29%3A%3D%24%28%29?a=1&@b=@2#@a%20b%20c", .access = "456", .secret = "def", .headers = &.{date}, .expect = &(plain ++ [_]Header{.{ .name = "Authorization", .value = "AWS4-HMAC-SHA256 Credential=456" ++ scope ++ "9458a033554f52913801b3de16f54409b36ed25c6da3aed14e64439500e2c5e1" }}) },
        .{
            .path = "/test",
            .url = "https://test_bucket.example.com/test",
            .access = "123",
            .secret = "abc",
            .headers = &.{
                date,
                .{ .name = "x-amz-content-sha256", .value = "test_sha256" },
                .{ .name = "x-amz-example", .value = "123" },
                .{ .name = "x-amz-meta-a", .value = "456" },
                .{ .name = "content-type", .value = "image/png" },
                .{ .name = "accept-encoding", .value = "custom" },
                .{ .name = "x-test", .value = "789" },
            },
            .expect = &.{
                .{ .name = "authorization", .value = "AWS4-HMAC-SHA256 Credential=123/20250102/test_region/s3/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-example;x-amz-meta-a, Signature=86dccbcd012c33073dc99e9d0a9e0b717a4d8c11c37848cfa9a4a02716bc0db3" },
                .{ .name = "host", .value = "test_bucket.example.com" },
                .{ .name = "accept-encoding", .value = "custom" },
                .{ .name = "x-amz-date", .value = "20250102T150405Z" },
                .{ .name = "x-amz-content-sha256", .value = "test_sha256" },
                .{ .name = "x-amz-example", .value = "123" },
                .{ .name = "x-amz-meta-a", .value = "456" },
                .{ .name = "x-test", .value = "789" },
            },
        },
    }) |case| {
        var mock: Mock = .{ .stubs = &.{.{ .method = .GET, .url = case.url, .expect = case.expect, .body = "test_request", .answer = "test_response" }} };
        var s3 = mock.s3("https://example.com/");
        s3.access_key = case.access;
        s3.secret_key = case.secret;
        var call: S3.Call = .{ .arena = arena.allocator() };
        var body: std.Io.Reader = .fixed("test_request");
        const response = try s3.signAndSend(&call, .{
            .method = .GET,
            .url = try s3.url(arena.allocator(), case.path),
            .headers = case.headers,
            .body = &body,
            .content_length = 12,
        });
        try expectString("test_response", try response.body.allocRemaining(arena.allocator(), .unlimited));
        response.close();
        try mock.expectNoRemaining();
    }
}

test "S3SignAndSend with the time of the clock" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{ .method = .GET, .url = "*", .expect = &.{.{ .name = "x-amz-date", .value = "~Z" }} }} };
    const s3 = mock.s3("https://example.com");
    var call: S3.Call = .{ .arena = arena.allocator() };
    (try s3.signAndSend(&call, .{ .method = .GET, .url = "https://test_bucket.example.com/a" })).close();
    try mock.expectNoRemaining();
}

test "ResponseError serialization" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const raw =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<Error>
        \\  <Code>test_code</Code>
        \\  <Message>test_message</Message>
        \\  <RequestId>test_request_id</RequestId>
        \\  <Resource>test_resource</Resource>
        \\</Error>
    ;
    var response: S3.ResponseError = .{ .status = 123, .raw = "test" };
    try expectEqual(null, try S3.readError(arena.allocator(), raw, &response));
    try expectString("test_code", response.code);
    try expectString("test_message", response.message);
    try expectString("test_request_id", response.request_id);
    try expectString("test_resource", response.resource);
    try expectEqual(123, response.status);
}

test "ResponseError text" {
    var buffer: [128]u8 = undefined;
    for ([_]struct { S3.ResponseError, []const u8 }{
        .{ .{}, "0 S3ResponseError" },
        .{ .{ .status = 123, .code = "test_code", .message = "test_message" }, "123 test_code: test_message" },
        .{ .{ .status = 123, .code = "test_code", .message = "test_message", .raw = "test_raw" }, "123 test_code: test_message\n(RAW: test_raw)" },
    }) |case| {
        try expectString(case[1], try std.fmt.bufPrint(&buffer, "{f}", .{case[0]}));
    }
}

test "error answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "", "403 S3ResponseError" },
        .{ "test", "EOF\n403 S3ResponseError\n(RAW: test)" },
        .{ "<a></a>", "expected element type <Error> but have <a>\n403 S3ResponseError\n(RAW: <a></a>)" },
        .{ "<Error><Code>Denied</Code></Error>", "403 Denied\n(RAW: <Error><Code>Denied</Code></Error>)" },
    }) |case| {
        var mock: Mock = .{ .stubs = &.{.{ .method = .GET, .url = "*", .status = 403, .answer = case[0] }} };
        const s3 = mock.s3("example.com");
        var call: S3.Call = .{ .arena = arena.allocator() };
        try testing.expectError(error.S3Response, s3.getObject(&call, "a", &.{}));
        try expectString(case[1], try call.message(error.S3Response));
        try mock.expectNoRemaining();
    }
}

const head_headers = [_]Header{
    .{ .name = "Last-Modified", .value = "Mon, 01 Feb 2025 03:04:05 GMT" },
    .{ .name = "Cache-Control", .value = "test_cache" },
    .{ .name = "Content-Disposition", .value = "test_disposition" },
    .{ .name = "Content-Encoding", .value = "test_encoding" },
    .{ .name = "Content-Language", .value = "test_language" },
    .{ .name = "Content-Type", .value = "test_type" },
    .{ .name = "Content-Range", .value = "test_range" },
    .{ .name = "Etag", .value = "test_etag" },
    .{ .name = "Content-Length", .value = "100" },
    .{ .name = "x-amz-meta-AbC", .value = "test_meta_a" },
    .{ .name = "x-amz-meta-Def", .value = "test_meta_b" },
};

fn expectHead(head: S3.Head) !void {
    try expectEqual(2, head.metadata.len);
    try expectString("abc", head.metadata[0].name);
    try expectString("test_meta_a", head.metadata[0].value);
    try expectString("def", head.metadata[1].name);
    try expectString("test_meta_b", head.metadata[1].value);
    try expectDate("2025-02-01 03:04:05.000Z", head.last_modified);
    try expectString("test_cache", head.cache_control);
    try expectString("test_disposition", head.content_disposition);
    try expectString("test_encoding", head.content_encoding);
    try expectString("test_language", head.content_language);
    try expectString("test_type", head.content_type);
    try expectString("test_range", head.content_range);
    try expectString("test_etag", head.etag);
    try expectEqual(100, head.content_length);
}

test "S3GetObject" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{ .method = .GET, .url = "http://test_bucket.example.com/test_key", .expect = &.{ extra, signed }, .headers = &head_headers, .answer = "test" }} };
    const s3 = mock.s3("http://example.com");
    var call: S3.Call = .{ .arena = arena.allocator() };
    const object = try s3.getObject(&call, "test_key", &.{extra});
    try expectString("test", try object.body().allocRemaining(arena.allocator(), .unlimited));
    try expectHead(object.head);
    object.close();
    try mock.expectNoRemaining();
}

test "S3HeadObject" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{ .method = .HEAD, .url = "http://test_bucket.example.com/test_key", .expect = &.{ extra, signed }, .headers = &head_headers }} };
    const s3 = mock.s3("http://example.com");
    var call: S3.Call = .{ .arena = arena.allocator(), .headers = &.{extra} };
    try expectHead(try s3.headObject(&call, "test_key"));
    try mock.expectNoRemaining();
}

test "S3DeleteObject" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{ .method = .DELETE, .url = "http://test_bucket.example.com/test_key", .expect = &.{ extra, signed } }} };
    const s3 = mock.s3("http://example.com");
    var call: S3.Call = .{ .arena = arena.allocator(), .headers = &.{extra} };
    try s3.deleteObject(&call, "test_key");
    try mock.expectNoRemaining();
}

test "S3CopyObject" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{
        .method = .PUT,
        .url = "http://test_bucket.example.com/%40dst_test",
        .expect = &.{ extra, .{ .name = "x-amz-copy-source", .value = "test_bucket%2F@src_test" }, signed },
        .answer =
        \\<CopyObjectResult>
        \\  <LastModified>2025-01-01T01:02:03.456Z</LastModified>
        \\  <ETag>test_etag</ETag>
        \\</CopyObjectResult>
        ,
    }} };
    const s3 = mock.s3("http://example.com");
    var call: S3.Call = .{ .arena = arena.allocator(), .headers = &.{extra} };
    const copied = try s3.copyObject(&call, "@src_test", "@dst_test");
    try expectString("test_etag", copied.etag);
    try expectDate("2025-01-01 01:02:03.456Z", copied.last_modified);
    try mock.expectNoRemaining();
}

test "S3ListParams encode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const blank: S3.ListParams = .{};
    try expectString("list-type=2", try blank.encode(arena.allocator()));
    const filled: S3.ListParams = .{
        .continuation_token = "test_ct",
        .delimiter = "test_delimiter",
        .prefix = "test_prefix",
        .encoding_type = "test_et",
        .start_after = "test_sa",
        .max_keys = 1,
        .fetch_owner = true,
    };
    try expectString("continuation-token=test_ct&delimiter=test_delimiter&encoding-type=test_et&fetch-owner=true&list-type=2&max-keys=1&prefix=test_prefix&start-after=test_sa", try filled.encode(arena.allocator()));
}

const list_answer =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
    \\  <Name>example</Name>
    \\  <EncodingType>test_encoding</EncodingType>
    \\  <Prefix>a/</Prefix>
    \\  <Delimiter>/</Delimiter>
    \\  <ContinuationToken>ct</ContinuationToken>
    \\  <NextContinuationToken>nct</NextContinuationToken>
    \\  <StartAfter>example0.txt</StartAfter>
    \\  <KeyCount>1</KeyCount>
    \\  <MaxKeys>3</MaxKeys>
    \\  <IsTruncated>true</IsTruncated>
    \\  <Contents>
    \\    <Key>example1.txt</Key>
    \\    <LastModified>2025-01-01T01:02:03.123Z</LastModified>
    \\    <ChecksumAlgorithm>test_ca</ChecksumAlgorithm>
    \\    <ETag>test_etag1</ETag>
    \\    <Size>123</Size>
    \\    <StorageClass>STANDARD</StorageClass>
    \\    <Owner>
    \\      <DisplayName>owner_dn</DisplayName>
    \\      <ID>owner_id</ID>
    \\    </Owner>
    \\    <RestoreStatus>
    \\      <RestoreExpiryDate>2025-01-02T01:02:03.123Z</RestoreExpiryDate>
    \\      <IsRestoreInProgress>true</IsRestoreInProgress>
    \\    </RestoreStatus>
    \\  </Contents>
    \\  <Contents>
    \\    <Key>example2.txt</Key>
    \\    <LastModified>2025-01-02T01:02:03.123Z</LastModified>
    \\    <ETag>test_etag2</ETag>
    \\    <Size>456</Size>
    \\    <StorageClass>STANDARD</StorageClass>
    \\  </Contents>
    \\  <CommonPrefixes>
    \\    <Prefix>a/b/</Prefix>
    \\  </CommonPrefixes>
    \\  <CommonPrefixes>
    \\    <Prefix>a/c/</Prefix>
    \\  </CommonPrefixes>
    \\</ListBucketResult>
;

fn list(allocator: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const params: S3.ListParams = .{
        .continuation_token = "test_ct",
        .delimiter = "test_delimiter",
        .prefix = "test_prefix",
        .encoding_type = "test_et",
        .start_after = "test_sa",
        .max_keys = 10,
        .fetch_owner = true,
    };
    const address = "http://test_bucket.example.com/?continuation-token=test_ct&delimiter=test_delimiter&encoding-type=test_et&fetch-owner=true&list-type=2&max-keys=10&prefix=test_prefix&start-after=test_sa";
    var mock: Mock = .{ .stubs = &.{.{ .method = .GET, .url = address, .expect = &.{ extra, signed }, .answer = list_answer }} };
    const s3 = mock.s3("http://example.com");
    var call: S3.Call = .{ .arena = arena.allocator(), .headers = &.{extra} };
    const result = try s3.listObjects(&call, params);
    try mock.expectNoRemaining();

    try expectString("test_encoding", result.encoding_type);
    try expectString("example", result.name);
    try expectString("a/", result.prefix);
    try expectString("/", result.delimiter);
    try expectString("ct", result.continuation_token);
    try expectString("nct", result.next_continuation_token);
    try expectString("example0.txt", result.start_after);
    try expectEqual(2, result.common_prefixes.len);
    try expectString("a/b/", result.common_prefixes[0]);
    try expectString("a/c/", result.common_prefixes[1]);
    try expectEqual(2, result.contents.len);
    const first = result.contents[0];
    try expectString("owner_dn", first.owner.display_name);
    try expectString("owner_id", first.owner.id);
    try expectString("test_ca", first.checksum_algorithm);
    try expectString("test_etag1", first.etag);
    try expectString("example1.txt", first.key);
    try expectString("STANDARD", first.storage_class);
    try expectDate("2025-01-01 01:02:03.123Z", first.last_modified);
    try expectDate("2025-01-02 01:02:03.123Z", first.restore_status.restore_expiry_date);
    try expectEqual(true, first.restore_status.is_restore_in_progress);
    try expectEqual(123, first.size);
    const second = result.contents[1];
    try expectString("", second.owner.display_name);
    try expectString("", second.owner.id);
    try expectString("", second.checksum_algorithm);
    try expectString("test_etag2", second.etag);
    try expectString("example2.txt", second.key);
    try expectString("STANDARD", second.storage_class);
    try expectDate("2025-01-02 01:02:03.123Z", second.last_modified);
    try expectEqual(true, second.restore_status.restore_expiry_date.isZero());
    try expectEqual(false, second.restore_status.is_restore_in_progress);
    try expectEqual(456, second.size);
    try expectEqual(1, result.key_count);
    try expectEqual(3, result.max_keys);
    try expectEqual(true, result.is_truncated);
}

test "S3ListObjects" {
    try list(testing.allocator);
}

test "S3ListObjects without memory" {
    try testing.checkAllAllocationFailures(testing.allocator, list, .{});
}
