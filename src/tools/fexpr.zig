// Ported from: ganigeorgiev.com/fexpr@v0.7.0/scanner.go, parser.go
//! The filter language of PocketBase. Token literals are slices of the input where they can be; unescaped
//! text and the tree live in the arena. Unlike Go, groups are limited to `max_group_depth` levels.
const std = @import("std");
const text = @import("text.zig");
const tables = @import("regexp/tables.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Deeper groups would overflow the small stack of a fiber while parsing, building or writing them.
pub const max_group_depth = 100;
const max_function_depth = 3;

/// Why a filter, sort or query was refused, with the text of PocketBase. Lives in the arena.
pub const Diagnostic = struct { message: Bytes = "" };

pub const Error = Allocator.Error || error{InvalidQuery};

/// Sets the message and returns the error for it.
pub fn fail(arena: Allocator, diagnostic: *Diagnostic, comptime format: []const u8, args: anytype) Error {
    diagnostic.message = try std.fmt.allocPrint(arena, format, args);
    return error.InvalidQuery;
}

pub const JoinOp = enum { @"&&", @"||" };

pub const SignOp = enum {
    none,
    @"=",
    @"!=",
    @"~",
    @"!~",
    @"<",
    @"<=",
    @">",
    @">=",
    @"?=",
    @"?!=",
    @"?~",
    @"?!~",
    @"?<",
    @"?<=",
    @"?>",
    @"?>=",

    pub fn isAny(op: SignOp) bool {
        return @tagName(op)[0] == '?';
    }

    fn parse(literal: Bytes) ?SignOp {
        const op = std.meta.stringToEnum(SignOp, literal) orelse return null;
        return if (op == .none) null else op;
    }
};

pub const TokenType = enum { none, unexpected, eof, whitespace, join, sign, identifier, function, number, text, group, comment };

pub const Token = struct {
    type: TokenType = .none,
    literal: Bytes = "",
    /// The arguments of a function.
    meta: []const Token = &.{},
};

/// A token, and what is wrong with it.
pub const Scanned = struct { token: Token, problem: ?Bytes = null };

pub const Scanner = struct {
    arena: Allocator,
    data: Bytes,
    pos: usize = 0,

    /// Bytes that are no UTF-8 are read as U+FFFD, as Go decodes them.
    pub fn init(arena: Allocator, data: Bytes) Allocator.Error!Scanner {
        return .{ .arena = arena, .data = try text.clean(arena, data) };
    }

    /// The next token. A NUL byte ends the input, or the token it is in.
    pub fn scan(s: *Scanner) Allocator.Error!Scanned {
        if (s.pos >= s.data.len) return .{ .token = .{ .type = .eof } };
        switch (s.data[s.pos]) {
            0 => {
                s.pos += 1;
                return .{ .token = .{ .type = .eof } };
            },
            ' ', '\t', '\n' => return .{ .token = .{ .type = .whitespace, .literal = s.takeWhile(isWhitespace) } },
            '(' => return s.group(),
            'a'...'z', 'A'...'Z', '@', '_', '#' => return s.identifier(max_function_depth),
            '-', '0'...'9' => return s.number(),
            '\'', '"' => return s.quoted(false),
            '=', '?', '!', '>', '<', '~' => {
                const literal = s.takeWhile(isSign);
                return s.checked(.sign, literal, SignOp.parse(literal) != null, "invalid sign operator ");
            },
            '&', '|' => {
                const literal = s.takeWhile(isJoin);
                return s.checked(.join, literal, std.meta.stringToEnum(JoinOp, literal) != null, "invalid join operator ");
            },
            '/' => return s.comment(),
            else => {
                const rune = s.takeRune();
                return .{ .token = .{ .type = .unexpected, .literal = rune }, .problem = try s.message("unexpected character {s}", .{
                    try quoteRune(s.arena, rune),
                }) };
            },
        }
    }

    fn message(s: *Scanner, comptime format: []const u8, args: anytype) Allocator.Error!Bytes {
        return std.fmt.allocPrint(s.arena, format, args);
    }

    fn checked(s: *Scanner, token_type: TokenType, literal: Bytes, valid: bool, comptime what: []const u8) Allocator.Error!Scanned {
        return .{
            .token = .{ .type = token_type, .literal = literal },
            .problem = if (valid) null else try s.message(what ++ "{s}", .{try quote(s.arena, literal)}),
        };
    }

    fn takeRune(s: *Scanner) Bytes {
        const start = s.pos;
        s.pos += text.decode(s.data[start..]).size;
        return s.data[start..s.pos];
    }

    /// Also consumes a NUL that ends the run.
    fn takeWhile(s: *Scanner, comptime belongs: fn (u8) bool) Bytes {
        const start = s.pos;
        while (s.pos < s.data.len) : (s.pos += 1) {
            const c = s.data[s.pos];
            if (c == 0) {
                s.pos += 1;
                return s.data[start .. s.pos - 1];
            }
            if (!belongs(c)) break;
        }
        return s.data[start..s.pos];
    }

    fn number(s: *Scanner) Allocator.Error!Scanned {
        const start = s.pos;
        var end = start;
        var had_dot = false;
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            if (c == 0) {
                s.pos += 1;
                break;
            }
            if (!std.ascii.isDigit(c) and (c != '-' or s.pos != start) and (c != '.' or had_dot)) break;
            if (c == '.') had_dot = true;
            s.pos += 1;
            end = s.pos;
        }
        const literal = s.data[start..end];
        const valid = !std.mem.eql(u8, literal, "-") and literal[0] != '.' and literal[literal.len - 1] != '.';
        return s.checked(.number, literal, valid, "invalid number ");
    }

    /// With `preserve` the quotes and escapes stay as they are written.
    fn quoted(s: *Scanner, preserve: bool) Allocator.Error!Scanned {
        const start = s.pos;
        const mark = s.data[start];
        s.pos += 1;
        var end = s.pos;
        var escaped = false;
        var matched = false;
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            s.pos += 1;
            if (c == 0) break;
            end = s.pos;
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == mark) {
                matched = true;
                break;
            }
        }
        var literal: Bytes = s.data[start..end];
        if (!preserve) {
            const content = s.data[start + 1 .. if (matched) end - 1 else end];
            if (std.mem.findScalar(u8, content, '\\') == null) {
                // An unterminated text keeps its quote, to make the error easier to read.
                if (matched) literal = content;
            } else {
                var out: std.ArrayList(u8) = .empty;
                if (!matched) try out.append(s.arena, mark);
                try unescape(s.arena, &out, content);
                literal = out.items;
            }
        }
        return s.checked(.text, literal, matched, "invalid quoted text ");
    }

    fn unescape(arena: Allocator, out: *std.ArrayList(u8), content: Bytes) Allocator.Error!void {
        var escaped = false;
        for (content) |c| {
            if (escaped) {
                escaped = false;
                switch (c) {
                    'n' => try out.append(arena, '\n'),
                    't' => try out.append(arena, '\t'),
                    'r' => try out.append(arena, '\r'),
                    '\\', '\'', '"' => try out.append(arena, c),
                    else => try out.appendSlice(arena, &.{ '\\', c }),
                }
            } else if (c == '\\') {
                escaped = true;
            } else try out.append(arena, c);
        }
    }

    /// The first byte is '/'. The second one is consumed even if it is not.
    fn comment(s: *Scanner) Allocator.Error!Scanned {
        s.pos += 1;
        const second = if (s.pos < s.data.len) s.takeRune() else "";
        if (!std.mem.eql(u8, second, "/")) return .{ .token = .{ .type = .comment }, .problem = "invalid comment" };
        const start = s.pos;
        var end = start;
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            s.pos += 1;
            if (c == 0 or c == '\n') break;
            end = s.pos;
        }
        return .{ .token = .{ .type = .comment, .literal = text.trim(s.data[start..end]) } };
    }

    fn identifier(s: *Scanner, depth: u8) Allocator.Error!Scanned {
        const start = s.pos;
        s.pos += 1;
        var end = s.pos;
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            if (c == 0) {
                s.pos += 1;
                break;
            }
            if (c == '(') {
                const name = s.data[start..s.pos];
                const problem = if (depth == 0)
                    try s.message("max nested function arguments reached (max: {d})", .{max_function_depth})
                else if (!isValidIdentifier(name))
                    try s.message("invalid function name {s}", .{try quote(s.arena, name)})
                else
                    return s.function(name, depth);
                s.pos += 1;
                return .{ .token = .{ .type = .function, .literal = name }, .problem = problem };
            }
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != ':' and c != '_') break;
            s.pos += 1;
            end = s.pos;
        }
        const literal = s.data[start..end];
        return s.checked(.identifier, literal, isValidIdentifier(literal), "invalid identifier ");
    }

    /// The position is at the '('.
    fn function(s: *Scanner, name: Bytes, depth: u8) Allocator.Error!Scanned {
        s.pos += 1;
        var args: std.ArrayList(Token) = .empty;
        var expect_comma = false;
        var closed = false;
        var problem: ?Bytes = null;
        const quoted_name = try quote(s.arena, name);
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            s.pos += 1;
            if (c == 0) break;
            if (c == ')') {
                closed = true;
                break;
            }
            if (isWhitespace(c)) {
                _ = s.takeWhile(isWhitespace);
                continue;
            }
            s.pos -= 1;
            if (c == '/') {
                const scanned = try s.comment();
                if (scanned.problem) |cause| {
                    problem = try s.message("failed to scan comment in function {s}: {s}", .{ quoted_name, cause });
                    break;
                }
                continue;
            }
            const is_comma = c == ',';
            if (expect_comma != is_comma) {
                problem = try s.message("{s} in function {s}", .{
                    if (expect_comma) "expected comma after the last argument" else "unexpected comma",
                    quoted_name,
                });
                s.pos += text.decode(s.data[s.pos..]).size;
                break;
            }
            expect_comma = false;
            if (is_comma) {
                s.pos += 1;
                continue;
            }
            const scanned, const kind: []const u8 = switch (c) {
                'a'...'z', 'A'...'Z', '@', '_', '#' => .{ try s.identifier(depth - 1), "identifier" },
                '-', '0'...'9' => .{ try s.number(), "number" },
                '\'', '"' => .{ try s.quoted(false), "text" },
                else => {
                    problem = try s.message("unsupported argument character {s} in function {s}", .{
                        try quoteRune(s.arena, s.takeRune()),
                        quoted_name,
                    });
                    break;
                },
            };
            if (scanned.problem) |cause| {
                problem = try s.message("invalid {s} argument {s} in function {s}: {s}", .{
                    kind, try quote(s.arena, scanned.token.literal), quoted_name, cause,
                });
                break;
            }
            try args.append(s.arena, scanned.token);
            expect_comma = true;
        }
        if (problem == null and !closed) {
            problem = try s.message("invalid or incomplete function {s} (expected ')')", .{quoted_name});
        }
        return .{ .token = .{ .type = .function, .literal = name, .meta = args.items }, .problem = problem };
    }

    /// The position is at the '('. The literal is what is between the outer parentheses.
    fn group(s: *Scanner) Allocator.Error!Scanned {
        s.pos += 1;
        const start = s.pos;
        var end = start;
        var open: usize = 1;
        while (s.pos < s.data.len) {
            const c = s.data[s.pos];
            if (c == '\'' or c == '"') {
                const at = s.pos;
                const scanned = try s.quoted(true);
                end = at + scanned.token.literal.len;
                if (scanned.problem) |problem| {
                    return .{ .token = .{ .type = .group, .literal = s.data[start..end] }, .problem = problem };
                }
                continue;
            }
            s.pos += 1;
            if (c == 0) break;
            if (c == '(') open += 1;
            if (c == ')') {
                open -= 1;
                if (open == 0) break;
            }
            end = s.pos;
        }
        return .{
            .token = .{ .type = .group, .literal = s.data[start..end] },
            .problem = if (open == 0) null else try s.message("invalid formatted group - missing {d} closing bracket(s)", .{open}),
        };
    }
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

