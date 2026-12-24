// Partial port of: core/event_request.go (missing: RequestEvent, its RealIP and the reading of an HTTP request;
// they go with the router)
//! What rules can read about a request. It borrows what the server already has: nothing is copied or converted
//! until a rule asks for it.
const std = @import("std");
const json = @import("../tools/json.zig");
const inflector = @import("../tools/inflector.zig");
const Record = @import("Record.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const RequestInfo = @This();

pub const context_default = "default";
pub const context_expand = "expand";
pub const context_realtime = "realtime";
pub const context_protected_file = "protectedFile";
pub const context_batch = "batch";
pub const context_oauth2 = "oauth2";
pub const context_otp = "otp";
pub const context_password_auth = "password";

pub const collection_superusers = "_superusers";

/// One query parameter or header. The first one of a name counts.
pub const Pair = struct { name: Bytes, value: Bytes };

context: Bytes = context_default,
method: Bytes = "",
/// Decoded, in the order of the URL.
query: []const Pair = &.{},
/// The names as received; rules see them in snake case ("X-Token" is "x_token").
headers: []const Pair = &.{},
body: json.Object = .empty,
/// The members of `body` whose string is JSON text (Go's types.JSONRaw).
raw_body: []const Bytes = &.{},
auth: ?*Record = null,

pub fn hasSuperuserAuth(info: *const RequestInfo) bool {
    const auth = info.auth orelse return false;
    return std.mem.eql(u8, auth.collection.name, collection_superusers);
}

pub fn queryValue(info: *const RequestInfo, name: Bytes) ?Bytes {
    for (info.query) |pair| if (std.mem.eql(u8, pair.name, name)) return pair.value;
    return null;
}

/// The header whose name in snake case is `name`.
pub fn header(info: *const RequestInfo, arena: Allocator, name: Bytes) Allocator.Error!?Bytes {
    for (info.headers) |pair| {
        if (std.mem.eql(u8, try inflector.snakecase(arena, pair.name), name)) return pair.value;
    }
    return null;
}

pub fn isRawBody(info: *const RequestInfo, name: Bytes) bool {
    for (info.raw_body) |raw| if (std.mem.eql(u8, raw, name)) return true;
    return false;
}

test "headers in snake case, first value of a name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const info: RequestInfo = .{
        .headers = &.{.{ .name = "X-Token", .value = "1" }},
        .query = &.{ .{ .name = "a", .value = "1" }, .{ .name = "a", .value = "2" } },
    };
    try std.testing.expectEqualStrings("1", (try info.header(arena.allocator(), "x_token")).?);
    try std.testing.expectEqual(null, try info.header(arena.allocator(), "X-Token"));
    try std.testing.expectEqualStrings("1", info.queryValue("a").?);
    try std.testing.expect(!info.hasSuperuserAuth());
}
