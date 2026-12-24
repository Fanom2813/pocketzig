// Partial port of: regexp/syntax/parse.go (missing: canonical simplification of the tree and the flag API)
// Copyright The Go Authors. BSD license in tables.zig.
const std = @import("std");
const tables = @import("tables.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const infinity = 1001;
pub const Error = error{ OutOfMemory, InvalidCharClass, InvalidCharRange, InvalidEscape, InvalidNamedCapture, InvalidPerlOp, InvalidRepeatOp, InvalidRepeatSize, InvalidUtf8, MissingBracket, MissingParen, MissingRepeatArgument, TrailingBackslash, UnexpectedParen, NestingDepth, Large };
pub const Diagnostic = struct {
    code: Error,
    expr: Bytes,

    pub fn description(d: Diagnostic) Bytes {
        return switch (d.code) {
            error.InvalidCharClass => "invalid character class",
            error.InvalidCharRange => "invalid character class range",
            error.InvalidEscape => "invalid escape sequence",
            error.InvalidNamedCapture => "invalid named capture",
            error.InvalidPerlOp => "invalid or unsupported Perl syntax",
            error.InvalidRepeatOp => "invalid nested repetition operator",
            error.InvalidRepeatSize => "invalid repeat count",
            error.InvalidUtf8 => "invalid UTF-8",
            error.MissingBracket => "missing closing ]",
            error.MissingParen => "missing closing )",
            error.MissingRepeatArgument => "missing argument to repetition operator",
            error.TrailingBackslash => "trailing backslash at end of expression",
            error.UnexpectedParen => "unexpected )",
            error.NestingDepth => "expression nests too deeply",
            error.Large => "expression too large",
            error.OutOfMemory => "out of memory",
        };
    }
    /// Caller owns the formatted message.
    pub fn message(d: Diagnostic, allocator: Allocator) Allocator.Error![]u8 {
        return allocator.print("error parsing regexp: {s}: \x60{s}\x60", .{ d.description(), d.expr });
    }
};
pub fn word(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}
pub fn replacementWord(c: u32) bool {
    if (c < 128) return word(@intCast(c));
    return (Part{ .ranges = &tables.t_L }).has(c) or (Part{ .ranges = &tables.t_Nd }).has(c);
}
pub const Rune = struct { c: u32 = 0xfffd, size: usize = 1 };
pub fn decode(input_bytes: Bytes) Rune {
    if (input_bytes.len == 0) return .{ .size = 0 };
    if (input_bytes[0] < 128) return .{ .c = input_bytes[0] };
    const n = std.unicode.utf8ByteSequenceLength(input_bytes[0]) catch return .{};
    if (n > input_bytes.len) return .{};
    return .{ .c = std.unicode.utf8Decode(input_bytes[0..n]) catch return .{}, .size = n };
}
pub fn fold(c: u32) u32 {
    var remaining: []const [2]u32 = &tables.folds;
    while (remaining.len != 0) {
        const i = remaining.len / 2;
        if (remaining[i][0] == c) return remaining[i][1];
        remaining = if (remaining[i][0] > c) remaining[0..i] else remaining[i + 1 ..];
    }
    return c;
}
pub const Part = struct {
    lo: u32 = 0,
    hi: u32 = 0,
    ranges: ?[]const tables.Range = null,
    neg: bool = false,

    fn has(part: Part, c: u32) bool {
        var remaining = part.ranges orelse return c >= part.lo and c <= part.hi;
        while (remaining.len != 0) {
            const i = remaining.len / 2;
            const r = remaining[i];
            if (c >= r[0] and c <= r[1]) return (c - r[0]) % r[2] == 0;
            remaining = if (c < r[0]) remaining[0..i] else remaining[i + 1 ..];
        }
        return false;
    }
};
pub const Node = struct {
    op: enum { literal, class, dot, assertion, concat, alternate, capture, repeat },
    c: u32 = 0,
    parts: []const Part = &.{},
    neg: bool = false,
    insensitive: bool = false,
    children: []const Node = &.{},
    index: usize = 0,
    min: usize = 0,
    max: usize = 0,
    lazy: bool = false,

    pub fn matches(n: Node, c: u32) bool {
        if (n.op == .dot) return n.neg or c != '\n';
        if (n.op == .literal) return contains(.{ .lo = n.c, .hi = n.c }, c, n.insensitive);
        for (n.parts) |part| if (contains(part, c, n.insensitive) != part.neg) return !n.neg;
        return n.neg;
    }
    fn contains(part: Part, c: u32, insensitive: bool) bool {
        var x = c;
        for (0..4) |_| {
            if (part.has(x)) return true;
            if (!insensitive) break;
            x = fold(x);
            if (x == c) break;
        }
        return false;
    }
};
const Flags = struct { insensitive: bool = false, multiline: bool = false, dot_newline: bool = false, ungreedy: bool = false };
pub const Parser = struct {
    allocator: Allocator,
    input_bytes: Bytes,
    flags: Flags = .{},
    names: std.ArrayList(Bytes) = .empty,
    posix: bool = false,
    token: usize = 0,
    part_start: usize = 0,
    previous: usize = 0,
    minimum_bytes: usize = 0,
    rune_budget: usize = 128 * 1024 * 1024 / 4,
    /// Where the text of an InvalidUtf8 error starts and ends, counted from the end of the pattern.
    bad_from: usize = 0,
    bad_to: usize = 0,

    /// pattern is the original byte slice passed to this parser.
    pub fn diagnostic(parser: *const Parser, pattern: Bytes, code: Error) Diagnostic {
        const end = pattern.len - parser.input_bytes.len;
        const start = pattern.len - parser.token;
        const fragment = switch (code) {
            error.TrailingBackslash => "",
            error.InvalidRepeatOp => pattern[pattern.len - parser.previous .. end],
            error.MissingBracket => pattern[start..],
            error.MissingRepeatArgument, error.InvalidRepeatSize => pattern[start..end],
            error.InvalidPerlOp, error.InvalidNamedCapture => pattern[start..end],
            error.InvalidUtf8 => pattern[pattern.len - parser.bad_from .. pattern.len - parser.bad_to],
            error.InvalidCharRange, error.InvalidEscape => pattern[pattern.len - parser.part_start .. end],
            else => pattern,
        };
        return .{ .code = code, .expr = fragment };
    }

    pub fn parse(parser: *Parser) Error!Node {
        try parser.names.append(parser.allocator, "");
        const n = try parser.expr();
        if (parser.input_bytes.len != 0) return error.UnexpectedParen;
        parser.minimum_bytes = try checkLimits(parser.allocator, &n);
        return n;
    }
    fn take(parser: *Parser, input_bytes: Bytes) bool {
        if (!std.mem.startsWith(u8, parser.input_bytes, input_bytes)) return false;
        parser.input_bytes = parser.input_bytes[input_bytes.len..];
        return true;
    }
    /// The next rune, U+FFFD at the end. Like Go, bad UTF-8 is an error only when the parser gets to it.
    fn rune(parser: *Parser) Error!u32 {
        const r = decode(parser.input_bytes);
        if (r.c == 0xfffd and r.size == 1) try parser.checkUtf8(parser.input_bytes);
        parser.input_bytes = parser.input_bytes[r.size..];
        return r.c;
    }
    /// text is a part of input_bytes. The message shows it from the first bad byte.
    fn checkUtf8(parser: *Parser, text: Bytes) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const r = decode(text[i..]);
            if (r.c == 0xfffd and r.size == 1) {
                const skipped = @intFromPtr(text.ptr) - @intFromPtr(parser.input_bytes.ptr);
                parser.bad_from = parser.input_bytes.len - skipped - i;
                parser.bad_to = parser.input_bytes.len - skipped - text.len;
                return error.InvalidUtf8;
            }
            i += r.size;
        }
    }
    const Group = struct {
        branches: std.ArrayList(Node),
        seq: std.ArrayList(Node),
        flags: Flags,
        capture: usize,
    };
    fn expr(parser: *Parser) Error!Node {
        var stack: std.ArrayList(Group) = .empty;
        var branches: std.ArrayList(Node) = .empty;
        var seq: std.ArrayList(Node) = .empty;
        var quoted = false;
        var repeated = false;
        var chain: usize = 0;
        while (true) {
            if (parser.input_bytes.len == 0 or (!quoted and (parser.input_bytes[0] == ')' or parser.input_bytes[0] == '|'))) {
                try branches.append(parser.allocator, if (seq.items.len == 1) seq.items[0] else .{ .op = .concat, .children = seq.items });
                seq = .empty;
                chain = 0;
                repeated = false;
                if (parser.take("|")) continue;
                const child: Node = if (branches.items.len == 1) branches.items[0] else .{ .op = .alternate, .children = branches.items };
                const group = stack.pop() orelse return child;
                if (!parser.take(")")) return error.MissingParen;
                parser.flags = group.flags;
                seq = group.seq;
                branches = group.branches;
                try seq.append(parser.allocator, if (group.capture != 0) .{ .op = .capture, .index = group.capture, .children = try parser.allocator.dupe(Node, &.{child}) } else child);
                continue;
            }
            if (quoted) {
                if (parser.take("\\E")) {
                    quoted = false;
                    continue;
                }
                const literal_end = std.mem.find(u8, parser.input_bytes, "\\E") orelse parser.input_bytes.len;
                try parser.checkUtf8(parser.input_bytes[0..literal_end]);
                try seq.append(parser.allocator, .{ .op = .literal, .c = try parser.rune(), .insensitive = parser.flags.insensitive });
                repeated = false;
                chain = 0;
                continue;
            }
            parser.token = parser.input_bytes.len;
            if (try parser.quantifier()) |q| {
                if (repeated and !parser.posix) return error.InvalidRepeatOp;
                parser.previous = parser.token;
                const child = seq.pop() orelse return error.MissingRepeatArgument;
                chain += 1;
                if (chain >= 1000) return error.NestingDepth;
                var n = q;
                n.children = try parser.allocator.dupe(Node, &.{child});
                try seq.append(parser.allocator, n);
                repeated = true;
                continue;
            }
            repeated = false;
            if (!parser.posix and parser.take("\\Q")) {
                quoted = true;
                continue;
            }
            if (parser.take("(")) {
                const saved = parser.flags;
                var cap = true;
                var name: Bytes = "";
                if (!parser.posix and parser.take("?")) {
                    const prefix: usize = if (parser.input_bytes.len > 2 and std.mem.startsWith(u8, parser.input_bytes, "P<"))
                        2
                    else if (parser.input_bytes.len > 1 and parser.input_bytes[0] == '<')
                        1
                    else
                        0;
                    if (prefix != 0) {
                        name = try parser.captureName(prefix);
                    } else if (try parser.groupFlags()) {
                        cap = false;
                    } else continue;
                }
                const id = parser.names.items.len;
                if (cap) try parser.names.append(parser.allocator, name);
                if (stack.items.len >= 1000) return error.NestingDepth;
                try stack.append(parser.allocator, .{ .branches = branches, .seq = seq, .flags = saved, .capture = if (cap) id else 0 });
                seq = .empty;
                branches = .empty;
            } else try seq.append(parser.allocator, try parser.atom());
            chain = 0;
        }
    }
    /// The name of (?P<name> or (?<name>, with input_bytes at the P or <.
    fn captureName(parser: *Parser, prefix: usize) Error!Bytes {
        const end = std.mem.findScalar(u8, parser.input_bytes, '>') orelse {
            try parser.checkUtf8(parser.input_bytes);
            parser.input_bytes = parser.input_bytes[parser.input_bytes.len..];
            return error.InvalidNamedCapture;
        };
        const name = parser.input_bytes[prefix..end];
        try parser.checkUtf8(name);
        parser.input_bytes = parser.input_bytes[end + 1 ..];
        if (name.len == 0) return error.InvalidNamedCapture;
        for (name) |c| if (!word(c)) return error.InvalidNamedCapture;
        return name;
    }
    /// The flags after (?. True when a group follows, false when they hold for the rest of this one.
    fn groupFlags(parser: *Parser) Error!bool {
        var on = true;
        var seen = false;
        while (parser.input_bytes.len != 0) {
            const c = try parser.rune();
            switch (c) {
                'i' => parser.flags.insensitive = on,
                's' => parser.flags.dot_newline = on,
                'm' => parser.flags.multiline = on,
                'U' => parser.flags.ungreedy = on,
                '-' => {
                    if (!on) break;
                    on = false;
                    seen = false;
                    continue;
                },
                ':', ')' => {
                    if (!on and !seen) break;
                    return c == ':';
                },
                else => break,
            }
            seen = true;
        }
        return error.InvalidPerlOp;
    }
    fn number(parser: *Parser) ?usize {
        var i: usize = 0;
        while (i < parser.input_bytes.len and std.ascii.isDigit(parser.input_bytes[i])) i += 1;
        if (i == 0 or (i > 1 and parser.input_bytes[0] == '0')) return null;
        const v = std.fmt.parseInt(usize, parser.input_bytes[0..i], 10) catch (infinity + 1);
        parser.input_bytes = parser.input_bytes[i..];
        return v;
    }
    fn quantifier(parser: *Parser) Error!?Node {
        var n = Node{ .op = .repeat, .max = infinity };
        const saved = parser.input_bytes;
        if (parser.take("{")) {
            const low = parser.number();
            const comma = parser.take(",");
            const high = if (comma) parser.number() else low;
            if (low == null or !parser.take("}")) {
                parser.input_bytes = saved;
                return null;
            }
            n.min = low.?; // Checked above.
            n.max = high orelse infinity;
            if (n.min > 1000 or (high orelse 0) > 1000 or n.min > n.max) return error.InvalidRepeatSize;
        } else if (parser.take("+")) n.min = 1 else if (parser.take("?")) n.max = 1 else if (!parser.take("*")) return null;
        n.lazy = parser.flags.ungreedy != (!parser.posix and parser.take("?"));
        return n;
    }
    fn atom(parser: *Parser) Error!Node {
        if (parser.take(".")) return .{ .op = .dot, .neg = parser.flags.dot_newline };
        if (parser.take("^")) return .{ .op = .assertion, .c = if (parser.flags.multiline) '^' else 'A' };
        if (parser.take("$")) return .{ .op = .assertion, .c = if (parser.flags.multiline) '$' else 'z' };
        if (!parser.posix and parser.input_bytes.len >= 2 and parser.input_bytes[0] == '\\' and std.mem.findScalar(u8, "AbBz", parser.input_bytes[1]) != null) {
            parser.input_bytes = parser.input_bytes[1..];
            return .{ .op = .assertion, .c = try parser.rune() };
        }
        var parts: std.ArrayList(Part) = .empty;
        const bracket = parser.take("[");
        const neg = bracket and parser.take("^");
        while (true) {
            if (bracket and parts.items.len != 0 and parser.take("]")) break;
            if (parser.input_bytes.len == 0) return error.MissingBracket;
            if (parser.posix and parts.items.len != 0 and parser.input_bytes[0] == '-' and parser.input_bytes.len > 1 and parser.input_bytes[1] != ']') return error.InvalidCharRange;
            parser.part_start = parser.input_bytes.len;
            var item = try parser.part(bracket);
            if (bracket and item.ranges == null and parser.input_bytes.len >= 2 and parser.input_bytes[0] == '-' and parser.input_bytes[1] != ']') {
                const first = parser.part_start;
                parser.input_bytes = parser.input_bytes[1..];
                parser.part_start = parser.input_bytes.len;
                item.hi = if (parser.take("\\")) try parser.escape() else try parser.rune();
                if (item.hi < item.lo) {
                    parser.part_start = first;
                    return error.InvalidCharRange;
                }
            }
            if (!bracket and item.ranges == null) return .{ .op = .literal, .c = item.lo, .insensitive = parser.flags.insensitive };
            if (item.ranges) |rs| {
                for (rs) |r| {
                    const cost = if (r[2] == 1) @as(usize, 2) else 2 * ((r[1] - r[0]) / r[2] + 1);
                    if (cost > parser.rune_budget) return error.Large;
                    parser.rune_budget -= cost;
                }
            }
            try parts.append(parser.allocator, item);
            if (!bracket) break;
        }
        if (neg and parser.posix) try parts.append(parser.allocator, .{ .lo = 10, .hi = 10 });
        return .{ .op = .class, .parts = parts.items, .neg = neg, .insensitive = parser.flags.insensitive };
    }
    fn part(parser: *Parser, bracket: bool) Error!Part {
        if (bracket and std.mem.startsWith(u8, parser.input_bytes, "[:")) {
            if (std.mem.find(u8, parser.input_bytes[2..], ":]")) |end| {
                const name = parser.input_bytes[2 .. 2 + end];
                parser.input_bytes = parser.input_bytes[4 + end ..];
                const neg = std.mem.startsWith(u8, name, "^");
                for (tables.ascii[3..]) |entry| {
                    if (std.mem.eql(u8, name[@intFromBool(neg)..], entry.name[2 .. entry.name.len - 2])) return .{ .ranges = entry.ranges, .neg = neg };
                }
                return error.InvalidCharRange;
            }
        }
        if (!parser.take("\\")) {
            const c = try parser.rune();
            return .{ .lo = c, .hi = c };
        }
        const escaped: u8 = if (parser.input_bytes.len == 0) 0 else parser.input_bytes[0];
        if (!parser.posix and (escaped == 'p' or escaped == 'P')) {
            parser.input_bytes = parser.input_bytes[1..];
            var neg = escaped == 'P';
            var name: Bytes = undefined;
            if (parser.take("{")) {
                neg = neg != parser.take("^");
                const end = std.mem.findScalar(u8, parser.input_bytes, '}') orelse {
                    try parser.checkUtf8(parser.input_bytes);
                    parser.input_bytes = parser.input_bytes[parser.input_bytes.len..];
                    return error.InvalidCharRange;
                };
                name = parser.input_bytes[0..end];
                try parser.checkUtf8(name);
                parser.input_bytes = parser.input_bytes[end + 1 ..];
            } else {
                if (parser.input_bytes.len == 0) return error.InvalidCharRange;
                const letter = parser.input_bytes;
                _ = try parser.rune();
                name = letter[0 .. letter.len - parser.input_bytes.len];
            }
            var buf: [64]u8 = undefined;
            var i: usize = 0;
            for (name) |b| {
                if (b == '-' or b == '_' or b == ' ') continue;
                if (i == buf.len) return error.InvalidCharRange;
                buf[i] = std.ascii.toLower(b);
                i += 1;
            }
            name = buf[0..i];
            if (std.mem.eql(u8, name, "ascii")) return .{ .ranges = &.{.{ 0, 127, 1 }}, .neg = neg };
            if (std.mem.eql(u8, name, "any")) return .{ .ranges = &.{.{ 0, 0x10ffff, 1 }}, .neg = neg };
            if (std.mem.eql(u8, name, "assigned")) {
                name = "cn";
                neg = !neg;
            }
            for (&tables.classes) |entry| if (std.mem.eql(u8, name, entry.name)) return .{ .ranges = entry.ranges, .neg = neg };
            return error.InvalidCharRange;
        }
        if (!parser.posix) {
            const lower = std.ascii.toLower(escaped);
            for (tables.ascii[0..3]) |entry| if (lower == entry.name[1]) {
                parser.input_bytes = parser.input_bytes[1..];
                return .{ .ranges = entry.ranges, .neg = lower != escaped };
            };
        }
        const v = try parser.escape();
        return .{ .lo = v, .hi = v };
    }
    /// Go's parseEscape, with the backslash consumed. It reads as far as Go does, which its messages show.
    fn escape(parser: *Parser) Error!u32 {
        if (parser.input_bytes.len == 0) return error.TrailingBackslash;
        const c = try parser.rune();
        return switch (c) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            'a' => 7,
            'f' => 12,
            'x' => parser.hexEscape(),
            '0' => parser.octalEscape(0),
            // A single digit would be a backreference.
            '1'...'7' => if (parser.octalNext()) parser.octalEscape(c - '0') else error.InvalidEscape,
            else => if (c < 128 and !std.ascii.isAlphanumeric(@intCast(c))) c else error.InvalidEscape,
        };
    }
    fn octalNext(parser: *const Parser) bool {
        return parser.input_bytes.len != 0 and parser.input_bytes[0] >= '0' and parser.input_bytes[0] <= '7';
    }
    fn octalEscape(parser: *Parser, first: u32) u32 {
        var x = first;
        for (0..2) |_| {
            if (!parser.octalNext()) break;
            x = x * 8 + parser.input_bytes[0] - '0';
            parser.input_bytes = parser.input_bytes[1..];
        }
        return x;
    }
    fn hexDigit(c: u32) ?u32 {
        return std.fmt.charToDigit(std.math.cast(u8, c) orelse return null, 16) catch null;
    }
    fn hexEscape(parser: *Parser) Error!u32 {
        if (parser.input_bytes.len == 0) return error.InvalidEscape;
        var c = try parser.rune();
        if (c != '{') {
            const high = hexDigit(c);
            const low = hexDigit(try parser.rune());
            return (high orelse return error.InvalidEscape) * 16 + (low orelse return error.InvalidEscape);
        }
        var x: u32 = 0;
        var digits = false;
        while (parser.input_bytes.len != 0) {
            c = try parser.rune();
            if (c == '}') return if (digits) x else error.InvalidEscape;
            x = x * 16 + (hexDigit(c) orelse break);
            if (x > 0x10ffff) break;
            digits = true;
        }
        return error.InvalidEscape;
    }
};