fn isSign(c: u8) bool {
    return switch (c) {
        '=', '?', '!', '>', '<', '~' => true,
        else => false,
    };
}

fn isJoin(c: u8) bool {
    return c == '&' or c == '|';
}

/// Does not end with a combine character and is more than a special start character.
fn isValidIdentifier(literal: Bytes) bool {
    if (literal.len == 0) return false;
    const last = literal[literal.len - 1];
    if (last == '.' or last == ':') return false;
    return literal.len != 1 or (literal[0] != '@' and literal[0] != '_' and literal[0] != '#');
}

pub const Expr = struct {
    left: Token = .{},
    op: SignOp = .none,
    right: Token = .{},

    pub fn isZero(e: Expr) bool {
        return e.op == .none and e.left.literal.len == 0 and e.left.type == .none and
            e.right.literal.len == 0 and e.right.type == .none;
    }
};

pub const ExprGroup = struct {
    join: JoinOp,
    item: union(enum) { expr: Expr, group: []const ExprGroup },
};

/// The tree of a filter. Comments and whitespace are dropped. It borrows `input` and the arena.
pub fn parse(arena: Allocator, input: Bytes, diagnostic: *Diagnostic) Error![]const ExprGroup {
    return parseAt(arena, input, diagnostic, 0);
}

