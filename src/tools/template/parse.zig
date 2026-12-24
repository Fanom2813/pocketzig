// Partial port of: text/template/parse/lex.go, parse.go, node.go (missing: complex and imaginary numbers, comments are dropped, nesting is limited to `max_depth`)
const std = @import("std");
const unicode = @import("../text.zig");
const value = @import("value.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// Nested blocks and parentheses; the parser and the executor recurse, and fiber stacks are small.
pub const nesting_limit = 200;

pub const List = std.ArrayList(*Node);
pub const Pipe = struct {
    pos: u32,
    line: u32,
    is_assign: bool = false,
    decl: std.ArrayList(Bytes) = .empty,
    cmds: std.ArrayList(Command) = .empty,
};
pub const Command = struct { args: List = .empty };
pub const Branch = struct { pipe: *Pipe, list: *List, else_list: ?*List };
pub const TemplateCall = struct { name: Bytes, pipe: ?*Pipe };
pub const Number = struct {
    text: Bytes,
    int: ?i64 = null,
    uint: ?u64 = null,
    float: ?f64 = null,
};
pub const Node = struct {
    pos: u32,
    line: u32 = 0,
    data: Data,
};
pub const Data = union(enum) {
    text: Bytes,
    action: *Pipe,
    @"if": Branch,
    range: Branch,
    with: Branch,
    template: TemplateCall,
    @"break",
    @"continue",
    bool: bool,
    dot,
    nil,
    number: Number,
    string: struct { quoted: Bytes, text: Bytes },
    field: []const Bytes,
    variable: []const Bytes,
    identifier: Bytes,
    chain: struct { node: *Node, fields: []const Bytes },
    pipe: *Pipe,
    end,
    @"else",
};

pub const Tree = struct {
    name: Bytes,
    /// The name of the template that was parsed, and its text, for messages.
    parse_name: Bytes,
    text: Bytes,
    root: *List,
};

pub const Trees = std.StringArrayHashMapUnmanaged(*Tree);

/// A message of a parse, escape or execution error.
pub const Diagnostic = struct {
    message: Bytes = "",
};

/// Nothing but spaces.
pub fn isEmpty(list: *const List) bool {
    for (list.items) |node| switch (node.data) {
        .text => |text| if (std.mem.trim(u8, text, " \t\r\n").len > 0) return false,
        else => return false,
    };
    return true;
}

/// Deep copy of the nodes that the escaper may change.
pub fn copyList(arena: Allocator, list: *const List) Allocator.Error!*List {
    const result = try arena.create(List);
    result.* = try .initCapacity(arena, list.items.len);
    for (list.items) |node| {
        const copy = try arena.create(Node);
        copy.* = node.*;
        switch (copy.data) {
            .action => |pipe| copy.data = .{ .action = try copyPipe(arena, pipe) },
            inline .@"if", .range, .with => |branch, tag| copy.data = @unionInit(Data, @tagName(tag), .{
                .pipe = try copyPipe(arena, branch.pipe),
                .list = try copyList(arena, branch.list),
                .else_list = if (branch.else_list) |other| try copyList(arena, other) else null,
            }),
            .template => |call| copy.data = .{ .template = .{ .name = call.name, .pipe = if (call.pipe) |p| try copyPipe(arena, p) else null } },
            else => {},
        }
        result.appendAssumeCapacity(copy);
    }
    return result;
}

fn copyPipe(arena: Allocator, pipe: *const Pipe) Allocator.Error!*Pipe {
    const result = try arena.create(Pipe);
    result.* = pipe.*;
    result.cmds = try pipe.cmds.clone(arena);
    return result;
}

/// Go's String() of nodes. `quote_text` shows texts quoted, as Go's parser tests do.
pub fn writeList(writer: *Writer, list: *const List, quote_text: bool) Writer.Error!void {
    for (list.items) |node| try writeNode(writer, node, quote_text);
}

fn writeDotted(writer: *Writer, parts: []const Bytes) Writer.Error!void {
    for (parts, 0..) |part, i| {
        if (i > 0) try writer.writeByte('.');
        try writer.writeAll(part);
    }
}

pub fn writePipe(writer: *Writer, pipe: *const Pipe) Writer.Error!void {
    if (pipe.decl.items.len > 0) {
        for (pipe.decl.items, 0..) |name, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(name);
        }
        try writer.writeAll(if (pipe.is_assign) " = " else " := ");
    }
    for (pipe.cmds.items, 0..) |command, i| {
        if (i > 0) try writer.writeAll(" | ");
        for (command.args.items, 0..) |arg, n| {
            if (n > 0) try writer.writeByte(' ');
            try writeNode(writer, arg, false);
        }
    }
}

