// Ported from: net/http/pattern.go (file locations in conflict messages are not kept)
// Copyright 2023 The Go Authors. All rights reserved. See GO-LICENSE.
const std = @import("std");
const m = std.mem;
const S = []const u8;
const A = m.Allocator;
const Self = @This();

/// `end` is "{$}" (its text is "/", as in Go), `rest` is "{name...}" or a trailing slash (then the text is empty).
pub const Segment = struct { kind: enum { literal, one, rest, end }, text: S };

method: S,
host: S = "",
parts: []const Segment,
/// "METHOD host/path", as Go's Request.Pattern.
str: S = "",

pub const Error = error{ InvalidPattern, OutOfMemory };

fn eq(x: S, y: S) bool {
    return m.eql(u8, x, y);
}

/// One byte of an escaped string. A "%" that starts no escape stays.
fn byte(input: *S) u8 {
    const s = input.*;
    if (s.len >= 3 and s[0] == '%') {
        if (std.fmt.charToDigit(s[1], 16) catch null) |high| {
            if (std.fmt.charToDigit(s[2], 16) catch null) |low| {
                input.* = s[3..];
                return high * 16 + low;
            }
        }
    }
    input.* = s[1..];
    return s[0];
}

/// Path unescaping. Borrows the input when there is nothing to decode.
pub fn decode(a: A, s: S) A.Error!S {
    if (m.findScalar(u8, s, '%') == null) return s;
    const buf = try a.alloc(u8, s.len);
    var rest = s;
    var n: usize = 0;
    while (rest.len != 0) : (n += 1) buf[n] = byte(&rest);
    return buf[0..n];
}

/// Whether the escaped `s` decodes to `value`, without decoding it anywhere.
pub fn literalEql(s: S, value: S) bool {
    var rest = s;
    for (value) |c| {
        if (rest.len == 0 or byte(&rest) != c) return false;
    }
    return rest.len == 0;
}

fn validName(name: S) bool {
    const syntax = @import("../regexp/syntax.zig");
    var chars = name;
    while (chars.len != 0) {
        const rune = syntax.decode(chars);
        if (!syntax.replacementWord(rune.c)) return false;
        if (chars.len == name.len) {
            // A Go identifier does not start with a digit of any script.
            if (rune.c < 128 and std.ascii.isDigit(@intCast(rune.c))) return false; // below 128
            if (rune.c >= 128) for (@import("../regexp/tables.zig").t_Nd) |range| {
                if (rune.c >= range[0] and rune.c <= range[1] and (rune.c - range[0]) % range[2] == 0) return false;
            };
        }
        chars = chars[rune.size..];
    }
    return true;
}

pub fn parse(a: A, method: S, path: S) Error!Self {
    var reason: S = "";
    return parseReason(a, method, path, &reason);
}

/// `path` is "[HOST]/[PATH]". `reason` gets Go's message when the pattern is refused.
pub fn parseReason(a: A, method: S, path: S, reason: *S) Error!Self {
    return parseAt(a, method, path, if (method.len == 0) 0 else method.len + 1, reason);
}