fn parseAt(arena: Allocator, input: Bytes, diagnostic: *Diagnostic, depth: usize) Error![]const ExprGroup {
    var result: std.ArrayList(ExprGroup) = .empty;
    var scanner: Scanner = try .init(arena, input);
    var step: enum { before_sign, sign, after_sign, join } = .before_sign;
    var join: JoinOp = .@"&&";
    var expr: Expr = .{};
    while (true) {
        const scanned = try scanner.scan();
        if (scanned.problem) |problem| {
            diagnostic.message = problem;
            return error.InvalidQuery;
        }
        const t = scanned.token;
        switch (t.type) {
            .eof => break,
            .whitespace, .comment => continue,
            .group => {
                if (depth == max_group_depth) {
                    return fail(arena, diagnostic, "max nested groups reached (max: {d})", .{max_group_depth});
                }
                const inner = try parseAt(arena, t.literal, diagnostic, depth + 1);
                if (inner.len > 0) try result.append(arena, .{ .join = join, .item = .{ .group = inner } });
                step = .join;
                continue;
            },
            else => {},
        }
        const operand = t.type == .identifier or t.type == .text or t.type == .number or t.type == .function;
        switch (step) {
            .before_sign => {
                if (!operand) return unexpected(arena, diagnostic, "left operand (identifier, function, text or number)", t);
                expr = .{ .left = t };
                step = .sign;
            },
            .sign => {
                if (t.type != .sign) return unexpected(arena, diagnostic, "a sign operator", t);
                expr.op = SignOp.parse(t.literal).?; // the scanner refused all others
                step = .after_sign;
            },
            .after_sign => {
                if (!operand) return unexpected(arena, diagnostic, "right operand (identifier, function text or number)", t);
                expr.right = t;
                try result.append(arena, .{ .join = join, .item = .{ .expr = expr } });
                step = .join;
            },
            .join => {
                if (t.type != .join) return unexpected(arena, diagnostic, "&& or ||", t);
                join = if (std.mem.eql(u8, t.literal, "||")) .@"||" else .@"&&";
                step = .before_sign;
            },
        }
    }
    if (step != .join) {
        if (result.items.len == 0 and expr.isZero()) return fail(arena, diagnostic, "empty filter expression", .{});
        return fail(arena, diagnostic, "invalid or incomplete filter expression", .{});
    }
    return result.items;
}

fn unexpected(arena: Allocator, diagnostic: *Diagnostic, comptime wanted: []const u8, t: Token) Error {
    return fail(arena, diagnostic, "expected " ++ wanted ++ ", got {s} ({s})", .{ try quote(arena, t.literal), @tagName(t.type) });
}