pub fn writeNode(writer: *Writer, node: *const Node, quote_text: bool) Writer.Error!void {
    switch (node.data) {
        .text => |text| if (quote_text) try value.quote(writer, text) else try writer.writeAll(text),
        .action => |pipe| {
            try writer.writeAll("{{");
            try writePipe(writer, pipe);
            try writer.writeAll("}}");
        },
        inline .@"if", .range, .with => |branch, tag| {
            try writer.writeAll("{{" ++ @tagName(tag) ++ " ");
            try writePipe(writer, branch.pipe);
            try writer.writeAll("}}");
            try writeList(writer, branch.list, quote_text);
            if (branch.else_list) |other| {
                try writer.writeAll("{{else}}");
                try writeList(writer, other, quote_text);
            }
            try writer.writeAll("{{end}}");
        },
        .template => |call| {
            try writer.writeAll("{{template ");
            try value.quote(writer, call.name);
            if (call.pipe) |pipe| {
                try writer.writeByte(' ');
                try writePipe(writer, pipe);
            }
            try writer.writeAll("}}");
        },
        .@"break" => try writer.writeAll("{{break}}"),
        .@"continue" => try writer.writeAll("{{continue}}"),
        .end => try writer.writeAll("{{end}}"),
        .@"else" => try writer.writeAll("{{else}}"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .dot => try writer.writeByte('.'),
        .nil => try writer.writeAll("nil"),
        .number => |number| try writer.writeAll(number.text),
        .string => |string| try writer.writeAll(string.quoted),
        .field => |parts| for (parts) |part| {
            try writer.writeByte('.');
            try writer.writeAll(part);
        },
        .variable => |parts| try writeDotted(writer, parts),
        .identifier => |name| try writer.writeAll(name),
        .chain => |chain| {
            try writeNode(writer, chain.node, quote_text);
            for (chain.fields) |field| {
                try writer.writeByte('.');
                try writer.writeAll(field);
            }
        },
        .pipe => |pipe| {
            try writer.writeByte('(');
            try writePipe(writer, pipe);
            try writer.writeByte(')');
        },
    }
}

const Kind = enum {
    err,
    bool,
    char,
    char_constant,
    complex,
    assign,
    declare,
    eof,
    field,
    identifier,
    left_delim,
    left_paren,
    number,
    pipe,
    raw_string,
    right_delim,
    right_paren,
    space,
    string,
    text,
    variable,
    // Keywords appear after all the rest.
    block,
    @"break",
    @"continue",
    dot,
    define,
    @"else",
    end,
    @"if",
    nil,
    range,
    template,
    with,

    fn isKeyword(kind: Kind) bool {
        return @backingInt(kind) >= @backingInt(Kind.block);
    }
};

const Item = struct { kind: Kind, pos: usize = 0, val: Bytes = "", line: u32 = 1 };

const keywords = [_]Kind{ .block, .@"break", .@"continue", .define, .@"else", .end, .@"if", .range, .nil, .template, .with };

const left_delim = "{{";
const right_delim = "}}";

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn isAlphaNumeric(code: u21) bool {
    return code == '_' or unicode.alphanumeric(code);
}

const Lexer = struct {
    arena: Allocator,
    input: Bytes,
    pos: usize = 0,
    start: usize = 0,
    paren_depth: usize = 0,
    line: u32 = 1,
    start_line: u32 = 1,
    inside_action: bool = false,
    break_ok: bool = true,
    continue_ok: bool = true,

    const eof: u21 = 0x1fffff;

    fn peek(l: *Lexer) u21 {
        return if (l.pos >= l.input.len) eof else value.decode(l.input[l.pos..]).code;
    }

    fn next(l: *Lexer) u21 {
        if (l.pos >= l.input.len) return eof;
        const rune = value.decode(l.input[l.pos..]);
        l.pos += rune.width;
        if (rune.code == '\n') l.line += 1;
        return rune.code;
    }

    fn item(l: *Lexer, kind: Kind) Item {
        const result: Item = .{ .kind = kind, .pos = l.start, .val = l.input[l.start..l.pos], .line = l.start_line };
        l.start = l.pos;
        l.start_line = l.line;
        return result;
    }

    fn countLines(l: *Lexer) void {
        // `parse` refuses texts that do not fit in 32 bits, so lines and positions do.
        l.line += @intCast(std.mem.countScalar(u8, l.input[l.start..l.pos], '\n'));
    }

    fn ignore(l: *Lexer) void {
        l.countLines();
        l.start = l.pos;
        l.start_line = l.line;
    }

    fn fail(l: *Lexer, comptime format: []const u8, args: anytype) Allocator.Error!Item {
        const result: Item = .{ .kind = .err, .pos = l.start, .val = try std.fmt.allocPrint(l.arena, format, args), .line = l.start_line };
        l.start = 0;
        l.pos = 0;
        l.input = "";
        return result;
    }

    /// Go's %#U.
    fn runeName(l: *Lexer, code: u21) Allocator.Error!Bytes {
        if (code == eof) return "U+001FFFFF";
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &buf) catch 0;
        if (code < 0x20 or (code >= 0x7f and code < 0xa0) or n == 0) return std.fmt.allocPrint(l.arena, "U+{X:0>4}", .{code});
        return std.fmt.allocPrint(l.arena, "U+{X:0>4} '{s}'", .{ code, buf[0..n] });
    }

    fn hasLeftTrim(s: Bytes) bool {
        return s.len >= 2 and s[0] == '-' and isSpace(s[1]);
    }

    fn hasRightTrim(s: Bytes) bool {
        return s.len >= 2 and isSpace(s[0]) and s[1] == '-';
    }

    fn rightDelim(l: *Lexer) struct { delim: bool, trim: bool } {
        const rest = l.input[l.pos..];
        if (hasRightTrim(rest) and std.mem.startsWith(u8, rest[2..], right_delim)) return .{ .delim = true, .trim = true };
        return .{ .delim = std.mem.startsWith(u8, rest, right_delim), .trim = false };
    }

    fn leftTrimLength(s: Bytes) usize {
        var n: usize = 0;
        while (n < s.len and isSpace(s[n])) n += 1;
        return n;
    }

    fn nextItem(l: *Lexer) Allocator.Error!Item {
        return if (l.inside_action) l.insideAction() else l.text();
    }

    fn text(l: *Lexer) Allocator.Error!Item {
        while (true) {
            const found = std.mem.find(u8, l.input[l.pos..], left_delim) orelse {
                l.pos = l.input.len;
                if (l.pos > l.start) {
                    l.countLines();
                    return l.item(.text);
                }
                return l.item(.eof);
            };
            if (found > 0) {
                l.pos += found;
                var trim: usize = 0;
                if (hasLeftTrim(l.input[l.pos + left_delim.len ..])) {
                    const before = l.input[l.start..l.pos];
                    while (trim < before.len and isSpace(before[before.len - 1 - trim])) trim += 1;
                }
                l.pos -= trim;
                l.countLines();
                const result = l.item(.text);
                l.pos += trim;
                l.ignore();
                if (result.val.len > 0) return result;
            }
            // The left delimiter.
            l.pos += left_delim.len;
            const marker: usize = if (hasLeftTrim(l.input[l.pos..])) 2 else 0;
            if (std.mem.startsWith(u8, l.input[l.pos + marker ..], "/*")) {
                l.pos += marker;
                l.ignore();
                l.pos += 2;
                const end = std.mem.find(u8, l.input[l.pos..], "*/") orelse return l.fail("unclosed comment", .{});
                l.pos += end + 2;
                const delim = l.rightDelim();
                if (!delim.delim) return l.fail("comment ends before closing delimiter", .{});
                l.countLines();
                _ = l.item(.text);
                if (delim.trim) l.pos += 2;
                l.pos += right_delim.len;
                if (delim.trim) l.pos += leftTrimLength(l.input[l.pos..]);
                l.ignore();
                continue;
            }
            const result = l.item(.left_delim);
            l.inside_action = true;
            l.pos += marker;
            l.ignore();
            l.paren_depth = 0;
            return result;
        }
    }

    fn endAction(l: *Lexer) Item {
        const trim = l.rightDelim().trim;
        if (trim) {
            l.pos += 2;
            l.ignore();
        }
        l.pos += right_delim.len;
        const result = l.item(.right_delim);
        if (trim) {
            l.pos += leftTrimLength(l.input[l.pos..]);
            l.ignore();
        }
        l.inside_action = false;
        return result;
    }

    fn insideAction(l: *Lexer) Allocator.Error!Item {
        if (l.rightDelim().delim) {
            if (l.paren_depth == 0) return l.endAction();
            return l.fail("unclosed left paren", .{});
        }
        const r = l.next();
        switch (r) {
            eof => return l.fail("unclosed action", .{}),
            ' ', '\t', '\r', '\n' => {
                l.pos -= 1;
                if (r == '\n') l.line -= 1;
                return l.space();
            },
            '=' => return l.item(.assign),
            ':' => {
                if (l.next() != '=') return l.fail("expected :=", .{});
                return l.item(.declare);
            },
            '|' => return l.item(.pipe),
            '"' => return l.quoted('"', .string, "unterminated quoted string"),
            '\'' => return l.quoted('\'', .char_constant, "unterminated character constant"),
            '`' => {
                while (true) switch (l.next()) {
                    eof => return l.fail("unterminated raw quoted string", .{}),
                    '`' => return l.item(.raw_string),
                    else => {},
                };
            },
            '$' => return if (l.atTerminator()) l.item(.variable) else l.fieldOrVariable(.variable),
            '.' => {
                if (l.pos < l.input.len and !std.ascii.isDigit(l.input[l.pos])) return l.fieldOrVariable(.field);
                if (l.pos >= l.input.len) return l.fieldOrVariable(.field);
                l.pos -= 1;
                return l.number();
            },
            '+', '-', '0'...'9' => {
                l.pos -= 1;
                return l.number();
            },
            '(' => {
                l.paren_depth += 1;
                return l.item(.left_paren);
            },
            ')' => {
                if (l.paren_depth == 0) return l.fail("unexpected right paren", .{});
                l.paren_depth -= 1;
                return l.item(.right_paren);
            },
            else => {
                if (isAlphaNumeric(r)) return l.identifier();
                if (r < 0x7f and r >= 0x20) return l.item(.char);
                return l.fail("unrecognized character in action: {s}", .{try l.runeName(r)});
            },
        }
    }

    fn quoted(l: *Lexer, mark: u8, kind: Kind, comptime message: []const u8) Allocator.Error!Item {
        while (true) {
            var r = l.next();
            if (r == '\\') {
                r = l.next();
                if (r != eof and r != '\n') continue;
                return l.fail(message, .{});
            }
            if (r == eof or r == '\n') return l.fail(message, .{});
            if (r == mark) return l.item(kind);
        }
    }

    fn space(l: *Lexer) Allocator.Error!Item {
        var spaces: usize = 0;
        while (l.pos < l.input.len and isSpace(l.input[l.pos])) : (spaces += 1) _ = l.next();
        // A trim marker of the closing delimiter is not part of the space.
        const rest = l.input[l.pos - 1 ..];
        if (hasRightTrim(rest) and std.mem.startsWith(u8, rest[2..], right_delim)) {
            l.pos -= 1;
            if (l.input[l.pos] == '\n') l.line -= 1;
            if (spaces == 1) return l.endAction();
        }
        return l.item(.space);
    }

    fn atTerminator(l: *Lexer) bool {
        const r = l.peek();
        return switch (r) {
            ' ', '\t', '\r', '\n', eof, '.', ',', '|', ':', ')', '(' => true,
            else => std.mem.startsWith(u8, l.input[l.pos..], right_delim),
        };
    }

    fn word(l: *Lexer) void {
        while (l.peek() != eof and isAlphaNumeric(l.peek())) _ = l.next();
    }

    fn identifier(l: *Lexer) Allocator.Error!Item {
        l.word();
        if (!l.atTerminator()) return l.fail("bad character {s}", .{try l.runeName(l.peek())});
        const name = l.input[l.start..l.pos];
        for (keywords) |keyword| {
            if (!std.mem.eql(u8, name, @tagName(keyword))) continue;
            if (keyword == .@"break" and !l.break_ok or keyword == .@"continue" and !l.continue_ok) return l.item(.identifier);
            return l.item(keyword);
        }
        if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false")) return l.item(.bool);
        return l.item(.identifier);
    }

    fn fieldOrVariable(l: *Lexer, kind: Kind) Allocator.Error!Item {
        if (l.atTerminator()) return l.item(if (kind == .variable) .variable else .dot);
        l.word();
        if (!l.atTerminator()) return l.fail("bad character {s}", .{try l.runeName(l.peek())});
        return l.item(kind);
    }

    fn accept(l: *Lexer, valid: Bytes) bool {
        if (l.pos < l.input.len and std.mem.findScalar(u8, valid, l.input[l.pos]) != null) {
            l.pos += 1;
            return true;
        }
        return false;
    }

    fn scanNumber(l: *Lexer) bool {
        _ = l.accept("+-");
        var digits: Bytes = "0123456789_";
        var decimal = true;
        var hex = false;
        if (l.accept("0")) {
            if (l.accept("xX")) {
                digits = "0123456789abcdefABCDEF_";
                decimal = false;
                hex = true;
            } else if (l.accept("oO")) {
                digits = "01234567_";
                decimal = false;
            } else if (l.accept("bB")) {
                digits = "01_";
                decimal = false;
            }
        }
        while (l.accept(digits)) {}
        if (l.accept(".")) while (l.accept(digits)) {};
        if (decimal and l.accept("eE") or hex and l.accept("pP")) {
            _ = l.accept("+-");
            while (l.accept("0123456789_")) {}
        }
        _ = l.accept("i");
        if (l.peek() != eof and isAlphaNumeric(l.peek())) {
            _ = l.next();
            return false;
        }
        return true;
    }

    fn number(l: *Lexer) Allocator.Error!Item {
        const bad = !l.scanNumber();
        if (!bad) {
            const sign = l.peek();
            if (sign != '+' and sign != '-') return l.item(.number);
            if (l.scanNumber() and l.input[l.pos - 1] == 'i') return l.item(.complex);
        }
        var out: Writer.Allocating = .init(l.arena);
        value.quote(&out.writer, l.input[l.start..l.pos]) catch return error.OutOfMemory;
        return l.fail("bad number syntax: {s}", .{out.written()});
    }
};