/// `base` is where `path` starts in the text that the offsets of the messages count in.
fn parseAt(a: A, method: S, path: S, base: usize, reason: *S) Error!Self {
    for (method) |c| {
        if (!std.ascii.isAlphanumeric(c) and m.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
            return refuse(a, reason, 0, "invalid method");
    }
    const slash = m.findScalar(u8, path, '/') orelse return refuse(a, reason, base, "host/path missing /");
    const host = path[0..slash];
    if (m.findScalar(u8, host, '{')) |i| return refuse(a, reason, base + i, "host contains '{' (missing initial '/'?)");

    var list: std.ArrayList(Segment) = .empty;
    var it = m.splitScalar(u8, path[slash + 1 ..], '/');
    // Paths are cleaned before they are matched.
    if (method.len != 0 and !eq(method, "CONNECT")) {
        var clean = m.splitScalar(u8, path[slash + 1 ..], '/');
        while (clean.next()) |s| {
            if ((s.len == 0 and clean.peek() != null) or eq(s, ".") or eq(s, ".."))
                return refuse(a, reason, base + slash, "non-CONNECT pattern with unclean path can never match");
        }
    }
    while (true) {
        const offset = base + slash + 1 + (it.index orelse break);
        const s = it.next() orelse break;
        const last = it.peek() == null;
        var seg: Segment = .{ .kind = .literal, .text = s };
        if (s.len == 0 and last) {
            seg.kind = .rest;
        } else if (m.findScalar(u8, s, '{') == null) {
            seg.text = try decode(a, s);
        } else {
            if (s[0] != '{') return refuse(a, reason, offset, "bad wildcard segment (must start with '{')");
            if (s[s.len - 1] != '}') return refuse(a, reason, offset, "bad wildcard segment (must end with '}')");
            var name = s[1 .. s.len - 1];
            if (eq(name, "$")) {
                if (!last) return refuse(a, reason, offset, "{$} not at end");
                seg = .{ .kind = .end, .text = "/" };
            } else {
                const multi = m.endsWith(u8, name, "...");
                if (multi) name = name[0 .. name.len - 3];
                if (multi and !last) return refuse(a, reason, offset, "{...} wildcard not at end");
                if (name.len == 0) return refuse(a, reason, offset, "empty wildcard");
                if (!validName(name)) return refuse(a, reason, offset, "bad wildcard name");
                for (list.items) |p| {
                    if ((p.kind == .one or p.kind == .rest) and eq(p.text, name))
                        return refuse(a, reason, offset, "duplicate wildcard name");
                }
                seg = .{ .kind = if (multi) .rest else .one, .text = name };
            }
        }
        try list.append(a, seg);
    }
    const str = if (method.len == 0) try a.dupe(u8, path) else try m.concat(a, u8, &.{ method, " ", path });
    return .{ .method = method, .host = host, .parts = list.items, .str = str };
}

fn refuse(a: A, reason: *S, offset: usize, message: S) Error {
    reason.* = try a.print("at offset {d}: {s}", .{ offset, message });
    return error.InvalidPattern;
}

pub fn accepts(p: Self, method: S) bool {
    return p.method.len == 0 or eq(p.method, method) or (eq(p.method, "GET") and eq(method, "HEAD"));
}

pub const Relation = enum {
    equivalent,
    moreSpecific,
    moreGeneral,
    overlaps,
    disjoint,

    fn inverse(r: Relation) Relation {
        return switch (r) {
            .moreSpecific => .moreGeneral,
            .moreGeneral => .moreSpecific,
            else => r,
        };
    }
    fn combine(x: Relation, y: Relation) Relation {
        return switch (x) {
            .equivalent => y,
            .disjoint => .disjoint,
            .overlaps => if (y == .disjoint) .disjoint else .overlaps,
            .moreGeneral, .moreSpecific => if (y == .equivalent) x else if (y == x.inverse()) .overlaps else y,
        };
    }
};

fn compareMethods(x: Self, y: Self) Relation {
    if (eq(x.method, y.method)) return .equivalent;
    if (x.method.len == 0) return .moreGeneral;
    if (y.method.len == 0) return .moreSpecific;
    if (eq(x.method, "GET") and eq(y.method, "HEAD")) return .moreGeneral;
    if (eq(y.method, "GET") and eq(x.method, "HEAD")) return .moreSpecific;
    return .disjoint;
}

fn compareSegments(x: Segment, y: Segment) Relation {
    if (x.kind == .rest) return if (y.kind == .rest) .equivalent else .moreGeneral;
    if (y.kind == .rest) return .moreSpecific;
    if (x.kind == .one and y.kind == .one) return .equivalent;
    // A single wildcard does not match a trailing slash.
    if (x.kind == .one) return if (y.kind == .end) .disjoint else .moreGeneral;
    if (y.kind == .one) return if (x.kind == .end) .disjoint else .moreSpecific;
    return if (x.kind == y.kind and eq(x.text, y.text)) .equivalent else .disjoint;
}

fn endsInRest(p: Self) bool {
    return p.parts[p.parts.len - 1].kind == .rest;
}

fn comparePaths(x: Self, y: Self) Relation {
    if (x.parts.len != y.parts.len and !x.endsInRest() and !y.endsInRest()) return .disjoint;
    var rel: Relation = .equivalent;
    const common = @min(x.parts.len, y.parts.len);
    for (x.parts[0..common], y.parts[0..common]) |l, r| {
        rel = rel.combine(compareSegments(l, r));
        if (rel == .disjoint) return rel;
    }
    if (x.parts.len == y.parts.len) return rel;
    if (x.parts.len < y.parts.len and x.endsInRest()) return rel.combine(.moreGeneral);
    if (y.parts.len < x.parts.len and y.endsInRest()) return rel.combine(.moreSpecific);
    return .disjoint;
}

/// Methods and paths; the host is not looked at.
pub fn compare(x: Self, y: Self) Relation {
    const methods = x.compareMethods(y);
    return if (methods == .disjoint) .disjoint else methods.combine(x.comparePaths(y));
}

pub fn conflictsWith(x: Self, y: Self) bool {
    if (!eq(x.host, y.host)) return false;
    const rel = x.compare(y);
    return rel == .equivalent or rel == .overlaps;
}

const Text = std.ArrayList(u8);

fn writeSegment(a: A, out: *Text, s: Segment) A.Error!void {
    try out.append(a, '/');
    if (s.kind != .rest and s.kind != .end) try out.appendSlice(a, s.text);
}

/// A path that both match.
fn commonPath(a: A, x: Self, y: Self) A.Error!S {
    var out: Text = .empty;
    const common = @min(x.parts.len, y.parts.len);
    for (x.parts[0..common], y.parts[0..common]) |l, r| {
        try writeSegment(a, &out, if (l.kind == .one or l.kind == .rest) r else l);
    }
    for (x.parts[common..]) |s| try writeSegment(a, &out, s);
    for (y.parts[common..]) |s| try writeSegment(a, &out, s);
    return out.items;
}

/// A path that `x` matches and `y` does not.
fn differencePath(a: A, x: Self, y: Self) A.Error!S {
    var out: Text = .empty;
    const common = @min(x.parts.len, y.parts.len);
    for (x.parts[0..common], y.parts[0..common]) |l, r| {
        if (l.kind == .rest) {
            try out.append(a, '/');
            if (r.kind == .end) try out.appendSlice(a, if (l.text.len != 0) l.text else "x");
            return out.items;
        }
        if (r.kind != .rest and l.kind == .one and r.kind != .one and eq(l.text, r.text)) {
            // Any segment other than the literal of `y`.
            try out.append(a, '/');
            try out.appendSlice(a, r.text);
            try out.append(a, 'x');
        } else try writeSegment(a, &out, l);
    }
    for (x.parts[common..]) |s| try writeSegment(a, &out, s);
    for (y.parts[common..]) |s| try writeSegment(a, &out, s);
    return out.items;
}

/// Why two conflicting patterns conflict.
pub fn describeConflict(a: A, x: Self, y: Self) A.Error!S {
    const methods = x.compareMethods(y);
    const paths = x.comparePaths(y);
    const rel = methods.combine(paths);
    if (rel == .equivalent) return a.print("{s} matches the same requests as {s}", .{ x.str, y.str });
    if (paths == .overlaps) return a.print(
        \\{[x]s} and {[y]s} both match some paths, like "{[common]s}".
        \\But neither is more specific than the other.
        \\{[x]s} matches "{[only_x]s}", but {[y]s} doesn't.
        \\{[y]s} matches "{[only_y]s}", but {[x]s} doesn't.
    , .{
        .x = x.str,
        .y = y.str,
        .common = try commonPath(a, x, y),
        .only_x = try differencePath(a, x, y),
        .only_y = try differencePath(a, y, x),
    });
    if (methods == .moreGeneral) return a.print("{s} matches more methods than {s}, but has a more specific path pattern", .{ x.str, y.str });
    return a.print("{s} matches fewer methods than {s}, but has a more general path pattern", .{ x.str, y.str });
}

/// The value of a wildcard, still escaped. Only call on a path that the pattern matches.
pub fn capture(p: Self, path: S, key: S) S {
    if (key.len == 0) return "";
    var tail = path;
    for (p.parts) |seg| {
        if (tail.len == 0) break;
        tail = tail[1..];
        const n = m.findScalar(u8, tail, '/') orelse tail.len;
        if (eq(seg.text, key)) switch (seg.kind) {
            .one => return tail[0..n],
            .rest => return tail,
            else => {},
        };
        tail = tail[n..];
    }
    return "";
}

/// "[METHOD ][HOST]/[PATH]", as ServeMux takes it.
pub fn parseSpec(a: A, spec: S, reason: *S) Error!Self {
    if (spec.len == 0) {
        reason.* = "empty pattern";
        return error.InvalidPattern;
    }
    const i = m.findAny(u8, spec, " \t") orelse return parseReason(a, "", spec, reason);
    return parseAt(a, spec[0..i], m.trimStart(u8, spec[i..], " \t"), i + 1, reason);
}

fn testPattern(a: A, spec: S) !Self {
    var reason: S = "";
    return parseSpec(a, spec, &reason);
}

test "ServeMux CompareMethods and ComparePaths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { S, S, Relation }{
        .{ "/", "/", .equivalent },
        .{ "GET /", "GET /", .equivalent },
        .{ "HEAD /", "HEAD /", .equivalent },
        .{ "POST /", "POST /", .equivalent },
        .{ "GET /", "POST /", .disjoint },
        .{ "GET /", "/", .moreSpecific },
        .{ "HEAD /", "/", .moreSpecific },
        .{ "GET /", "HEAD /", .moreGeneral },
        .{ "/a", "/a", .equivalent },
        .{ "/a", "/b", .disjoint },
        .{ "/a", "/", .moreSpecific },
        .{ "/a", "/{$}", .disjoint },
        .{ "/a", "/{x}", .moreSpecific },
        .{ "/a", "/{x...}", .moreSpecific },
        .{ "/b/a", "/b/a", .equivalent },
        .{ "/b/a", "/b/b", .disjoint },
        .{ "/b/a", "/b/", .moreSpecific },
        .{ "/b/a", "/b/{$}", .disjoint },
        .{ "/b/a", "/b/{x}", .moreSpecific },
        .{ "/b/a", "/b/{x...}", .moreSpecific },
        .{ "/{z}/a", "/{z}/a", .equivalent },
        .{ "/{z}/a", "/{z}/b", .disjoint },
        .{ "/{z}/a", "/{z}/", .moreSpecific },
        .{ "/{z}/a", "/{z}/{$}", .disjoint },
        .{ "/{z}/a", "/{z}/{x}", .moreSpecific },
        .{ "/{z}/a", "/{z}/{x...}", .moreSpecific },
        .{ "/{z}", "/a", .moreGeneral },
        .{ "/{z}", "/a/b", .disjoint },
        .{ "/{z}", "/{$}", .disjoint },
        .{ "/{z}", "/{x}", .equivalent },
        .{ "/{z}", "/", .moreSpecific },
        .{ "/{z}", "/{x...}", .moreSpecific },
        .{ "/b/{z}", "/b/a", .moreGeneral },
        .{ "/b/{z}", "/b/a/b", .disjoint },
        .{ "/b/{z}", "/b/{$}", .disjoint },
        .{ "/b/{z}", "/b/{x}", .equivalent },
        .{ "/b/{z}", "/b/", .moreSpecific },
        .{ "/b/{z}", "/b/{x...}", .moreSpecific },
        .{ "/", "/a", .moreGeneral },
        .{ "/", "/a/b", .moreGeneral },
        .{ "/", "/{$}", .moreGeneral },
        .{ "/", "/{x}", .moreGeneral },
        .{ "/", "/", .equivalent },
        .{ "/", "/{x...}", .equivalent },
        .{ "/b/", "/b/a", .moreGeneral },
        .{ "/b/", "/b/a/b", .moreGeneral },
        .{ "/b/", "/b/{$}", .moreGeneral },
        .{ "/b/", "/b/{x}", .moreGeneral },
        .{ "/b/", "/b/", .equivalent },
        .{ "/b/", "/b/{x...}", .equivalent },
        .{ "/{z}/", "/{z}/a", .moreGeneral },
        .{ "/{z}/", "/{z}/a/b", .moreGeneral },
        .{ "/{z}/", "/{z}/{$}", .moreGeneral },
        .{ "/{z}/", "/{z}/{x}", .moreGeneral },
        .{ "/{z}/", "/{z}/", .equivalent },
        .{ "/{z}/", "/a/", .moreGeneral },
        .{ "/{z}/", "/{z}/{x...}", .equivalent },
        .{ "/{z}/", "/a/{x...}", .moreGeneral },
        .{ "/a/{z}/", "/{z}/a/", .overlaps },
        .{ "/a/{z}/b/", "/{x}/c/{y...}", .overlaps },
        .{ "/{m...}", "/a", .moreGeneral },
        .{ "/{m...}", "/a/b", .moreGeneral },
        .{ "/{m...}", "/{$}", .moreGeneral },
        .{ "/{m...}", "/{x}", .moreGeneral },
        .{ "/{m...}", "/", .equivalent },
        .{ "/{m...}", "/{x...}", .equivalent },
        .{ "/b/{m...}", "/b/a", .moreGeneral },
        .{ "/b/{m...}", "/b/a/b", .moreGeneral },
        .{ "/b/{m...}", "/b/{$}", .moreGeneral },
        .{ "/b/{m...}", "/b/{x}", .moreGeneral },
        .{ "/b/{m...}", "/b/", .equivalent },
        .{ "/b/{m...}", "/b/{x...}", .equivalent },
        .{ "/b/{m...}", "/a/{x...}", .disjoint },
        .{ "/{z}/{m...}", "/{z}/a", .moreGeneral },
        .{ "/{z}/{m...}", "/{z}/a/b", .moreGeneral },
        .{ "/{z}/{m...}", "/{z}/{$}", .moreGeneral },
        .{ "/{z}/{m...}", "/{z}/{x}", .moreGeneral },
        .{ "/{z}/{m...}", "/{w}/", .equivalent },
        .{ "/{z}/{m...}", "/a/", .moreGeneral },
        .{ "/{z}/{m...}", "/{z}/{x...}", .equivalent },
        .{ "/{z}/{m...}", "/a/{x...}", .moreGeneral },
        .{ "/a/{m...}", "/a/b/{y...}", .moreGeneral },
        .{ "/a/{m...}", "/a/{x}/{y...}", .moreGeneral },
        .{ "/a/{z}/{m...}", "/a/b/{y...}", .moreGeneral },
        .{ "/a/{z}/{m...}", "/{z}/a/", .overlaps },
        .{ "/a/{z}/{m...}", "/{z}/b/{y...}", .overlaps },
        .{ "/a/{z}/b/{m...}", "/{x}/c/{y...}", .overlaps },
        .{ "/a/{z}/a/{m...}", "/{x}/b", .disjoint },
        .{ "/{$}", "/a", .disjoint },
        .{ "/{$}", "/a/b", .disjoint },
        .{ "/{$}", "/{$}", .equivalent },
        .{ "/{$}", "/{x}", .disjoint },
        .{ "/{$}", "/", .moreSpecific },
        .{ "/{$}", "/{x...}", .moreSpecific },
        .{ "/b/{$}", "/b", .disjoint },
        .{ "/b/{$}", "/b/a", .disjoint },
        .{ "/b/{$}", "/b/a/b", .disjoint },
        .{ "/b/{$}", "/b/{$}", .equivalent },
        .{ "/b/{$}", "/b/{x}", .disjoint },
        .{ "/b/{$}", "/b/", .moreSpecific },
        .{ "/b/{$}", "/b/{x...}", .moreSpecific },
        .{ "/b/{$}", "/b/c/{x...}", .disjoint },
        .{ "/b/{x}/a/{$}", "/{x}/c/{y...}", .overlaps },
        .{ "/{x}/b/{$}", "/a/{x}/{y}", .disjoint },
        .{ "/{x}/b/{$}", "/a/{x}/c", .disjoint },
        .{ "/{z}/{$}", "/{z}/a", .disjoint },
        .{ "/{z}/{$}", "/{z}/a/b", .disjoint },
        .{ "/{z}/{$}", "/{z}/{$}", .equivalent },
        .{ "/{z}/{$}", "/{z}/{x}", .disjoint },
        .{ "/{z}/{$}", "/{z}/", .moreSpecific },
        .{ "/{z}/{$}", "/a/", .overlaps },
        .{ "/{z}/{$}", "/a/{x...}", .overlaps },
        .{ "/{z}/{$}", "/{z}/{x...}", .moreSpecific },
        .{ "/a/{z}/{$}", "/{z}/a/", .overlaps },
    }) |tc| try std.testing.expect((try testPattern(a, tc[0])).compare(try testPattern(a, tc[1])) == tc[2]);
}