/// `strconv.Quote`.
pub fn quote(arena: Allocator, input: Bytes) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    var rest = input;
    while (rest.len > 0) {
        const rune = text.decode(rest);
        if (rune.c == 0xfffd and rune.size == 1) {
            try out.print(arena, "\\x{x:0>2}", .{rest[0]});
        } else try appendEscaped(arena, &out, rune.c, rest[0..rune.size], '"');
        rest = rest[rune.size..];
    }
    try out.append(arena, '"');
    return out.items;
}

/// `strconv.QuoteRune` of the one rune in `bytes`.
fn quoteRune(arena: Allocator, bytes: Bytes) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    try appendEscaped(arena, &out, text.decode(bytes).c, bytes, '\'');
    try out.append(arena, '\'');
    return out.items;
}

fn appendEscaped(arena: Allocator, out: *std.ArrayList(u8), c: u32, bytes: Bytes, mark: u8) Allocator.Error!void {
    // c is `mark`, a u8, or the backslash, so it fits.
    if (c == mark or c == '\\') return out.appendSlice(arena, &.{ '\\', @intCast(c) });
    if (isPrint(c)) return out.appendSlice(arena, bytes);
    switch (c) {
        7 => try out.appendSlice(arena, "\\a"),
        8 => try out.appendSlice(arena, "\\b"),
        12 => try out.appendSlice(arena, "\\f"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        11 => try out.appendSlice(arena, "\\v"),
        else => if (c < ' ' or c == 0x7f) {
            try out.print(arena, "\\x{x:0>2}", .{c});
        } else if (c < 0x10000) {
            try out.print(arena, "\\u{x:0>4}", .{c});
        } else try out.print(arena, "\\U{x:0>8}", .{c}),
    }
}

/// `unicode.IsPrint`: letters, marks, numbers, punctuation, symbols and the ASCII space.
fn isPrint(c: u32) bool {
    if (c < 128) return c >= ' ' and c < 127;
    for (tables.classes) |class| {
        if (class.name.len != 1 or std.mem.findScalar(u8, "lmnps", class.name[0]) == null) continue;
        var ranges = class.ranges;
        while (ranges.len > 0) {
            const mid = ranges.len / 2;
            const row = ranges[mid];
            if (c < row[0]) {
                ranges = ranges[0..mid];
            } else if (c > row[1]) {
                ranges = ranges[mid + 1 ..];
            } else if ((c - row[0]) % row[2] == 0) return true else break;
        }
    }
    return false;
}

const testing = std.testing;

/// The `%v` of Go for a token, a list of tokens and a tree.
const Print = struct {
    out: std.ArrayList(u8) = .empty,
    arena: Allocator,

    fn write(p: *Print, bytes: Bytes) !void {
        try p.out.appendSlice(p.arena, bytes);
    }

    fn token(p: *Print, t: Token) !void {
        try p.write("{");
        if (t.type == .function) {
            try p.write("[");
            for (t.meta, 0..) |arg, i| {
                if (i > 0) try p.write(" ");
                try p.token(arg);
            }
            try p.write("]");
        } else try p.write("<nil>");
        try p.out.print(p.arena, " {s} {s}}}", .{ @tagName(t.type), t.literal });
    }

    fn groups(p: *Print, list: []const ExprGroup) !void {
        try p.write("[");
        for (list, 0..) |g, i| {
            if (i > 0) try p.write(" ");
            try p.write("{");
            switch (g.item) {
                .expr => |e| {
                    try p.write("{");
                    try p.token(e.left);
                    try p.out.print(p.arena, " {s} ", .{@tagName(e.op)});
                    try p.token(e.right);
                    try p.write("}");
                },
                .group => |inner| try p.groups(inner),
            }
            try p.out.print(p.arena, " {s}}}", .{@tagName(g.join)});
        }
        try p.write("]");
    }
};

test "NewScanner" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s: Scanner = try .init(arena.allocator(), "test");
    try testing.expectEqualStrings("test", s.data);
}

