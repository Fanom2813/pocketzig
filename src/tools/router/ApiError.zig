// Ported from: tools/router/error.go, apis/record_helpers.go (firstApiError)
const std = @import("std");
const validation = @import("../validation/validation.zig");
const json = @import("../json.zig");
const A = std.mem.Allocator;
const S = []const u8;
const Self = @This();

status: u10,
message: S,
data: json.Object = .empty,
raw: Raw = .none,

pub const Raw = union(enum) {
    none,
    text: S,
    cause: anyerror,
    joined: []const Raw,
    fields: validation.Errors,
    // Already resolved by the safe error resolver.
    safe: json.Object,
    wrapped: *const Self,
};
pub const invalid: validation.Error = .{ .code = "validation_invalid_value", .message = "Invalid value." };

/// Raw storage is borrowed. Normalized fields live in the request arena.
pub fn init(a: A, status: u10, message: S, raw: Raw) A.Error!Self {
    const fallback = @as(std.http.Status, @fromBackingInt(@intCast(status))).phrase() orelse "";
    const sentence = try @import("../inflector.zig").sentenize(a, if (message.len == 0) fallback else message);
    return .{
        .status = status,
        .message = std.mem.trim(u8, sentence, " \t\r\n"),
        .raw = raw,
        .data = switch (raw) {
            .safe => |obj| obj,
            .fields => |fields| switch (json.parse(a, try fields.json(a, .pocketbase), .strict) catch return error.OutOfMemory) {
                .object => |obj| obj,
                else => return error.OutOfMemory,
            },
            else => .empty,
        },
    };
}
pub fn standard(a: A, status: u10, message: S, raw: Raw) A.Error!Self {
    return init(a, status, if (message.len != 0) message else switch (status) {
        400, 500 => "Something went wrong while processing your request.",
        401 => "Missing or invalid authentication.",
        403 => "You are not allowed to perform this request.",
        404 => "The requested resource wasn't found.",
        429 => "Too Many Requests.",
        else => "",
    }, raw);
}
fn find(chain: []const Raw) ?*const Self {
    for (chain) |item| switch (item) {
        .wrapped => |api| return api,
        .joined => |more| if (find(more)) |api| return api,
        else => {},
    };
    return null;
}
pub fn firstApiError(a: A, chain: []const Raw) A.Error!*const Self {
    if (find(chain)) |api| return api;
    const fallback = try a.create(Self);
    fallback.* = try standard(a, 500, "", .{ .joined = try a.dupe(Raw, chain) });
    return fallback;
}
pub fn is(self: *const Self, target: ?*const Self) bool {
    return self == target or (self.raw == .wrapped and self.raw.wrapped.is(target));
}
pub fn from(a: A, raw: Raw) A.Error!Self {
    if (find(&.{raw})) |api| return api.*;
    return standard(a, if (raw == .cause and (raw.cause == error.NoRows or raw.cause == error.FileNotFound)) 404 else 400, "", raw);
}
pub fn write(self: Self, a: A, w: *std.Io.Writer) !void {
    try w.writeAll("{\"data\":");
    try (json.Value{ .object = self.data }).writeOrdered(a, w, true);
    try w.writeAll(",\"message\":");
    try json.writeString(w, self.message);
    try w.print(",\"status\":{d}}}", .{self.status});
}
fn check(a: A, e: Self, expected: S) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    try e.write(a, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "NewApiError raw, validation and status helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw: Raw = .{ .text = "rawData_test" };
    const e = try init(a, 300, "message_test", raw);
    try std.testing.expectEqualStrings("rawData_test", e.raw.text);
    var fields: validation.Errors = .{};
    try fields.field(a, "err1", .{ .code = "test_code", .message = "test_message" });
    try check(a, e, "{\"data\":{},\"message\":\"Message_test.\",\"status\":300}");
    try check(a, try standard(a, 404, "", .none), "{\"data\":{},\"message\":\"The requested resource wasn't found.\",\"status\":404}");
    try check(a, try standard(a, 404, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":404}");
    try check(a, try standard(a, 404, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}},\"message\":\"Demo.\",\"status\":404}");
    try check(a, try standard(a, 400, "", .none), "{\"data\":{},\"message\":\"Something went wrong while processing your request.\",\"status\":400}");
    try check(a, try standard(a, 400, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":400}");
    try check(a, try standard(a, 400, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}},\"message\":\"Demo.\",\"status\":400}");
    try check(a, try standard(a, 403, "", .none), "{\"data\":{},\"message\":\"You are not allowed to perform this request.\",\"status\":403}");
    try check(a, try standard(a, 403, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":403}");
    try check(a, try standard(a, 403, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}},\"message\":\"Demo.\",\"status\":403}");
    try check(a, try standard(a, 401, "", .none), "{\"data\":{},\"message\":\"Missing or invalid authentication.\",\"status\":401}");
    try check(a, try standard(a, 401, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":401}");
    try check(a, try standard(a, 401, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}},\"message\":\"Demo.\",\"status\":401}");
    try check(a, try standard(a, 500, "", .none), "{\"data\":{},\"message\":\"Something went wrong while processing your request.\",\"status\":500}");
    try check(a, try standard(a, 500, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":500}");
    try check(a, try standard(a, 500, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}},\"message\":\"Demo.\",\"status\":500}");
    try check(a, try standard(a, 429, "", .none), "{\"data\":{},\"message\":\"Too Many Requests.\",\"status\":429}");
    try check(a, try standard(a, 429, "demo", raw), "{\"data\":{},\"message\":\"Demo.\",\"status\":429}");
    fields.entries.items[0].failure.leaf.params = &.{.{ .name = "test", .value = .{ .integer = 123 } }};
    try check(a, try standard(a, 429, "demo", .{ .fields = fields }), "{\"data\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\",\"params\":{\"test\":123}}},\"message\":\"Demo.\",\"status\":429}");
    const denied = try standard(a, 403, "test", .none);
    try std.testing.expect(!e.is(null) and !e.is(&denied) and e.is(&e));
    try check(a, try from(a, .{ .cause = error.Test }), "{\"data\":{},\"message\":\"Something went wrong while processing your request.\",\"status\":400}");
    try check(a, try from(a, .{ .cause = error.FileNotFound }), "{\"data\":{},\"message\":\"The requested resource wasn't found.\",\"status\":404}");
    try check(a, try from(a, .{ .cause = error.NoRows }), "{\"data\":{},\"message\":\"The requested resource wasn't found.\",\"status\":404}");
    try check(a, denied, "{\"data\":{},\"message\":\"Test.\",\"status\":403}");
    try check(a, try from(a, .{ .wrapped = &denied }), "{\"data\":{},\"message\":\"Test.\",\"status\":403}");
}