test "ServeMux ConflictsWith and EscapedPathsAndPatterns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { S, S, bool }{
        .{ "/a", "/a", true },
        .{ "/a", "/ab", false },
        .{ "/a/b/cd", "/a/b/cd", true },
        .{ "/a/b/cd", "/a/b/c", false },
        .{ "/a/b/c", "/a/c/c", false },
        .{ "/{x}", "/{y}", true },
        .{ "/{x}", "/a", false },
        .{ "/{x}/{y}", "/{x}/a", false },
        .{ "/{x}/{y}", "/{x}/a/b", false },
        .{ "/{x}", "/a/{y}", false },
        .{ "/{x}/{y}", "/{x}/a/", false },
        .{ "/{x}", "/a/{y...}", false },
        .{ "/{x}/a/{y}", "/{x}/a/{y...}", false },
        .{ "/{x}/{y}", "/{x}/a/{$}", false },
        .{ "/{x}/{y}/{$}", "/{x}/a/{$}", false },
        .{ "/a/{x}", "/{x}/b", true },
        .{ "/", "GET /", false },
        .{ "/", "GET /foo", false },
        .{ "GET /", "GET /foo", false },
        .{ "GET /", "/foo", true },
        .{ "GET /foo", "HEAD /", true },
    }) |tc| {
        const x = try testPattern(a, tc[0]);
        const y = try testPattern(a, tc[1]);
        try std.testing.expect(x.conflictsWith(y) == tc[2] and y.conflictsWith(x) == tc[2]);
    }
}