pub const Error = Allocator.Error || error{TemplateParse};

const Parser = struct {
    arena: Allocator,
    lex: Lexer,
    name: Bytes,
    text: Bytes,
    token: [3]Item = undefined,
    peek_count: usize = 0,
    vars: std.ArrayList(Bytes) = .empty,
    trees: *Trees,
    /// The names of the custom functions.
    functions: Functions,
    diag: *Diagnostic,
    action_line: u32 = 0,
    range_depth: usize = 0,
    depth: usize = 0,

    fn next(p: *Parser) Error!Item {
        if (p.peek_count > 0) p.peek_count -= 1 else p.token[0] = try p.lex.nextItem();
        return p.token[p.peek_count];
    }

    fn backup(p: *Parser) void {
        p.peek_count += 1;
    }

    fn peek(p: *Parser) Error!Item {
        if (p.peek_count > 0) return p.token[p.peek_count - 1];
        p.peek_count = 1;
        p.token[0] = try p.lex.nextItem();
        return p.token[0];
    }

    fn nextNonSpace(p: *Parser) Error!Item {
        while (true) {
            const item = try p.next();
            if (item.kind != .space) return item;
        }
    }

    fn peekNonSpace(p: *Parser) Error!Item {
        const item = try p.nextNonSpace();
        p.backup();
        return item;
    }

    fn fail(p: *Parser, comptime format: []const u8, args: anytype) Error {
        p.diag.message = std.fmt.allocPrint(p.arena, "template: {s}:{d}: " ++ format, .{ p.name, p.token[0].line } ++ args) catch return error.OutOfMemory;
        return error.TemplateParse;
    }

    fn describe(p: *Parser, item: Item) Error!Bytes {
        if (item.kind == .eof) return "EOF";
        if (item.kind == .err) return item.val;
        if (item.kind.isKeyword()) return std.fmt.allocPrint(p.arena, "<{s}>", .{item.val});
        var out: Writer.Allocating = .init(p.arena);
        value.quote(&out.writer, item.val[0..@min(item.val.len, 10)]) catch return error.OutOfMemory;
        if (item.val.len > 10) out.writer.writeAll("...") catch return error.OutOfMemory;
        return out.written();
    }

    fn unexpected(p: *Parser, item: Item, context: Bytes) Error {
        if (item.kind == .err) {
            if (p.action_line != 0 and p.action_line != item.line) {
                const inside = if (std.mem.endsWith(u8, item.val, " action")) "" else " in action";
                return p.fail("{s}{s} started at {s}:{d}", .{ item.val, inside, p.name, p.action_line });
            }
            return p.fail("{s}", .{item.val});
        }
        return p.fail("unexpected {s} in {s}", .{ try p.describe(item), context });
    }

    fn expect(p: *Parser, kind: Kind, context: Bytes) Error!Item {
        const item = try p.nextNonSpace();
        if (item.kind != kind) return p.unexpected(item, context);
        return item;
    }

    fn node(p: *Parser, pos: usize, data: Data) Error!*Node {
        const result = try p.arena.create(Node);
        result.* = .{ .pos = @intCast(pos), .data = data };
        return result;
    }

    fn newList(p: *Parser) Error!*List {
        const result = try p.arena.create(List);
        result.* = .empty;
        return result;
    }

    fn nodeText(p: *Parser, n: *const Node) Error!Bytes {
        var out: Writer.Allocating = .init(p.arena);
        writeNode(&out.writer, n, false) catch return error.OutOfMemory;
        return out.written();
    }

    fn add(p: *Parser, name: Bytes, root: *List) Error!void {
        const found = try p.trees.getOrPut(p.arena, name);
        if (found.found_existing and !isEmpty(found.value_ptr.*.root)) {
            if (isEmpty(root)) return;
            var out: Writer.Allocating = .init(p.arena);
            value.quote(&out.writer, name) catch return error.OutOfMemory;
            return p.fail("template: multiple definition of template {s}", .{out.written()});
        }
        const tree = try p.arena.create(Tree);
        tree.* = .{ .name = name, .parse_name = p.name, .text = p.text, .root = root };
        found.value_ptr.* = tree;
    }

    fn parse(p: *Parser) Error!void {
        const root = try p.newList();
        while ((try p.peek()).kind != .eof) {
            if ((try p.peek()).kind == .left_delim) {
                const delim = try p.next();
                if ((try p.nextNonSpace()).kind == .define) {
                    try p.definition();
                    continue;
                }
                p.token[1] = delim;
                p.peek_count = 2;
            }
            const n = try p.textOrAction();
            if (n.data == .end or n.data == .@"else") return p.fail("unexpected {s}", .{try p.nodeText(n)});
            try root.append(p.arena, n);
        }
        try p.add(p.name, root);
    }

    /// The body of a define or block clause, which has its own variables.
    fn nested(p: *Parser, name: Bytes, context: Bytes) Error!void {
        const vars = p.vars;
        const range_depth = p.range_depth;
        p.vars = .empty;
        try p.vars.append(p.arena, "$");
        p.range_depth = 0;
        const body = try p.itemList();
        if (body.end.data != .end) return p.fail("unexpected {s} in {s}", .{ try p.nodeText(body.end), context });
        try p.add(name, body.list);
        p.vars = vars;
        p.range_depth = range_depth;
    }

    fn templateName(p: *Parser, item: Item, context: Bytes) Error!Bytes {
        if (item.kind != .string and item.kind != .raw_string) return p.unexpected(item, context);
        return p.unquote(item.val);
    }

    fn definition(p: *Parser) Error!void {
        const context = "define clause";
        const item = try p.nextNonSpace();
        const name = try p.templateName(item, context);
        _ = try p.expect(.right_delim, context);
        try p.nested(name, context);
    }

    fn itemList(p: *Parser) Error!struct { list: *List, end: *Node } {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > p.functions.max_depth) return p.fail("max block depth exceeded", .{});
        const list = try p.newList();
        while ((try p.peekNonSpace()).kind != .eof) {
            const n = try p.textOrAction();
            if (n.data == .end or n.data == .@"else") return .{ .list = list, .end = n };
            try list.append(p.arena, n);
        }
        return p.fail("unexpected EOF", .{});
    }

    fn textOrAction(p: *Parser) Error!*Node {
        const item = try p.nextNonSpace();
        switch (item.kind) {
            .text => return p.node(item.pos, .{ .text = item.val }),
            .left_delim => {
                p.action_line = item.line;
                defer p.action_line = 0;
                return p.action();
            },
            else => return p.unexpected(item, "input"),
        }
    }

    fn action(p: *Parser) Error!*Node {
        const item = try p.nextNonSpace();
        switch (item.kind) {
            .block => return p.blockControl(),
            .@"break", .@"continue" => {
                const context = if (item.kind == .@"break") "{{break}}" else "{{continue}}";
                const end = try p.nextNonSpace();
                if (end.kind != .right_delim) return p.unexpected(end, context);
                if (p.range_depth == 0) return p.fail("{s} outside {{{{range}}}}", .{context});
                return p.node(item.pos, if (item.kind == .@"break") .@"break" else .@"continue");
            },
            .@"else" => {
                // "else if" and "else with" are "else" followed by the other clause.
                const after = try p.peekNonSpace();
                if (after.kind == .@"if" or after.kind == .with) return p.node(after.pos, .@"else");
                const end = try p.expect(.right_delim, "else");
                return p.node(end.pos, .@"else");
            },
            .end => {
                const end = try p.expect(.right_delim, "end");
                return p.node(end.pos, .end);
            },
            .@"if" => return p.control(.@"if"),
            .range => return p.control(.range),
            .with => return p.control(.with),
            .template => {
                const context = "template clause";
                const name_item = try p.nextNonSpace();
                const name = try p.templateName(name_item, context);
                var pipe: ?*Pipe = null;
                if ((try p.nextNonSpace()).kind != .right_delim) {
                    p.backup();
                    pipe = try p.pipeline(context, .right_delim);
                }
                return p.node(name_item.pos, .{ .template = .{ .name = name, .pipe = pipe } });
            },
            else => {
                p.backup();
                const first = try p.peek();
                const result = try p.node(first.pos, .{ .action = try p.pipeline("command", .right_delim) });
                result.line = first.line;
                return result;
            },
        }
    }

    fn pipeline(p: *Parser, context: Bytes, end: Kind) Error!*Pipe {
        const first = try p.peekNonSpace();
        const pipe = try p.arena.create(Pipe);
        pipe.* = .{ .pos = @intCast(first.pos), .line = first.line };
        // Declarations or assignments.
        while (true) {
            const v = try p.peekNonSpace();
            if (v.kind != .variable) break;
            _ = try p.next();
            const adjacent = try p.peek();
            const after = try p.peekNonSpace();
            if (after.kind == .assign or after.kind == .declare) {
                pipe.is_assign = after.kind == .assign;
                _ = try p.nextNonSpace();
                try pipe.decl.append(p.arena, v.val);
                try p.vars.append(p.arena, v.val);
            } else if (after.kind == .char and std.mem.eql(u8, after.val, ",")) {
                _ = try p.nextNonSpace();
                try pipe.decl.append(p.arena, v.val);
                try p.vars.append(p.arena, v.val);
                if (std.mem.eql(u8, context, "range") and pipe.decl.items.len < 2) {
                    switch ((try p.peekNonSpace()).kind) {
                        .variable, .right_delim, .right_paren => continue,
                        else => return p.fail("range can only initialize variables", .{}),
                    }
                }
                return p.fail("too many declarations in {s}", .{context});
            } else if (adjacent.kind == .space) {
                // Push back the variable and the space; the peeked token is already there.
                p.token[1] = adjacent;
                p.token[2] = v;
                p.peek_count = 3;
            } else {
                p.token[1] = v;
                p.peek_count = 2;
            }
            break;
        }
        while (true) {
            const item = try p.nextNonSpace();
            if (item.kind == end) break;
            switch (item.kind) {
                .bool, .char_constant, .complex, .dot, .field, .identifier, .number, .nil, .raw_string, .string, .variable, .left_paren => {
                    p.backup();
                    try pipe.cmds.append(p.arena, try p.command());
                },
                else => return p.unexpected(item, context),
            }
        }
        if (pipe.cmds.items.len == 0) return p.fail("missing value for {s}", .{context});
        for (pipe.cmds.items[1..], 2..) |cmd, stage| switch (cmd.args.items[0].data) {
            .bool, .dot, .nil, .number, .string => return p.fail("non executable command in pipeline stage {d}", .{stage}),
            else => {},
        };
        return pipe;
    }

    fn control(p: *Parser, comptime tag: std.meta.Tag(Data)) Error!*Node {
        const context = @tagName(tag);
        const vars = p.vars.items.len;
        const pipe = try p.pipeline(context, .right_delim);
        if (tag == .range) p.range_depth += 1;
        const body = try p.itemList();
        if (tag == .range) p.range_depth -= 1;
        var else_list: ?*List = null;
        if (body.end.data == .@"else") {
            const after = try p.peek();
            if ((tag == .@"if" and after.kind == .@"if") or (tag == .with and after.kind == .with)) {
                // {{if a}}_{{else if b}}_{{end}} is {{if a}}_{{else}}{{if b}}_{{end}}{{end}}.
                _ = try p.next();
                p.depth += 1;
                defer p.depth -= 1;
                if (p.depth > p.functions.max_depth) return p.fail("max block depth exceeded", .{});
                else_list = try p.newList();
                // Set on the line above.
                try else_list.?.append(p.arena, try p.control(tag));
            } else {
                const other = try p.itemList();
                if (other.end.data != .end) return p.fail("expected end; found {s}", .{try p.nodeText(other.end)});
                else_list = other.list;
            }
        }
        p.vars.items.len = vars;
        const result = try p.node(pipe.pos, @unionInit(Data, context, .{ .pipe = pipe, .list = body.list, .else_list = else_list }));
        result.line = pipe.line;
        return result;
    }

    fn blockControl(p: *Parser) Error!*Node {
        const context = "block clause";
        const item = try p.nextNonSpace();
        const name = try p.templateName(item, context);
        const pipe = try p.pipeline(context, .right_delim);
        try p.nested(name, context);
        return p.node(item.pos, .{ .template = .{ .name = name, .pipe = pipe } });
    }

    fn command(p: *Parser) Error!Command {
        var cmd: Command = .{};
        while (true) {
            _ = try p.peekNonSpace();
            if (try p.operand()) |n| try cmd.args.append(p.arena, n);
            const item = try p.next();
            switch (item.kind) {
                .space => continue,
                .right_delim, .right_paren => p.backup(),
                .pipe => {},
                else => return p.unexpected(item, "operand"),
            }
            break;
        }
        if (cmd.args.items.len == 0) return p.fail("empty command", .{});
        return cmd;
    }

    fn operand(p: *Parser) Error!?*Node {
        const n = try p.term() orelse return null;
        if ((try p.peek()).kind != .field) return n;
        const pos = (try p.peek()).pos;
        var fields: std.ArrayList(Bytes) = .empty;
        switch (n.data) {
            .field => |parts| try fields.appendSlice(p.arena, parts),
            .variable => |parts| try fields.appendSlice(p.arena, parts),
            .bool, .string, .number, .nil, .dot => {
                var out: Writer.Allocating = .init(p.arena);
                value.quote(&out.writer, try p.nodeText(n)) catch return error.OutOfMemory;
                return p.fail("unexpected . after term {s}", .{out.written()});
            },
            else => {},
        }
        while ((try p.peek()).kind == .field) try fields.append(p.arena, (try p.next()).val[1..]);
        return try p.node(pos, switch (n.data) {
            .field => .{ .field = fields.items },
            .variable => .{ .variable = fields.items },
            else => .{ .chain = .{ .node = n, .fields = fields.items } },
        });
    }

    fn term(p: *Parser) Error!?*Node {
        const item = try p.nextNonSpace();
        const data: Data = switch (item.kind) {
            .identifier => blk: {
                if (!p.functions.has(item.val)) {
                    var out: Writer.Allocating = .init(p.arena);
                    value.quote(&out.writer, item.val) catch return error.OutOfMemory;
                    return p.fail("function {s} not defined", .{out.written()});
                }
                break :blk .{ .identifier = item.val };
            },
            .dot => .dot,
            .nil => .nil,
            .variable => blk: {
                for (p.vars.items) |name| {
                    if (std.mem.eql(u8, name, item.val)) break;
                } else {
                    var out: Writer.Allocating = .init(p.arena);
                    value.quote(&out.writer, item.val) catch return error.OutOfMemory;
                    return p.fail("undefined variable {s}", .{out.written()});
                }
                break :blk .{ .variable = try p.arena.dupe(Bytes, &.{item.val}) };
            },
            .field => .{ .field = try p.arena.dupe(Bytes, &.{item.val[1..]}) },
            .bool => .{ .bool = std.mem.eql(u8, item.val, "true") },
            .char_constant, .complex, .number => .{ .number = try p.number(item) },
            .left_paren => blk: {
                p.depth += 1;
                defer p.depth -= 1;
                if (p.depth > p.functions.max_depth) return p.fail("max expression depth exceeded", .{});
                break :blk .{ .pipe = try p.pipeline("parenthesized pipeline", .right_paren) };
            },
            .string, .raw_string => .{ .string = .{ .quoted = item.val, .text = try p.unquote(item.val) } },
            else => {
                p.backup();
                return null;
            },
        };
        const result = try p.node(item.pos, data);
        result.line = item.line;
        return result;
    }

    fn unquote(p: *Parser, quoted: Bytes) Error!Bytes {
        if (quoted[0] == '`') {
            const body = quoted[1 .. quoted.len - 1];
            const result = try p.arena.alloc(u8, body.len);
            var n: usize = 0;
            for (body) |byte| if (byte != '\r') {
                result[n] = byte;
                n += 1;
            };
            return result[0..n];
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < quoted.len - 1) {
            const rune = try p.unquoteRune(quoted[0 .. quoted.len - 1], &i, quoted[0]);
            // `unquoteRune` limits a byte to 255 and a rune to 0x10ffff.
            if (rune.byte) try out.append(p.arena, @intCast(rune.code)) else try unicode.append(p.arena, &out, rune.code);
        }
        return out.items;
    }

    fn unquoteRune(p: *Parser, source: Bytes, i: *usize, mark: u8) Error!struct { code: u32, byte: bool = false } {
        if (source[i.*] != '\\') {
            if (source[i.*] == mark or source[i.*] == '\n') return p.fail("invalid syntax", .{});
            const rune = value.decode(source[i.*..]);
            i.* += rune.width;
            return .{ .code = rune.code };
        }
        i.* += 1;
        if (i.* >= source.len) return p.fail("invalid syntax", .{});
        const c = source[i.*];
        i.* += 1;
        const simple: ?u8 = switch (c) {
            'a' => 7,
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            '\\' => '\\',
            '\'', '"' => if (c == mark) c else return p.fail("invalid syntax", .{}),
            else => null,
        };
        if (simple) |code| return .{ .code = code };
        var digits: usize = 2;
        var base: u8 = 16;
        switch (c) {
            'x' => {},
            'u' => digits = 4,
            'U' => digits = 8,
            '0'...'7' => {
                digits = 3;
                base = 8;
                i.* -= 1;
            },
            else => return p.fail("invalid syntax", .{}),
        }
        if (i.* + digits > source.len) return p.fail("invalid syntax", .{});
        var code: u64 = 0;
        for (source[i.*..][0..digits]) |d| code = code * base + (std.fmt.charToDigit(d, base) catch return p.fail("invalid syntax", .{}));
        i.* += digits;
        if (c == 'x' or base == 8) {
            if (code > 255) return p.fail("invalid syntax", .{});
            return .{ .code = @intCast(code), .byte = true };
        }
        if (code > 0x10ffff or (code >= 0xd800 and code < 0xe000)) return p.fail("invalid syntax", .{});
        return .{ .code = @intCast(code) };
    }

    fn number(p: *Parser, item: Item) Error!Number {
        const text = item.val;
        var result: Number = .{ .text = text };
        const imaginary = std.mem.endsWith(u8, text, "i") and !std.meta.isError(std.fmt.parseFloat(f64, text[0 .. text.len - 1]));
        if (item.kind == .complex or imaginary) return p.fail("complex numbers are not supported: {s}", .{text});
        if (item.kind == .char_constant) {
            var i: usize = 1;
            if (text.len < 3) return p.fail("malformed character constant: {s}", .{text});
            const rune = try p.unquoteRune(text[0 .. text.len - 1], &i, '\'');
            if (i != text.len - 1) return p.fail("malformed character constant: {s}", .{text});
            result.int = rune.code;
            result.uint = rune.code;
            result.float = @floatFromInt(rune.code);
            return result;
        }
        const negative = text[0] == '-';
        const unsigned = if (text[0] == '-' or text[0] == '+') text[1..] else text;
        const underscores = !underscoresOk(unsigned);
        const plain = try p.arena.alloc(u8, std.mem.replacementSize(u8, unsigned, "_", ""));
        _ = std.mem.replace(u8, unsigned, "_", "", plain);
        if (!underscores and unsigned.len > 0 and std.ascii.isDigit(unsigned[0])) {
            // Go reads a leading 0 as octal.
            var base: u8 = 0;
            var digits: Bytes = plain;
            if (plain.len > 1 and plain[0] == '0' and std.ascii.isDigit(plain[1])) {
                base = 8;
                digits = plain[1..];
            }
            if (std.fmt.parseInt(u64, digits, base) catch null) |magnitude| {
                if (text[0] != '+' and !negative) result.uint = magnitude;
                // The magnitude is compared with the limit of i64 before each cast.
                if (negative) {
                    if (magnitude <= 1 << 63) result.int = @intCast(-@as(i128, magnitude));
                    if (magnitude == 0) result.uint = 0;
                } else if (magnitude < 1 << 63) result.int = @intCast(magnitude);
            }
        }
        if (result.int) |v| {
            result.float = @floatFromInt(v);
        } else if (result.uint) |v| {
            result.float = @floatFromInt(v);
        } else if (!underscores) {
            const signed = if (negative) try std.mem.concat(p.arena, u8, &.{ "-", plain }) else plain;
            const float = std.fmt.parseFloat(f64, signed) catch return p.fail("illegal number syntax: \"{s}\"", .{text});
            if (std.mem.findAny(u8, text, ".eEpP") == null) return p.fail("integer overflow: \"{s}\"", .{text});
            if (std.math.isInf(float)) return p.fail("illegal number syntax: \"{s}\"", .{text});
            result.float = float;
            if (float == @trunc(float)) {
                if (float >= -9.2233720368547758e18 and float < 9.2233720368547758e18) result.int = @intFromFloat(float);
                if (float >= 0 and float < 1.8446744073709552e19) result.uint = @intFromFloat(float);
            }
        } else return p.fail("illegal number syntax: \"{s}\"", .{text});
        return result;
    }
};