test "Go parseTests Unicode classes and negation" {
    const positive = [_]Bytes{ "\\p{Braille}", "\\P{^Braille}", "[\\p{Braille}]", "[\\P{^Braille}]" };
    const negative = [_]Bytes{ "\\P{Braille}", "\\p{^Braille}", "[\\P{Braille}]", "[\\p{^Braille}]" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const Bytes{ &positive, &negative }, 0..) |patterns, sign| {
        for (patterns) |pattern| {
            var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern };
            const n = try parser.parse();
            for (0..0x110000) |r| {
                const braille = r >= 0x2800 and r <= 0x28ff;
                try std.testing.expect(n.matches(@intCast(r)) == (braille != (sign == 1)));
            }
        }
    }
}
test "Go parseTests folded ASCII" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = Parser{ .allocator = arena.allocator(), .input_bytes = "(?i)\\p{ascii}" };
    const n = try parser.parse();
    for (0..0x110000) |r| try std.testing.expect(n.matches(@intCast(r)) == (r < 128 or r == 0x17f or r == 0x212a));
}

// Go counts instructions before expansion, including children of zero repeats.
fn checkLimits(allocator: Allocator, root: *const Node) Error!usize {
    const Frame = struct { node: *const Node, next: usize = 0, size: usize = 0, factor: usize = 1, minimum: usize = 0 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node = root });
    while (stack.items.len > 0) {
        if (stack.items.len > 1000) return error.NestingDepth;
        const frame = &stack.items[stack.items.len - 1];
        const node = frame.node;
        if (frame.next < node.children.len) {
            var factor = frame.factor;
            if (node.op == .repeat) {
                factor *= @max(1, if (node.max == infinity) node.min else node.max);
                if (factor > 1000) return error.InvalidRepeatSize;
            }
            const child = &node.children[frame.next];
            frame.next += 1;
            try stack.append(allocator, .{ .node = child, .factor = factor });
            continue;
        }
        const sub = frame.size;
        const size = @max(1, switch (node.op) {
            .capture => sub + 2,
            .concat => sub,
            .alternate => sub + node.children.len - 1,
            .repeat => if (node.max != infinity) node.max * sub + node.max - node.min else if (node.min == 0) sub + 2 else 1 + node.min * sub,
            else => @as(usize, 1),
        });
        if (size > 128 * 1024 * 1024 / 40) return error.Large;
        const minimum: usize = switch (node.op) {
            // The parser gives no rune above 0x10ffff.
            .literal => if (node.insensitive or node.c == 0xfffd) 1 else std.unicode.utf8CodepointSequenceLength(@intCast(node.c)) catch 1,
            .class, .dot => 1,
            .repeat => frame.minimum * node.min,
            else => frame.minimum,
        };
        _ = stack.pop();
        if (stack.items.len == 0) return minimum;
        const parent = &stack.items[stack.items.len - 1];
        parent.size += size;
        parent.minimum = if (parent.node.op != .alternate) parent.minimum + minimum else if (parent.next == 1) minimum else @min(parent.minimum, minimum);
    }
    return 0;
}