test "ServeMux ParsePattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lit = struct {
        fn f(t: S) Segment {
            return .{ .kind = .literal, .text = t };
        }
    }.f;
    const one = struct {
        fn f(t: S) Segment {
            return .{ .kind = .one, .text = t };
        }
    }.f;
    const rest = struct {
        fn f(t: S) Segment {
            return .{ .kind = .rest, .text = t };
        }
    }.f;
    const end: Segment = .{ .kind = .end, .text = "/" };
    for ([_]struct { S, S, S, []const Segment }{
        .{ "/", "", "", &.{rest("")} },
        .{ "/a", "", "", &.{lit("a")} },
        .{ "/a/", "", "", &.{ lit("a"), rest("") } },
        .{ "/path/to/something", "", "", &.{ lit("path"), lit("to"), lit("something") } },
        .{ "/{w1}/lit/{w2}", "", "", &.{ one("w1"), lit("lit"), one("w2") } },
        .{ "/{w1}/lit/{w2}/", "", "", &.{ one("w1"), lit("lit"), one("w2"), rest("") } },
        .{ "example.com/", "", "example.com", &.{rest("")} },
        .{ "GET /", "GET", "", &.{rest("")} },
        .{ "POST example.com/foo/{w}", "POST", "example.com", &.{ lit("foo"), one("w") } },
        .{ "/{$}", "", "", &.{end} },
        .{ "DELETE example.com/a/{foo12}/{$}", "DELETE", "example.com", &.{ lit("a"), one("foo12"), end } },
        .{ "/foo/{$}", "", "", &.{ lit("foo"), end } },
        .{ "/{a}/foo/{rest...}", "", "", &.{ one("a"), lit("foo"), rest("rest") } },
        .{ "//", "", "", &.{ lit(""), rest("") } },
        .{ "/foo///./../bar", "", "", &.{ lit("foo"), lit(""), lit(""), lit("."), lit(".."), lit("bar") } },
        .{ "a.com/foo//", "", "a.com", &.{ lit("foo"), lit(""), rest("") } },
        .{ "/%61%62/%7b/%", "", "", &.{ lit("ab"), lit("{"), lit("%") } },
        .{ "GET\t  /", "GET", "", &.{rest("")} },
        .{ "POST \t  example.com/foo/{w}", "POST", "example.com", &.{ lit("foo"), one("w") } },
        .{ "DELETE    \texample.com/a/{foo12}/{$}", "DELETE", "example.com", &.{ lit("a"), one("foo12"), end } },
    }) |tc| {
        const p = try testPattern(a, tc[0]);
        try std.testing.expectEqualStrings(tc[1], p.method);
        try std.testing.expectEqualStrings(tc[2], p.host);
        try std.testing.expectEqual(tc[3].len, p.parts.len);
        for (tc[3], p.parts) |want, got| {
            try std.testing.expectEqual(want.kind, got.kind);
            try std.testing.expectEqualStrings(want.text, got.text);
        }
    }
    for ([_]struct { S, S }{
        .{ "", "empty pattern" },
        .{ "A=B /", "at offset 0: invalid method" },
        .{ " ", "at offset 1: host/path missing /" },
        .{ "/{w}x", "at offset 1: bad wildcard segment" },
        .{ "/x{w}", "at offset 1: bad wildcard segment" },
        .{ "/{wx", "at offset 1: bad wildcard segment" },
        .{ "/a/{/}/c", "at offset 3: bad wildcard segment" },
        .{ "/a/{%61}/c", "at offset 3: bad wildcard name" },
        .{ "/{a$}", "at offset 1: bad wildcard name" },
        .{ "/{}", "at offset 1: empty wildcard" },
        .{ "POST a.com/x/{}/y", "at offset 13: empty wildcard" },
        .{ "/{...}", "at offset 1: empty wildcard" },
        .{ "/{$...}", "at offset 1: bad wildcard" },
        .{ "/{$}/", "at offset 1: {$} not at end" },
        .{ "/{$}/x", "at offset 1: {$} not at end" },
        .{ "/abc/{$}/x", "at offset 5: {$} not at end" },
        .{ "/{a...}/", "at offset 1: {...} wildcard not at end" },
        .{ "/{a...}/x", "at offset 1: {...} wildcard not at end" },
        .{ "{a}/b", "at offset 0: host contains '{' (missing initial '/'?)" },
        .{ "/a/{x}/b/{x...}", "at offset 9: duplicate wildcard name" },
        .{ "GET //", "at offset 4: non-CONNECT pattern with unclean path" },
    }) |tc| {
        var reason: S = "";
        try std.testing.expectError(error.InvalidPattern, parseSpec(a, tc[0], &reason));
        try std.testing.expect(m.find(u8, reason, tc[1]) != null);
    }
}

