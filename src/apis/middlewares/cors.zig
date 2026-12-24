// Ported from: apis/middlewares_cors.go
// PocketBase derives this middleware from labstack/echo middleware/cors.go.
const std = @import("std");
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
const S = []const u8;
const m = std.mem;
pub const middleware: Router.Middleware = .{ .id = "pbCors", .priority = -1041, .call = defaults };
pub const Options = struct {
    origins: []const S = &.{"*"},
    methods: S = "GET,HEAD,PUT,PATCH,POST,DELETE",
    headers: S = "",
    expose: S = "",
    credentials: bool = false,
    unsafe_reflect: bool = false,
    max_age: i32 = 0,
    allow: ?*const fn (S) Event.Error!bool = null,
};
fn defaults(e: *Event) Event.Error!void {
    try apply(e, .{});
}
fn eq(a: S, b: S) bool {
    return m.eql(u8, a, b);
}
fn exactWildcardMatch(origin: S, pattern: S) bool {
    const i = m.find(u8, origin, "://") orelse return false;
    if (origin.len - i - 3 > 253 or !m.startsWith(u8, pattern, origin[0 .. i + 3])) return false;
    var domains = m.splitScalar(u8, origin[i + 3 ..], '.');
    var patterns = m.splitScalar(u8, pattern[i + 3 ..], '.');
    while (domains.next()) |part| {
        const p = patterns.next() orelse return false;
        if (!eq(p, "*") and !eq(p, part)) return false;
    }
    return patterns.next() == null;
}
fn runeLength(text: S) usize {
    const n = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    return if (n <= text.len and std.unicode.utf8ValidateSlice(text[0..n])) n else 1;
}
fn wildcard(origin: S, pattern: S) bool {
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var start: usize = 0;
    while (i < origin.len) {
        if (j < pattern.len and pattern[j] == '*') {
            j += 1;
            star = j;
            start = i;
        } else if (j < pattern.len and (pattern[j] == '?' or pattern[j] == origin[i])) {
            // "?" is one character, as "." of Go's regexp.
            i += if (pattern[j] == '?') runeLength(origin[i..]) else 1;
            j += 1;
        } else {
            j = star orelse return false;
            start += 1;
            i = start;
        }
    }
    return m.trim(u8, pattern[j..], "*").len == 0;
}
fn allowed(o: Options, origin: S) Event.Error!S {
    if (origin.len == 0) return "";
    if (o.allow) |check| return if (try check(origin)) origin else "";
    const patterns: []const S = if (o.origins.len == 0) &.{"*"} else o.origins;
    for (patterns) |p| {
        if (eq(p, "*")) return if (o.credentials and o.unsafe_reflect) origin else "*";
        if (eq(origin, p) or exactWildcardMatch(origin, p)) return origin;
    }
    if (origin.len <= 261 and m.find(u8, origin, "://") != null) {
        for (patterns) |p| if (wildcard(origin, p)) return origin;
    }
    return "";
}
pub fn apply(e: *Event, o: Options) Event.Error!void {
    try e.addHeader("Vary", "Origin");
    const preflight = eq(e.method, "OPTIONS");
    const origin = try allowed(o, e.requestHeader("Origin"));
    if (origin.len == 0) return if (preflight) e.noContent(204) else e.next();
    try e.header("Access-Control-Allow-Origin", origin);
    if (o.credentials) try e.header("Access-Control-Allow-Credentials", "true");
    if (!preflight) {
        if (o.expose.len != 0) try e.header("Access-Control-Expose-Headers", o.expose);
        return e.next();
    }
    try e.addHeader("Vary", "Access-Control-Request-Method");
    try e.addHeader("Vary", "Access-Control-Request-Headers");
    try e.header("Access-Control-Allow-Methods", if (o.methods.len == 0) "GET,HEAD,PUT,PATCH,POST,DELETE" else o.methods);
    const headers = if (o.headers.len == 0) e.requestHeader("Access-Control-Request-Headers") else o.headers;
    if (headers.len != 0) try e.header("Access-Control-Allow-Headers", headers);
    if (o.max_age != 0) try e.header("Access-Control-Max-Age", try e.arena.print("{d}", .{@max(o.max_age, 0)}));
    e.noContent(204);
}

test "CorsExactWildcardMatch" {
    for ([_]struct { S, S, bool }{
        .{ "", "", false },
        .{ "http://example.com", "", false },
        .{ "", "http://example.com", false },
        .{ "http://example.com", "https://example.com", false },
        .{ "abc://example.com", "abc://example.com", true },
        .{ "https://example.com", "https://example.com", true },
        .{ "https://a.example.com", "https://example.com", false },
        .{ "https://example.com", "https://a.example.com", false },
        .{ "https://example.com", "https://*.example.com", false },
        .{ "https://a.example.com", "https://*.example.com", true },
        .{ "https://a.example.com", "https://a.*.example.com", false },
        .{ "https://a.b.example.com", "https://a.*.example.com", true },
        .{ "https://a.b.example.com", "https://a2.*.example.com", false },
        .{ "https://a.b.example.com", "https://a.*", false },
        .{ "https://a.b.example", "https://a.*", false },
        .{ "https://a.b", "https://a.*", true },
    }) |tc| try std.testing.expect(exactWildcardMatch(tc[0], tc[1]) == tc[2]);
}

test "CorsWildcard question mark is one character" {
    try std.testing.expect(wildcard("https://\u{e9}.com", "https://?.com"));
    try std.testing.expect(!wildcard("https://ab.com", "https://?.com"));
}