test "ScannerScan" {
    const Output = struct { bool, Bytes };
    const scenarios = [_]struct { Bytes, []const Output }{
        // whitespace
        .{ "   ", &.{.{ false, "{<nil> whitespace    }" }} },
        .{ "test 123", &.{ .{ false, "{<nil> identifier test}" }, .{ false, "{<nil> whitespace  }" }, .{ false, "{<nil> number 123}" } } },
        // identifier
        .{ "test", &.{.{ false, "{<nil> identifier test}" }} },
        .{ "@", &.{.{ true, "{<nil> identifier @}" }} },
        .{ "test:", &.{.{ true, "{<nil> identifier test:}" }} },
        .{ "test.", &.{.{ true, "{<nil> identifier test.}" }} },
        .{ "@test.123:c", &.{.{ false, "{<nil> identifier @test.123:c}" }} },
        .{ "_test_a.123", &.{.{ false, "{<nil> identifier _test_a.123}" }} },
        .{ "#test.123:456", &.{.{ false, "{<nil> identifier #test.123:456}" }} },
        .{ ".test.123", &.{ .{ true, "{<nil> unexpected .}" }, .{ false, "{<nil> identifier test.123}" } } },
        .{ ":test.123", &.{ .{ true, "{<nil> unexpected :}" }, .{ false, "{<nil> identifier test.123}" } } },
        .{ "test#@", &.{ .{ false, "{<nil> identifier test}" }, .{ true, "{<nil> identifier #}" }, .{ true, "{<nil> identifier @}" } } },
        .{ "test'", &.{ .{ false, "{<nil> identifier test}" }, .{ true, "{<nil> text '}" } } },
        .{ "test\"d", &.{ .{ false, "{<nil> identifier test}" }, .{ true, "{<nil> text \"d}" } } },
        // number
        .{ "123", &.{.{ false, "{<nil> number 123}" }} },
        .{ "-123", &.{.{ false, "{<nil> number -123}" }} },
        .{ "-123.456", &.{.{ false, "{<nil> number -123.456}" }} },
        .{ "123.456", &.{.{ false, "{<nil> number 123.456}" }} },
        .{ "12.34.56", &.{ .{ false, "{<nil> number 12.34}" }, .{ true, "{<nil> unexpected .}" }, .{ false, "{<nil> number 56}" } } },
        .{ ".123", &.{ .{ true, "{<nil> unexpected .}" }, .{ false, "{<nil> number 123}" } } },
        .{ "- 123", &.{ .{ true, "{<nil> number -}" }, .{ false, "{<nil> whitespace  }" }, .{ false, "{<nil> number 123}" } } },
        .{ "12-3", &.{ .{ false, "{<nil> number 12}" }, .{ false, "{<nil> number -3}" } } },
        .{ "123.abc", &.{ .{ true, "{<nil> number 123.}" }, .{ false, "{<nil> identifier abc}" } } },
        // text
        .{ "\"\"", &.{.{ false, "{<nil> text }" }} },
        .{ "''", &.{.{ false, "{<nil> text }" }} },
        .{ "'test'", &.{.{ false, "{<nil> text test}" }} },
        .{ "'te\\'st'", &.{.{ false, "{<nil> text te'st}" }} },
        .{ "\"te\\\"st\"", &.{.{ false, "{<nil> text te\"st}" }} },
        .{
            \\"tes@#,;!@#%^'\"t"
            ,
            &.{.{ false, "{<nil> text tes@#,;!@#%^'\"t}" }},
        },
        .{
            \\'tes@#,;!@#%^\'"t'
            ,
            &.{.{ false, "{<nil> text tes@#,;!@#%^'\"t}" }},
        },
        .{ "\"test", &.{.{ true, "{<nil> text \"test}" }} },
        .{ "'test", &.{.{ true, "{<nil> text 'test}" }} },
        .{ "'АБЦ", &.{.{ true, "{<nil> text 'АБЦ}" }} },
        // join types
        .{ "&&||", &.{.{ true, "{<nil> join &&||}" }} },
        .{ "&& ||", &.{ .{ false, "{<nil> join &&}" }, .{ false, "{<nil> whitespace  }" }, .{ false, "{<nil> join ||}" } } },
        .{ "'||test&&'&&123", &.{ .{ false, "{<nil> text ||test&&}" }, .{ false, "{<nil> join &&}" }, .{ false, "{<nil> number 123}" } } },
        // expression signs
        .{ "=!=", &.{.{ true, "{<nil> sign =!=}" }} },
        .{ "= != ~ !~ > >= < <= ?= ?!= ?~ ?!~ ?> ?>= ?< ?<=", &.{
            .{ false, "{<nil> sign =}" },   .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign !=}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ~}" },   .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign !~}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign >}" },   .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign >=}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign <}" },   .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign <=}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?=}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?!=}" }, .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?~}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?!~}" }, .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?>}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?>=}" }, .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?<}" },  .{ false, "{<nil> whitespace  }" },
            .{ false, "{<nil> sign ?<=}" },
        } },
        // comments
        .{ "/ test", &.{ .{ true, "{<nil> comment }" }, .{ false, "{<nil> identifier test}" } } },
        .{ "/ / test", &.{ .{ true, "{<nil> comment }" }, .{ true, "{<nil> comment }" }, .{ false, "{<nil> identifier test}" } } },
        .{ "//", &.{.{ false, "{<nil> comment }" }} },
        .{ "//test", &.{.{ false, "{<nil> comment test}" }} },
        .{ "// test", &.{.{ false, "{<nil> comment test}" }} },
        .{ "//   test1 //test2  ", &.{.{ false, "{<nil> comment test1 //test2}" }} },
        .{ "///test", &.{.{ false, "{<nil> comment /test}" }} },
        // funcs
        .{ "test()", &.{.{ false, "{[] function test}" }} },
        .{ "test(a, b", &.{.{ true, "{[{<nil> identifier a} {<nil> identifier b}] function test}" }} },
        .{ "@test:abc()", &.{.{ false, "{[] function @test:abc}" }} },
        .{ "test(  a  )", &.{.{ false, "{[{<nil> identifier a}] function test}" }} },
        .{ "test(a, b)", &.{.{ false, "{[{<nil> identifier a} {<nil> identifier b}] function test}" }} },
        .{ "test(a, b,  )", &.{.{ false, "{[{<nil> identifier a} {<nil> identifier b}] function test}" }} },
        .{ "test(a,,)", &.{ .{ true, "{[{<nil> identifier a}] function test}" }, .{ true, "{<nil> unexpected )}" } } },
        .{ "test(a,,,b)", &.{ .{ true, "{[{<nil> identifier a}] function test}" }, .{ true, "{<nil> unexpected ,}" }, .{ false, "{<nil> identifier b}" }, .{ true, "{<nil> unexpected )}" } } },
        .{ "test(   @test.a.b:test  , 123, \"ab)c\", 'd,ce', false)", &.{.{ false, "{[{<nil> identifier @test.a.b:test} {<nil> number 123} {<nil> text ab)c} {<nil> text d,ce} {<nil> identifier false}] function test}" }} },
        .{ "test(a //test)", &.{.{ true, "{[{<nil> identifier a}] function test}" }} },
        .{ "test(a //test\n)", &.{.{ false, "{[{<nil> identifier a}] function test}" }} },
        .{ "test(a, //test\n, b)", &.{ .{ true, "{[{<nil> identifier a}] function test}" }, .{ false, "{<nil> whitespace  }" }, .{ false, "{<nil> identifier b}" }, .{ true, "{<nil> unexpected )}" } } },
        .{ "test(a, //test\n b)", &.{.{ false, "{[{<nil> identifier a} {<nil> identifier b}] function test}" }} },
        .{ "test(a, test(test(b), c), d)", &.{.{ false, "{[{<nil> identifier a} {[{[{<nil> identifier b}] function test} {<nil> identifier c}] function test} {<nil> identifier d}] function test}" }} },
        // max funcs depth
        .{ "a(b(c(1)))", &.{.{ false, "{[{[{[{<nil> number 1}] function c}] function b}] function a}" }} },
        .{ "a(b(c(d(1))))", &.{ .{ true, "{[] function a}" }, .{ false, "{<nil> number 1}" }, .{ true, "{<nil> unexpected )}" }, .{ true, "{<nil> unexpected )}" }, .{ true, "{<nil> unexpected )}" }, .{ true, "{<nil> unexpected )}" } } },
        // groups/parenthesis
        .{ "a)", &.{ .{ false, "{<nil> identifier a}" }, .{ true, "{<nil> unexpected )}" } } },
        .{ "(a b c", &.{.{ true, "{<nil> group a b c}" }} },
        .{ "(a b c)", &.{.{ false, "{<nil> group a b c}" }} },
        .{ "((a b c))", &.{.{ false, "{<nil> group (a b c)}" }} },
        .{ "((a )b c))", &.{ .{ false, "{<nil> group (a )b c}" }, .{ true, "{<nil> unexpected )}" } } },
        .{ "(\"ab)(\"c)", &.{.{ false, "{<nil> group \"ab)(\"c}" }} },
        .{ "(\"ab)(c)", &.{.{ true, "{<nil> group \"ab)(c)}" }} },
        .{ "( func(1, 2, 3, func(4)) a b c )", &.{.{ false, "{<nil> group  func(1, 2, 3, func(4)) a b c }" }} },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (scenarios) |scenario| {
        errdefer std.debug.print("input: {s}\n", .{scenario[0]});
        var s: Scanner = try .init(a, scenario[0]);
        for (scenario[1]) |expected| {
            const scanned = try s.scan();
            var p: Print = .{ .arena = a };
            try p.token(scanned.token);
            try testing.expectEqualStrings(expected[1], p.out.items);
            try testing.expectEqual(expected[0], scanned.problem != null);
        }
        const last = try s.scan();
        try testing.expect(last.problem == null and last.token.type == .eof);
    }
}

