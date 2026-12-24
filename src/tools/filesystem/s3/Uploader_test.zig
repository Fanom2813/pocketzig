// Ported from: tools/filesystem/internal/s3blob/s3/uploader_test.go
const std = @import("std");
const testing = std.testing;
const S3 = @import("S3.zig");
const Uploader = @import("Uploader.zig");
const mock_client = @import("mock.zig");
const Mock = mock_client.Mock;
const Stub = mock_client.Stub;
const Header = S3.http.Header;

const signed: Header = .{ .name = "Authorization", .value = "~Credential=123/" };
const extra: Header = .{ .name = "test_header", .value = "test" };
const meta = [_]Header{ .{ .name = "a", .value = "123" }, .{ .name = "b", .value = "456" } };
const meta_headers = [_]Header{ .{ .name = "x-amz-meta-a", .value = "123" }, .{ .name = "x-amz-meta-b", .value = "456" }, extra, signed };
const plain = [_]Header{ extra, signed };
const base = "http://test_bucket.example.com/test_key";

const initiate: Stub = .{ .method = .POST, .url = base ++ "?uploads", .expect = &meta_headers, .answer =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<InitiateMultipartUploadResult>
    \\   <Bucket>test_bucket</Bucket>
    \\   <Key>test_key</Key>
    \\   <UploadId>test_id</UploadId>
    \\</InitiateMultipartUploadResult>
};

fn part(comptime number: []const u8, comptime content: []const u8, comptime length: []const u8, comptime etag: []const u8) Stub {
    return .{
        .method = .PUT,
        .url = base ++ "?partNumber=" ++ number ++ "&uploadId=test_id",
        .body = content,
        .expect = &.{ .{ .name = "Content-Length", .value = length }, extra, signed },
        .headers = &.{.{ .name = "Etag", .value = etag }},
    };
}

const completion = base ++ "?uploadId=test_id";
const abort_stub: Stub = .{ .method = .DELETE, .url = completion, .expect = &plain };

/// Runs one upload of `content` with parts of `size` bytes against the stubs.
fn run(allocator: std.mem.Allocator, stubs: []const Stub, content: []const u8, size: usize, concurrency: i32) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = stubs, .quiet = true };
    const s3 = mock.s3("http://example.com");
    var payload: std.Io.Reader = .fixed(content);
    var uploader: Uploader = .{
        .s3 = &s3,
        .gpa = allocator,
        .key = "test_key",
        .payload = &payload,
        .metadata = &meta,
        .min_part_size = size,
        .max_concurrency = concurrency,
    };
    var call: S3.Call = .{ .arena = arena.allocator(), .headers = &.{extra} };
    uploader.upload(&call) catch |err| {
        if (err == error.OutOfMemory) return err;
        const message = try call.message(err);
        try mock.expectNoRemaining();
        return try testing.allocator.dupe(u8, message);
    };
    try mock.expectNoRemaining();
    return null;
}