/// Go's rule: an underscore stands between two digits, or between a base prefix and a digit.
fn underscoresOk(s: Bytes) bool {
    const prefixed = s.len >= 2 and s[0] == '0' and std.mem.findScalar(u8, "bBoOxX", s[1]) != null;
    const hex = prefixed and (s[1] == 'x' or s[1] == 'X');
    const digit = struct {
        fn is(c: u8, hexadecimal: bool) bool {
            return std.ascii.isDigit(c) or (hexadecimal and std.ascii.isHex(c));
        }
    }.is;
    for (s, 0..) |c, i| {
        if (c != '_') continue;
        if (i == 0 or i + 1 >= s.len or !digit(s[i + 1], hex)) return false;
        if (!(prefixed and i == 2) and !digit(s[i - 1], hex)) return false;
    }
    return true;
}

/// The functions a template may call: the builtins and the names in `custom`.
pub const Functions = struct {
    custom: []const Bytes = &.{},
    /// Nesting of blocks and parentheses.
    max_depth: usize = nesting_limit,

    const builtins = [_]Bytes{ "and", "call", "html", "index", "slice", "js", "len", "not", "or", "print", "printf", "println", "urlquery", "eq", "ge", "gt", "le", "lt", "ne" };

    fn isCustom(f: Functions, name: Bytes) bool {
        for (f.custom) |other| if (std.mem.eql(u8, name, other)) return true;
        return false;
    }

    fn has(f: Functions, name: Bytes) bool {
        for (builtins) |other| if (std.mem.eql(u8, name, other)) return true;
        return f.isCustom(name);
    }
};

/// Parses `text` as the template `name` and the templates it defines into `trees`. Everything, `name` and
/// `text` too, must live in `arena` or outlive it.
pub fn parse(arena: Allocator, name: Bytes, text: Bytes, functions: Functions, trees: *Trees, diag: *Diagnostic) Error!void {
    // Positions and lines are kept in 32 bits.
    if (text.len >= std.math.maxInt(u32)) {
        diag.message = "template: the text is too long";
        return error.TemplateParse;
    }
    var p: Parser = .{
        .arena = arena,
        .lex = .{ .arena = arena, .input = text, .break_ok = !functions.isCustom("break"), .continue_ok = !functions.isCustom("continue") },
        .name = name,
        .text = text,
        .trees = trees,
        .functions = functions,
        .diag = diag,
    };
    try p.vars.append(arena, "$");
    try p.parse();
}