test "NewApiErrorWithValidationData" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const required: validation.Error = .{ .code = "validation_required", .message = "cannot be blank" };
    var inner: validation.Errors = .{};
    try inner.field(a, "err3.3.1", required);
    var child: validation.Errors = .{};
    try child.field(a, "err3.1", invalid);
    try child.field(a, "err3.2", required);
    try child.put(a, "err3.3", .{ .nested = inner });
    var fifth: validation.Errors = .{};
    try fifth.field(a, "err5.1", required);
    var fields: validation.Errors = .{};
    try fields.field(a, "err1", invalid);
    try fields.field(a, "err2", required);
    try fields.put(a, "err3", .{ .nested = child });
    try fields.field(a, "err4", .{ .code = "mock_code", .message = "mock_error" });
    try fields.put(a, "err5", .{ .nested = fifth });
    const e = try init(a, 300, "message_test", .{ .fields = fields });
    const item = e.data.getPtr("err4") orelse return error.Missing;
    try item.object.put(a, "mock_resolve", .{ .integer = 123 });
    try check(a, e, "{\"data\":{\"err1\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"err2\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"},\"err3\":{\"err3.1\":{\"code\":\"validation_invalid_value\",\"message\":\"Invalid value.\"},\"err3.2\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"},\"err3.3\":{\"err3.3.1\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"}}},\"err4\":{\"code\":\"mock_code\",\"message\":\"Mock_error.\",\"mock_resolve\":123},\"err5\":{\"err5.1\":{\"code\":\"validation_required\",\"message\":\"Cannot be blank.\"}}},\"message\":\"Message_test.\",\"status\":300}");
}

test "ApiErrorIs and firstApiError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try standard(a, 500, "", .none);
    const two = try standard(a, 500, "", .none);
    const wrapped = try standard(a, 400, "", .{ .wrapped = &one });
    try std.testing.expect(one.is(&one) and !one.is(&two) and wrapped.is(&one) and !one.is(null));
    const chain = [_]Raw{ .none, .{ .cause = error.Test }, .{ .wrapped = &one }, .{ .wrapped = &two } };
    try std.testing.expect(try firstApiError(a, &chain) == &one);
    try std.testing.expect((try firstApiError(a, chain[0..2])).status == 500);
}