fn expectFailure(expected: []const u8, message: ?[]const u8) !void {
    const text = message orelse return error.TestExpectedError;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "UploaderRequiredFields" {
    // The S3 client and the payload can not be left out here.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var mock: Mock = .{ .stubs = &.{.{ .method = .PUT, .url = "*" }} };
    const s3 = mock.s3("http://example.com");
    var payload: std.Io.Reader = .fixed("test");
    var call: S3.Call = .{ .arena = arena.allocator() };
    var uploader: Uploader = .{ .s3 = &s3, .gpa = testing.allocator, .key = "", .payload = &payload };
    try testing.expectError(error.MissingKey, uploader.upload(&call));
    uploader.key = "abc";
    try uploader.upload(&call);
    try mock.expectNoRemaining();
}

const single = [_]Stub{.{
    .method = .PUT,
    .url = base,
    .body = "abcdefg",
    .expect = &([_]Header{.{ .name = "Content-Length", .value = "7" }} ++ meta_headers),
}};

test "UploaderSingleUpload" {
    try testing.expectEqual(null, try run(testing.allocator, &single, "abcdefg", 8, 0));
}

const multipart = [_]Stub{
    initiate,
    part("1", "abc", "3", "etag1"),
    part("2", "def", "3", "etag2"),
    part("3", "g", "1", "etag3"),
    .{
        .method = .POST,
        .url = completion,
        .expect = &plain,
        .body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload><Part><ETag>etag1</ETag><PartNumber>1</PartNumber></Part><Part><ETag>etag2</ETag><PartNumber>2</PartNumber></Part><Part><ETag>etag3</ETag><PartNumber>3</PartNumber></Part></CompleteMultipartUpload>",
    },
};

test "UploaderMultipartUploadSuccess" {
    for ([_]i32{ -1, 0, 1, 10 }) |concurrency| {
        try testing.expectEqual(null, try run(testing.allocator, &multipart, "abcdefg", 3, concurrency));
    }
}

fn withoutMemory(allocator: std.mem.Allocator, stubs: []const Stub, size: usize) !void {
    // One worker: the allocations come in the same order every time.
    if (try run(allocator, stubs, "abcdefg", size, 1)) |message| {
        testing.allocator.free(message);
        return error.TestUnexpectedResult;
    }
}

test "uploads without memory" {
    try testing.checkAllAllocationFailures(testing.allocator, withoutMemory, .{ &single, @as(usize, 8) });
    try testing.checkAllAllocationFailures(testing.allocator, withoutMemory, .{ &multipart, @as(usize, 3) });
}

test "UploaderMultipartUploadPartFailure" {
    const stubs = [_]Stub{
        initiate,
        part("1", "abc", "3", "etag1"),
        .{ .method = .PUT, .url = base ++ "?partNumber=2&uploadId=test_id", .expect = &plain, .status = 400 },
        abort_stub,
    };
    // One worker, so that part 3 is never tried and the reported error is that of part 2.
    try expectFailure("multipart upload error: 400 S3ResponseError", try run(testing.allocator, &stubs, "abcdefg", 3, 1));
    const failed = try run(testing.allocator, &stubs, "abcdefg", 3, 0);
    try testing.expect(failed != null);
    testing.allocator.free(failed.?);
}

test "UploaderMultipartUploadCompleteFailure" {
    const stubs = [_]Stub{
        initiate,
        part("1", "abc", "3", "etag1"),
        part("2", "def", "3", "etag2"),
        .{ .method = .POST, .url = completion, .expect = &plain, .status = 400 },
        abort_stub,
    };
    try expectFailure("multipart complete error: 400 S3ResponseError", try run(testing.allocator, &stubs, "abcdef", 3, 0));
}

test "UploaderMultipartUploadCompleteFailureWith200" {
    const answer = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>test_code</Code><Message>test_message</Message><RequestId>test_request_id</RequestId><Resource>test_resource</Resource></Error>";
    const stubs = [_]Stub{
        initiate,
        part("1", "abc", "3", "etag1"),
        part("2", "def", "3", "etag2"),
        .{ .method = .POST, .url = completion, .expect = &plain, .answer = answer },
        abort_stub,
    };
    try expectFailure("multipart complete error: 200 test_code: test_message\n(RAW: " ++ answer ++ ")", try run(testing.allocator, &stubs, "abcdef", 3, 0));
}

test "a failed abort and a failed init" {
    const failed_abort = [_]Stub{
        initiate,
        part("1", "abc", "3", "etag1"),
        part("2", "def", "3", "etag2"),
        .{ .method = .POST, .url = completion, .status = 400 },
        .{ .method = .DELETE, .url = completion, .status = 500 },
    };
    try expectFailure("500 S3ResponseError\nmultipart complete error: 400 S3ResponseError", try run(testing.allocator, &failed_abort, "abcdef", 3, 0));
    const failed_init = [_]Stub{.{ .method = .POST, .url = base ++ "?uploads", .status = 403 }};
    try expectFailure("multipart init error: 403 S3ResponseError", try run(testing.allocator, &failed_init, "abcdef", 3, 0));
}

test "parts larger than the first buffer" {
    var content: [200_000]u8 = undefined;
    for (&content, 0..) |*c, i| c.* = @truncate(i / 1000);
    const stubs = [_]Stub{.{ .method = .PUT, .url = base, .body = &content }};
    try testing.expectEqual(null, try run(testing.allocator, &stubs, &content, 1 << 20, 0));
}

/// An S3 whose parts wait until the upload is canceled.
const Stuck = struct {
    mock: Mock,
    /// Parts that wait are counted here.
    waiting: std.atomic.Value(u32) = .init(0),
    ready: std.Io.Event = .unset,
    never: std.Io.Event = .unset,
    /// The parts whose url has this wait, and so many are expected.
    from: []const u8,
    expected: u32,
    /// The part fails for another reason and leaves the cancellation for the next call that can be canceled.
    keep_canceled: bool,

    fn send(ctx: *anyopaque, arena: std.mem.Allocator, request: S3.http.Request) anyerror!S3.http.Response {
        const stuck: *Stuck = @ptrCast(@alignCast(ctx));
        const io = testing.io;
        if (std.mem.find(u8, request.url, stuck.from) != null) {
            if (stuck.waiting.fetchAdd(1, .monotonic) + 1 == stuck.expected) stuck.ready.set(io);
            stuck.never.wait(io) catch |err| {
                if (!stuck.keep_canceled) return err;
                io.recancel();
                return error.ConnectionLost;
            };
        }
        // A real client can be canceled while it sends: the abort must be protected from that.
        try io.checkCancel();
        const client = stuck.mock.client();
        return client.send(client.ctx, arena, request);
    }
};

fn canceled(concurrency: i32, from: []const u8, expected: u32, keep_canceled: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stubs = [_]Stub{
        .{ .method = .POST, .url = base ++ "?uploads", .answer = initiate.answer },
        .{ .method = .DELETE, .url = completion },
    };
    var stuck: Stuck = .{ .mock = .{ .stubs = &stubs }, .from = from, .expected = expected, .keep_canceled = keep_canceled };
    var s3 = stuck.mock.s3("http://example.com");
    s3.client = .{ .ctx = &stuck, .send = Stuck.send };
    var payload: std.Io.Reader = .fixed("abcdefghi");
    var uploader: Uploader = .{ .s3 = &s3, .gpa = testing.allocator, .key = "test_key", .payload = &payload, .min_part_size = 3, .max_concurrency = concurrency };
    var call: S3.Call = .{ .arena = arena.allocator() };

    var task = try testing.io.concurrent(Uploader.upload, .{ &uploader, &call });
    try stuck.ready.wait(testing.io);
    try testing.expectError(if (keep_canceled) error.ConnectionLost else error.Canceled, task.cancel(testing.io));
    // The abort went through: it is the last stub, and it did not fail.
    try testing.expectEqualStrings("", call.abort_error);
    try stuck.mock.expectNoRemaining();
}

test "a canceled upload is aborted" {
    // While the only worker sends the first part.
    try canceled(1, "partNumber=1", 1, false);
    // With the cancellation still on the way when the abort is sent.
    try canceled(1, "partNumber=1", 1, true);
    // While three workers send their parts.
    try canceled(3, "partNumber=", 3, false);
}