test "Go TestParseSimple" {
    const patterns = [_]Bytes{
        "a",
        "a.",
        "a.b",
        "ab",
        "a.b.c",
        "abc",
        "a|^",
        "a|b",
        "(a)",
        "(a)|b",
        "a*",
        "a+",
        "a?",
        "a{2}",
        "a{2,3}",
        "a{2,}",
        "a*?",
        "a+?",
        "a??",
        "a{2}?",
        "a{2,3}?",
        "a{2,}?",
        "x{1001",
        "x{9876543210",
        "x{9876543210,",
        "x{2,1",
        "x{1,9876543210",
        "",
        "|",
        "|x|",
        ".",
        "^",
        "$",
        "\\|",
        "\\(",
        "\\)",
        "\\*",
        "\\+",
        "\\?",
        "{",
        "}",
        "\\.",
        "\\^",
        "\\$",
        "\\\\",
        "[ace]",
        "[abc]",
        "[a-z]",
        "[a]",
        "\\-",
        "-",
        "\\_",
        "abc",
        "abc|def",
        "abc|def|ghi",
        "[[:lower:]]",
        "[a-z]",
        "[^[:lower:]]",
        "[[:^lower:]]",
        "(?i)[[:lower:]]",
        "(?i)[a-z]",
        "(?i)[^[:lower:]]",
        "(?i)[[:^lower:]]",
        "\\d",
        "\\D",
        "\\s",
        "\\S",
        "\\w",
        "\\W",
        "(?i)\\w",
        "(?i)\\W",
        "[^\\\\]",
        "\\p{Braille}",
        "\\P{Braille}",
        "\\p{^Braille}",
        "\\P{^Braille}",
        "\\pZ",
        "[\\p{Braille}]",
        "[\\P{Braille}]",
        "[\\p{^Braille}]",
        "[\\P{^Braille}]",
        "[\\pZ]",
        "\\p{Lu}",
        "\\p{Uppercase_Letter}",
        "\\p{upper case-let ter}",
        "\\p{__upper case-let ter}",
        "\\p{Canadian_Aboriginal}",
        "[\\p{Lu}]",
        "(?i)[\\p{Lu}]",
        "\\p{Any}",
        "\\p{^Any}",
        "(?i)\\p{ascii}",
        "\\p{Assigned}",
        "\\p{^Assigned}",
        "[\\012-\\234]\\141",
        "[\\x{41}-\\x7a]\\x61",
        "a{,2}",
        "\\.\\^\\$\\\\",
        "[a-zABC]",
        "[^a]",
        "[α-ε☺]",
        "a*{",
        "(?:ab)*",
        "(ab)*",
        "ab|cd",
        "a(b|c)d",
        "(?:a)",
        "(?:ab)(?:cd)",
        "(?:a+b+)(?:c+d+)",
        "(?:a+|b+)|(?:c+|d+)",
        "(?:a|b)|(?:c|d)",
        "a|.",
        ".|a",
        "(?:[abc]|A|Z|hello|world)",
        "(?:[abc]|A|Z)",
        "\\Q+|*?{[\\E",
        "\\Q+\\E+",
        "\\Qab\\E+",
        "\\Q\\\\E",
        "\\Q\\\\\\E",
        "(?m)^",
        "(?m)$",
        "(?-m)^",
        "(?-m)$",
        "(?m)\\A",
        "(?m)\\z",
        "(?-m)\\A",
        "(?-m)\\z",
        "(?P<name>a)",
        "(?<name>a)",
        "[Aa]",
        "[\\x{100}\\x{101}]",
        "[Δδ]",
        "abcde",
        "[Aa][Bb]cd",
        "abc|abd|aef|bcx|bcy",
        "ax+y|ax+z|ay+w",
        "(?:.)",
        "(?:x|(?:xa))",
        "(?:.|(?:.a))",
        "(?:A(?:A|a))",
        "(?:A|a)",
        "A|(?:A|a)",
        "(?s).",
        "(?-s).",
        "(?:(?:^).)",
        "(?-s)(?:(?:^).)",
        "[\\s\\S]a",
        "abc|abd",
        "a(?:b)c|abd",
        "abc|abd|aef|bcx|bcy",
        "abc|x|abd",
        "(?i)abc|ABD",
        "[ab]c|[ab]d",
        ".c|.d",
        "x{2}|x{2}[0-9]",
        "x{2}y|x{2}[0-9]y",
        "a.*?c|a.*?b",
        "((((((((((x{2}){2}){2}){2}){2}){2}){2}){2}){2}))",
        "((((((((((x{1}){2}){2}){2}){2}){2}){2}){2}){2}){2})",
    };
    for (patterns) |pattern| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .flags = .{ .dot_newline = true, .multiline = true } };
        _ = try parser.parse();
    }
}