test "ExprIzZero" {
    const scenarios = [_]struct { Expr, bool }{
        .{ .{}, true },
        .{ .{ .op = .@"?=" }, false },
        .{ .{ .left = .{ .literal = "123" } }, false },
        .{ .{ .left = .{ .type = .whitespace } }, false },
        .{ .{ .right = .{ .literal = "123" } }, false },
        .{ .{ .right = .{ .type = .whitespace } }, false },
    };
    for (scenarios) |s| try testing.expectEqual(s[1], s[0].isZero());
}

test "Parse" {
    const errors = [_]Bytes{
        "> 1",           "a >",           "a > >",           "a > %",           "a ! 1",           "a - 1",           "a + 1",             "1 - 1",
        "1 + 1",         "> a 1",         "a || 1",          "a && 1",          "test > 1 &&",     "|| test = 1",     "test = 1 && ||",    "test = 1 && a",
        "test = 1 && a", "test = 1 && \"a\"", "test = 1 a",  "test = 1 a",      "test = 1 \"a\"",  "test = 1@test",   "test = .@test",
        // mismatched text quotes
        "test = \"demo'",
        "test = 'demo\"", "test = 'demo'\"", "test = 'demo''", "test = \"demo\"'", "test = \"demo\"\"", "test = \"\"demo\"\"", "test = ''demo''",
        "test = `demo`",
        // control and esc chars
        \\demo='te\\'st'
        ,
        \\(demo='te\\'st')
        ,
        \\demo="te\\"st"
        ,
        \\demo="te\\\\"st"
        ,
        \\(demo="te\\"st")
        ,
        \\demo1 = 'a\' && demo2 = 2
        ,
        \\(demo1 = 'a\' && demo2 = 2)
        ,
        // comments
        "test = / demo", "test = // demo", "// demo",
        // invalid parenthesis
        "(a=1",          "a=1)",          "((a=1)",          "{a=1}",           "[a=1]",           "((a=1 || a=2) && c=1))",
        // empty group
        "()",
    };
    const a1 = "{{{<nil> identifier a} = {<nil> number 1}} &&}";
    const valid = [_]struct { Bytes, Bytes }{
        .{
            \\demo='a\b\c\d'
            ,
            \\[{{{<nil> identifier demo} = {<nil> text a\b\c\d}} &&}]
        },
        .{
            \\demo='a\n'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\n}} &&}]",
        },
        .{
            \\demo='a\r'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\r}} &&}]",
        },
        .{
            \\demo='a\t'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\t}} &&}]",
        },
        .{
            \\demo='a\r\n'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\r\n}} &&}]",
        },
        .{
            \\demo='a\nb'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\nb}} &&}]",
        },
        .{
            \\demo='a\tb'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\tb}} &&}]",
        },
        .{
            \\demo='te\'st'
            ,
            "[{{{<nil> identifier demo} = {<nil> text te'st}} &&}]",
        },
        .{
            \\(demo='te\'st')
            ,
            "[{[{{{<nil> identifier demo} = {<nil> text te'st}} &&}] &&}]",
        },
        .{
            \\demo="te\"st"
            ,
            "[{{{<nil> identifier demo} = {<nil> text te\"st}} &&}]",
        },
        .{
            \\(demo="te\"st")
            ,
            "[{[{{{<nil> identifier demo} = {<nil> text te\"st}} &&}] &&}]",
        },
        .{
            \\demo="te\\\"st"
            ,
            "[{{{<nil> identifier demo} = {<nil> text te\\\"st}} &&}]",
        },
        .{
            \\demo="te\'st"
            ,
            "[{{{<nil> identifier demo} = {<nil> text te'st}} &&}]",
        },
        .{
            \\(demo="te\'st")
            ,
            "[{[{{{<nil> identifier demo} = {<nil> text te'st}} &&}] &&}]",
        },
        .{
            \\demo="te\\'st"
            ,
            "[{{{<nil> identifier demo} = {<nil> text te\\'st}} &&}]",
        },
        .{
            \\(demo="te\\'st")
            ,
            "[{[{{{<nil> identifier demo} = {<nil> text te\\'st}} &&}] &&}]",
        },
        .{
            \\demo="te\\\'st"
            ,
            "[{{{<nil> identifier demo} = {<nil> text te\\'st}} &&}]",
        },
        .{
            \\demo = 'a\\'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a\\}} &&}]",
        },
        .{
            \\(demo = 'a\\')
            ,
            "[{[{{{<nil> identifier demo} = {<nil> text a\\}} &&}] &&}]",
        },
        .{
            \\demo = 'a\'\\'
            ,
            "[{{{<nil> identifier demo} = {<nil> text a'\\}} &&}]",
        },
        .{
            \\demo1 = 'a\\' && demo2 = 2
            ,
            "[{{{<nil> identifier demo1} = {<nil> text a\\}} &&} {{{<nil> identifier demo2} = {<nil> number 2}} &&}]",
        },
        .{
            \\(demo1 = 'a\\' && demo2 = 2)
            ,
            "[{[{{{<nil> identifier demo1} = {<nil> text a\\}} &&} {{{<nil> identifier demo2} = {<nil> number 2}} &&}] &&}]",
        },
        .{
            \\demo1 = 'a\\\\' && demo2 = 2
            ,
            "[{{{<nil> identifier demo1} = {<nil> text a\\\\}} &&} {{{<nil> identifier demo2} = {<nil> number 2}} &&}]",
        },
        .{
            \\(demo1 = 'a\\\\' && demo2 = 2)
            ,
            "[{[{{{<nil> identifier demo1} = {<nil> text a\\\\}} &&} {{{<nil> identifier demo2} = {<nil> number 2}} &&}] &&}]",
        },
        // comments
        .{ "test = 123 // demo (1, 2, 3, '')", "[{{{<nil> identifier test} = {<nil> number 123}} &&}]" },
        .{ "// demo (1, 2, 3, '')\ntest = 123", "[{{{<nil> identifier test} = {<nil> number 123}} &&}]" },
        .{ "test = // demo\n123", "[{{{<nil> identifier test} = {<nil> number 123}} &&}]" },
        .{ "\n\t\t\ta = 123 &&\n\t\t\t// demo\n\t\t\tb = 456\n\t\t", "[{{{<nil> identifier a} = {<nil> number 123}} &&} {{{<nil> identifier b} = {<nil> number 456}} &&}]" },
        // functions
        .{ "test() = 12", "[{{{[] function test} = {<nil> number 12}} &&}]" },
        .{ "(a.b.c(1) = d.e.f(2)) || 1=2", "[{[{{{[{<nil> number 1}] function a.b.c} = {[{<nil> number 2}] function d.e.f}} &&}] &&} {{{<nil> number 1} = {<nil> number 2}} ||}]" },
        // simple expressions and sign operators
        .{ "1=12", "[{{{<nil> number 1} = {<nil> number 12}} &&}]" },
        .{ "   1    =    12    ", "[{{{<nil> number 1} = {<nil> number 12}} &&}]" },
        .{ "\"demo\" != test", "[{{{<nil> text demo} != {<nil> identifier test}} &&}]" },
        .{ "a~1", "[{{{<nil> identifier a} ~ {<nil> number 1}} &&}]" },
        .{ "a !~ 1", "[{{{<nil> identifier a} !~ {<nil> number 1}} &&}]" },
        .{ "test>12", "[{{{<nil> identifier test} > {<nil> number 12}} &&}]" },
        .{ "test > 12", "[{{{<nil> identifier test} > {<nil> number 12}} &&}]" },
        .{ "test >=\"test\"", "[{{{<nil> identifier test} >= {<nil> text test}} &&}]" },
        .{ "test<@demo.test2", "[{{{<nil> identifier test} < {<nil> identifier @demo.test2}} &&}]" },
        .{ "1<=\"test\"", "[{{{<nil> number 1} <= {<nil> text test}} &&}]" },
        .{ "1<=\"te'st\"", "[{{{<nil> number 1} <= {<nil> text te'st}} &&}]" },
        // valid parenthesis
        .{ "(a=1)", "[{[" ++ a1 ++ "] &&}]" },
        .{ "(a=\"test(\")", "[{[{{{<nil> identifier a} = {<nil> text test(}} &&}] &&}]" },
        .{ "(a=\"test)\")", "[{[{{{<nil> identifier a} = {<nil> text test)}} &&}] &&}]" },
        .{ "((a=1))", "[{[{[" ++ a1 ++ "] &&}] &&}]" },
        .{ "a=1 || 2!=3", "[" ++ a1 ++ " {{{<nil> number 2} != {<nil> number 3}} ||}]" },
        .{ "a=1 && 2!=3", "[" ++ a1 ++ " {{{<nil> number 2} != {<nil> number 3}} &&}]" },
        .{ "a=1 && 2!=3 || \"b\"=a", "[" ++ a1 ++ " {{{<nil> number 2} != {<nil> number 3}} &&} {{{<nil> text b} = {<nil> identifier a}} ||}]" },
        .{ "(a=1 && 2!=3) || \"b\"=a", "[{[" ++ a1 ++ " {{{<nil> number 2} != {<nil> number 3}} &&}] &&} {{{<nil> text b} = {<nil> identifier a}} ||}]" },
        .{ "((a=1 || a=2) && (c=1))", "[{[{[" ++ a1 ++ " {{{<nil> identifier a} = {<nil> number 2}} ||}] &&} {[{{{<nil> identifier c} = {<nil> number 1}} &&}] &&}] &&}]" },
        // https://github.com/pocketbase/pocketbase/issues/5017
        .{ "(a='\"')", "[{[{{{<nil> identifier a} = {<nil> text \"}} &&}] &&}]" },
        .{
            \\(a='\'')
            ,
            "[{[{{{<nil> identifier a} = {<nil> text '}} &&}] &&}]",
        },
        .{ "(a=\"'\")", "[{[{{{<nil> identifier a} = {<nil> text '}} &&}] &&}]" },
        .{
            \\(a="\"")
            ,
            "[{[{{{<nil> identifier a} = {<nil> text \"}} &&}] &&}]",
        },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    for (errors) |input| {
        errdefer std.debug.print("input: {s}\n", .{input});
        try testing.expectError(error.InvalidQuery, parse(a, input, &diagnostic));
    }
    for (valid) |scenario| {
        errdefer std.debug.print("input: {s}\n", .{scenario[0]});
        var p: Print = .{ .arena = a };
        try p.groups(try parse(a, scenario[0], &diagnostic));
        try testing.expectEqualStrings(scenario[1], p.out.items);
    }
}

