// Partial port of: tools/auth/auth.go, golang.org/x/oauth2 (missing: registering providers at run time, refreshing a token that expired before it was used)
//! What the providers share: the HTTP they need, the token and the user.
const std = @import("std");
const json = @import("../json.zig");
const http = @import("../net/client.zig");
const DateTime = @import("../types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Provider = @import("Provider.zig");
pub const providers = @import("providers.zig").all;

/// No response of a provider is read further than this.
pub const max_response = 1 << 20;

pub const Method = enum { GET, POST };
pub const Header = http.Header;

pub const Request = struct {
    method: Method = .GET,
    url: Bytes,
    headers: []const Header = &.{},
    body: Bytes = "",
    max_body: usize = max_response,
};

pub const Response = struct {
    status: u16,
    content_type: Bytes = "",
    body: Bytes = "",
};

/// One request to a provider and what it needs. `arena` owns all results.
pub const Call = struct {
    arena: Allocator,
    /// The HTTP client of the program. It must send a User-Agent (GitHub refuses requests
    /// without one) and verify TLS.
    client: http.Client,
    now: DateTime,
    /// Says why `error.OAuth2` was returned.
    message: Bytes = "",

    pub fn fail(call: *Call, comptime format: []const u8, args: anytype) error{ OAuth2, OutOfMemory } {
        call.message = std.fmt.allocPrint(call.arena, format, args) catch return error.OutOfMemory;
        return error.OAuth2;
    }

    pub fn send(call: *Call, request: Request) !Response {
        return call.exchange(request) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => call.fail("{s} {s}: {s}", .{ @tagName(request.method), request.url, @errorName(err) }),
        };
    }

    /// The response lives in `arena`; a body longer than `max_body` is cut there.
    fn exchange(call: *Call, request: Request) !Response {
        var body: std.Io.Reader = .fixed(request.body);
        const response = try call.client.send(call.client.ctx, call.arena, .{
            .method = switch (request.method) {
                .GET => .GET,
                .POST => .POST,
            },
            .url = request.url,
            .headers = request.headers,
            .body = if (request.body.len > 0 or request.method == .POST) &body else null,
            .content_length = request.body.len,
            .timeout = .fromSeconds(30),
        });
        defer response.close();
        return .{
            .status = response.status,
            .content_type = response.header("content-type") orelse "",
            .body = try response.readHead(call.arena, request.max_body),
        };
    }
};

pub const Token = struct {
    access_token: Bytes,
    token_type: Bytes = "",
    refresh_token: Bytes = "",
    /// Zero when the provider did not say.
    expiry: DateTime = .{},
    /// Every field of the response.
    raw: json.Object = .empty,

    /// The scheme of the Authorization header.
    pub fn scheme(token: Token) Bytes {
        for ([_]Bytes{ "Bearer", "MAC", "Basic" }) |known| {
            if (std.ascii.eqlIgnoreCase(token.token_type, known)) return known;
        }
        return if (token.token_type.len > 0) token.token_type else "Bearer";
    }

    /// The string `name` of the response, or "".
    pub fn extra(token: Token, name: Bytes) Bytes {
        const found = token.raw.get(name) orelse return "";
        return if (found == .string) found.string else "";
    }
};

pub const User = struct {
    expiry: DateTime = .{},
    raw_user: json.Object = .empty,
    id: Bytes = "",
    name: Bytes = "",
    username: Bytes = "",
    avatar_url: Bytes = "",
    access_token: Bytes = "",
    refresh_token: Bytes = "",
    /// Empty unless the provider verified that the address is the user's.
    email: Bytes = "",

    pub fn writeJson(user: User, scratch: Allocator, w: *Writer) !void {
        try w.writeAll("{\"expiry\":");
        try user.expiry.write(w);
        try w.writeAll(",\"rawUser\":");
        try (json.Value{ .object = user.raw_user }).writeOrdered(scratch, w, true);
        inline for (.{
            .{ "id", "id" },                       .{ "name", "name" },                  .{ "username", "username" },
            .{ "avatarURL", "avatar_url" },        .{ "accessToken", "access_token" },   .{ "refreshToken", "refresh_token" },
            .{ "email", "email" },                 .{ "avatarUrl", "avatar_url" },
        }) |item| {
            try w.writeAll(",\"" ++ item[0] ++ "\":");
            try json.writeString(w, @field(user, item[1]));
        }
        try w.writeByte('}');
    }
};

/// Tests only: Go's tests register a mock provider at run time.
pub const mock = if (@import("builtin").is_test) struct {
    pub var provider: ?Provider = null;
} else struct {};

/// The entry of the table with this name, to be filled with the settings of a collection.
pub fn providerByName(name: Bytes) ?Provider {
    if (@import("builtin").is_test) {
        if (mock.provider) |provider| {
            if (std.mem.eql(u8, provider.name, name)) return provider;
        }
    }
    for (providers) |provider| {
        if (std.mem.eql(u8, provider.name, name)) return provider;
    }
    return null;
}