test "ServeMux DescribeConflict, CommonPath and DifferencePath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { S, S, S }{
        .{ "/a/{x}", "/a/{y}", "the same requests" },
        .{ "/", "/{m...}", "the same requests" },
        .{ "/a/{x}", "/{y}/b", "both match some paths" },
        .{ "/a", "GET /{x}", "matches more methods than GET /{x}, but has a more specific path pattern" },
        .{ "GET /a", "HEAD /", "matches more methods than HEAD /, but has a more specific path pattern" },
        .{ "POST /", "/a", "matches fewer methods than /a, but has a more general path pattern" },
    }) |tc| {
        const got = try describeConflict(a, try testPattern(a, tc[0]), try testPattern(a, tc[1]));
        try std.testing.expect(m.find(u8, got, tc[2]) != null);
    }
    for ([_]struct { S, S, S }{
        .{ "/a/{x}", "/{x}/a", "/a/a" },
        .{ "/a/{z}/", "/{z}/a/", "/a/a/" },
        .{ "/a/{z}/{m...}", "/{z}/a/", "/a/a/" },
        .{ "/{z}/{$}", "/a/", "/a/" },
        .{ "/{z}/{$}", "/a/{x...}", "/a/" },
        .{ "/a/{z}/{$}", "/{z}/a/", "/a/a/" },
        .{ "/a/{x}/b/{y...}", "/{x}/c/{y...}", "/a/c/b/" },
        .{ "/a/{x}/b/", "/{x}/c/{y...}", "/a/c/b/" },
        .{ "/a/{x}/b/{$}", "/{x}/c/{y...}", "/a/c/b/" },
        .{ "/a/{z}/{x...}", "/{z}/b/{y...}", "/a/b/" },
    }) |tc| {
        const x = try testPattern(a, tc[0]);
        const y = try testPattern(a, tc[1]);
        try std.testing.expectEqual(Relation.overlaps, x.comparePaths(y));
        try std.testing.expectEqualStrings(tc[2], try commonPath(a, x, y));
    }
    for ([_]struct { S, S, S }{
        .{ "/a/{x}", "/{x}/a", "/a/x" },
        .{ "/{x}/a", "/a/{x}", "/x/a" },
        .{ "/a/{z}/", "/{z}/a/", "/a/z/" },
        .{ "/{z}/a/", "/a/{z}/", "/z/a/" },
        .{ "/{a}/a/", "/a/{z}/", "/ax/a/" },
        .{ "/a/{z}/{x...}", "/{z}/b/{y...}", "/a/z/" },
        .{ "/{z}/b/{y...}", "/a/{z}/{x...}", "/z/b/" },
        .{ "/a/b/", "/a/b/c", "/a/b/" },
        .{ "/a/b/{x...}", "/a/b/c", "/a/b/" },
        .{ "/a/b/{x...}", "/a/b/c/d", "/a/b/" },
        .{ "/a/b/{x...}", "/a/b/c/d/", "/a/b/" },
        .{ "/a/{z}/{m...}", "/{z}/a/", "/a/z/" },
        .{ "/{z}/a/", "/a/{z}/{m...}", "/z/a/" },
        .{ "/{z}/{$}", "/a/", "/z/" },
        .{ "/a/", "/{z}/{$}", "/a/x" },
        .{ "/{z}/{$}", "/a/{x...}", "/z/" },
        .{ "/a/{foo...}", "/{z}/{$}", "/a/foo" },
        .{ "/a/{z}/{$}", "/{z}/a/", "/a/z/" },
        .{ "/{z}/a/", "/a/{z}/{$}", "/z/a/x" },
        .{ "/a/{x}/b/{y...}", "/{x}/c/{y...}", "/a/x/b/" },
        .{ "/{x}/c/{y...}", "/a/{x}/b/{y...}", "/x/c/" },
        .{ "/a/{c}/b/", "/{x}/c/{y...}", "/a/cx/b/" },
        .{ "/{x}/c/{y...}", "/a/{c}/b/", "/x/c/" },
        .{ "/a/{x}/b/{$}", "/{x}/c/{y...}", "/a/x/b/" },
        .{ "/{x}/c/{y...}", "/a/{x}/b/{$}", "/x/c/" },
    }) |tc| {
        const x = try testPattern(a, tc[0]);
        const y = try testPattern(a, tc[1]);
        const rel = x.comparePaths(y);
        try std.testing.expect(rel == .overlaps or rel == .moreGeneral);
        try std.testing.expectEqualStrings(tc[2], try differencePath(a, x, y));
    }
}