test "error texts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    const cases = [_]struct { Bytes, Bytes }{
        .{ "", "empty filter expression" },
        .{ "a =", "invalid or incomplete filter expression" },
        .{ "> 1", "expected left operand (identifier, function, text or number), got \">\" (sign)" },
        .{ "a b", "expected a sign operator, got \"b\" (identifier)" },
        .{ "a = &&", "expected right operand (identifier, function text or number), got \"&&\" (join)" },
        .{ "a = 1 b", "expected && or ||, got \"b\" (identifier)" },
        .{ "a % 1", "unexpected character '%'" },
        .{ "a = 'x", "invalid quoted text \"'x\"" },
        .{ "a = x(b:)", "invalid identifier argument \"b:\" in function \"x\": invalid identifier \"b:\"" },
        .{ "a = x(1", "invalid or incomplete function \"x\" (expected ')')" },
        .{ "(a = 1", "invalid formatted group - missing 1 closing bracket(s)" },
        .{ "a = /x", "invalid comment" },
    };
    for (cases) |case| {
        try testing.expectError(error.InvalidQuery, parse(a, case[0], &diagnostic));
        try testing.expectEqualStrings(case[1], diagnostic.message);
    }
    try testing.expectEqualStrings("\"a\\n\\x00\\u2028é\\\"\\xff\"", try quote(a, "a\n\x00\u{2028}é\"\xff"));
}

test "nesting limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: Diagnostic = .{};
    for ([_]usize{ max_group_depth, max_group_depth + 1 }) |depth| {
        const input = try a.alloc(u8, depth * 2 + 3);
        @memset(input[0..depth], '(');
        input[depth..][0..3].* = "1=1".*;
        @memset(input[depth + 3 ..], ')');
        if (depth == max_group_depth) {
            _ = try parse(a, input, &diagnostic);
        } else {
            try testing.expectError(error.InvalidQuery, parse(a, input, &diagnostic));
            try testing.expectEqualStrings("max nested groups reached (max: 100)", diagnostic.message);
        }
    }
}