test "Go TestParseFoldCase" {
    const patterns = [_]Bytes{
        "AbCdE",
        "[Aa]",
        "a",
        "A[F-g]",
        "[[:upper:]]",
        "[[:lower:]]",
    };
    for (patterns) |pattern| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .flags = .{ .insensitive = true } };
        _ = try parser.parse();
    }
}
test "Go TestParseInvalidRegexps dialects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Bytes{
        "[a-b-c]",
        "\\Qabc\\E",
        "\\Q*+?{[\\E",
        "\\Q\\\\E",
        "\\Q\\\\\\E",
        "\\Q\\\\\\\\E",
        "\\Q\\\\\\\\\\E",
        "(?:a)",
        "(?P<name>a)",
    }) |pattern| {
        var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .posix = false };
        _ = try parser.parse();
        var other = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .posix = !parser.posix };
        if (other.parse()) |_| return error.ExpectedInvalidPattern else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }
    for ([_]Bytes{
        "a++",
        "a**",
        "a?*",
        "a+*",
        "a{1}*",
        ".{1}{2}.{3}",
    }) |pattern| {
        var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .posix = true };
        _ = try parser.parse();
        var other = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .posix = !parser.posix };
        if (other.parse()) |_| return error.ExpectedInvalidPattern else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }
}

test "Go TestParseMatchNL and TestParseNoMatchNL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |newline| {
        for ([_]Bytes{ ".", "\n", "[^a]", "[a\\n]" }, [_]bool{ newline, true, newline, true }) |pattern, expected| {
            var parser = Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .flags = .{ .dot_newline = newline }, .posix = !newline };
            const node = try parser.parse();
            try std.testing.expect(node.matches('\n') == expected);
        }
    }
}

test "Go TestParseInvalidRegexps size and height" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, usize, Bytes, usize, Bytes, ?Error }{
        .{ "(", 999, ")", 999, "", null },
        .{ "(?:", 999, ")*", 999, "", null },
        .{ "(", 1, "|", 12345, ")", null },
        .{ "(", 1000, ")", 1000, "", error.NestingDepth },
        .{ "(?:", 1000, ")*", 1000, "", error.NestingDepth },
        .{ "(", 1, "(xx?)", 1000, "){1000}", error.Large },
        .{ "", 0, "(xx?){1000}", 1000, "", error.Large },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var pattern: std.ArrayList(u8) = .empty;
        for (0..case[1]) |_| try pattern.appendSlice(scratch, case[0]);
        for (0..case[3]) |_| try pattern.appendSlice(scratch, case[2]);
        try pattern.appendSlice(scratch, case[4]);
        var parser = Parser{ .allocator = scratch, .input_bytes = pattern.items };
        if (case[5]) |expected| {
            try std.testing.expectError(expected, parser.parse());
        } else _ = try parser.parse();
    }
}

test "Go parse errors show what Go had read" {
    const cases = [_]struct { Bytes, Bytes }{
        .{ "\\x{110000}", "invalid escape sequence: `\\x{110000`" },
        .{ "\\x{1g}", "invalid escape sequence: `\\x{1g`" },
        .{ "\\xg1", "invalid escape sequence: `\\xg1`" },
        .{ "[a-\\d]", "invalid escape sequence: `\\d`" },
        .{ "a(?z)", "invalid or unsupported Perl syntax: `(?z`" },
        .{ "(?i-)", "invalid or unsupported Perl syntax: `(?i-)`" },
        .{ "(?<a b>c)", "invalid named capture: `(?<a b>`" },
        .{ "(?<", "invalid or unsupported Perl syntax: `(?<`" },
        .{ "\\w\xff.", "invalid UTF-8: `\xff.`" },
        .{ "*\xff", "missing argument to repetition operator: `*`" },
        .{ "\\Qa\xffb\\Ec", "invalid UTF-8: `\xffb`" },
        .{ "(?P<a\xff>)", "invalid UTF-8: `\xff`" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for (cases) |case| {
        var parser = Parser{ .allocator = allocator, .input_bytes = case[0] };
        const failure = if (parser.parse()) |_| return error.ExpectedInvalidPattern else |err| err;
        const message = try parser.diagnostic(case[0], failure).message(allocator);
        try std.testing.expectEqualStrings(case[1], message["error parsing regexp: ".len..]);
    }
    var parser = Parser{ .allocator = allocator, .input_bytes = "(?)a" };
    _ = try parser.parse();
}
