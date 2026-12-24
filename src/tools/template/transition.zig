// Partial port of: html/template/context.go, transition.go, js.go (nextJSCtx, isJSType), html.UnescapeString (missing: the jstmpllitinterp and htmlmetacontenturlescape GODEBUG settings)
//! Where in a page the escaper is, and how text moves it on.
const std = @import("std");
const escapers = @import("escapers.zig");
const entities = @import("../entities.zig");
const value = @import("value.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const State = enum {
    text,
    tag,
    attr_name,
    after_name,
    before_value,
    html_cmt,
    rcdata,
    attr,
    url,
    srcset,
    js,
    js_dq_str,
    js_sq_str,
    js_tmpl_lit,
    js_regexp,
    js_block_cmt,
    js_line_cmt,
    js_html_open_cmt,
    js_html_close_cmt,
    css,
    css_dq_str,
    css_sq_str,
    css_dq_url,
    css_sq_url,
    css_url,
    css_block_cmt,
    css_line_cmt,
    err,
    meta_content,
    meta_content_url,
    dead,

    pub fn isComment(s: State) bool {
        return switch (s) {
            .html_cmt, .js_block_cmt, .js_line_cmt, .js_html_open_cmt, .js_html_close_cmt, .css_block_cmt, .css_line_cmt => true,
            else => false,
        };
    }

    pub fn inTag(s: State) bool {
        return switch (s) {
            .tag, .attr_name, .after_name, .before_value, .attr => true,
            else => false,
        };
    }

    pub fn inScriptLiteral(s: State) bool {
        return switch (s) {
            .js_dq_str, .js_sq_str, .js_tmpl_lit, .js_regexp => true,
            else => false,
        };
    }
};

pub const Delim = enum {
    none,
    double_quote,
    single_quote,
    space_or_tag_end,

    pub fn ends(delim: Delim) Bytes {
        return switch (delim) {
            .none => "",
            .double_quote => "\"",
            .single_quote => "'",
            .space_or_tag_end => " \t\n\x0c\r>",
        };
    }
};

pub const UrlPart = enum { none, pre_query, query_or_frag, unknown };
pub const JsCtx = enum { regexp, div_op, unknown };
pub const Element = enum { none, script, style, textarea, title, meta };
pub const Attr = enum { none, script, script_type, style, url, srcset, meta_content };

/// Why escaping failed. `location` is "name:line:col" when a node is known.
pub const Failure = struct {
    location: Bytes = "",
    name: Bytes = "",
    line: u32 = 0,
    description: Bytes,

    pub fn message(f: Failure, arena: Allocator) Allocator.Error!Bytes {
        if (f.location.len > 0) return std.fmt.allocPrint(arena, "html/template:{s}: {s}", .{ f.location, f.description });
        if (f.line != 0) return std.fmt.allocPrint(arena, "html/template:{s}:{d}: {s}", .{ f.name, f.line, f.description });
        if (f.name.len > 0) return std.fmt.allocPrint(arena, "html/template:{s}: {s}", .{ f.name, f.description });
        return std.fmt.allocPrint(arena, "html/template: {s}", .{f.description});
    }
};

pub const Context = struct {
    state: State = .text,
    delim: Delim = .none,
    url_part: UrlPart = .none,
    js_ctx: JsCtx = .regexp,
    /// Never changed in place.
    js_brace_depth: []const i32 = &.{},
    attr: Attr = .none,
    element: Element = .none,
    /// The break or continue node this context was recorded at.
    node: ?*const @import("parse.zig").Node = null,
    failure: ?*Failure = null,

    pub fn eql(a: Context, b: Context) bool {
        return a.state == b.state and a.delim == b.delim and a.url_part == b.url_part and a.js_ctx == b.js_ctx and
            std.mem.eql(i32, a.js_brace_depth, b.js_brace_depth) and a.attr == b.attr and a.element == b.element and a.failure == b.failure;
    }

    /// The name of a copy of a template that starts in this context.
    pub fn mangle(c: Context, arena: Allocator, name: Bytes) Allocator.Error!Bytes {
        if (c.state == .text) return name;
        var out: Writer.Allocating = .init(arena);
        c.writeMangled(&out.writer, name) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeMangled(c: Context, w: *Writer, name: Bytes) Writer.Error!void {
        try w.print("{s}$htmltemplate_{s}", .{ name, goName("state", c.state) });
        if (c.delim != .none) try w.print("_{s}", .{goName("delim", c.delim)});
        if (c.url_part != .none) try w.print("_{s}", .{goName("urlPart", c.url_part)});
        if (c.js_ctx != .regexp) try w.print("_{s}", .{goName("jsCtx", c.js_ctx)});
        if (c.js_brace_depth.len > 0) {
            try w.writeAll("_jsBraceDepth(");
            try writeDepth(w, c.js_brace_depth);
            try w.writeByte(')');
        }
        if (c.attr != .none) try w.print("_{s}", .{goName("attr", c.attr)});
        if (c.element != .none) try w.print("_{s}", .{goName("element", c.element)});
    }

    /// As Go prints a context.
    pub fn format(c: Context, w: *Writer) Writer.Error!void {
        try w.print("{{{s} {s} {s} {s} ", .{ goName("state", c.state), goName("delim", c.delim), goName("urlPart", c.url_part), goName("jsCtx", c.js_ctx) });
        try writeDepth(w, c.js_brace_depth);
        try w.print(" {s} {s} <nil>}}", .{ goName("attr", c.attr), goName("element", c.element) });
    }
};

fn writeDepth(w: *Writer, depth: []const i32) Writer.Error!void {
    try w.writeByte('[');
    for (depth, 0..) |n, i| {
        if (i > 0) try w.writeByte(' ');
        try w.print("{d}", .{n});
    }
    try w.writeByte(']');
}

/// The name Go gives a value of the context, such as "stateJSDqStr".
fn goName(comptime prefix: []const u8, v: anytype) Bytes {
    switch (v) {
        inline else => |tag| return comptime blk: {
            @setEvalBranchQuota(10_000);
            var name: []const u8 = prefix;
            var words = std.mem.splitScalar(u8, @tagName(tag), '_');
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, "err")) {
                    name = name ++ "Error";
                } else if (std.mem.eql(u8, word, "js") or std.mem.eql(u8, word, "css") or std.mem.eql(u8, word, "url") or std.mem.eql(u8, word, "html") or std.mem.eql(u8, word, "rcdata")) {
                    var upper: [word.len]u8 = undefined;
                    _ = std.ascii.upperString(&upper, word);
                    const fixed = upper;
                    name = name ++ &fixed;
                } else {
                    const first: [1]u8 = .{std.ascii.toUpper(word[0])};
                    name = name ++ &first ++ word[1..];
                }
            }
            break :blk name;
        },
    }
}

/// A context that only says why escaping failed.
pub fn failed(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Context {
    const failure = try arena.create(Failure);
    failure.* = .{ .description = try std.fmt.allocPrint(arena, format, args) };
    return .{ .state = .err, .failure = failure };
}

pub const Step = struct { context: Context, read: usize };

fn quoted(arena: Allocator, s: Bytes, max: usize) Allocator.Error!Bytes {
    var out: Writer.Allocating = .init(arena);
    value.quote(&out.writer, s[0..@min(s.len, max)]) catch return error.OutOfMemory;
    return out.written();
}

pub fn step(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    return run(arena, c.state, c, s);
}

/// The transition of `state`, applied to `c`.
pub fn run(arena: Allocator, state: State, c: Context, s: Bytes) Allocator.Error!Step {
    return switch (state) {
        .text => tText(c, s),
        .tag => tTag(arena, c, s),
        .attr_name => tAttrName(arena, c, s),
        .after_name => tAfterName(c, s),
        .before_value => tBeforeValue(c, s),
        .html_cmt => if (std.mem.find(u8, s, "-->")) |i| .{ .context = .{}, .read = i + 3 } else .{ .context = c, .read = s.len },
        .rcdata => tSpecialTagEnd(c, s),
        .attr, .err, .dead => .{ .context = c, .read = s.len },
        .url, .srcset => tUrl(c, s),
        .meta_content => tMetaContent(c, s),
        .meta_content_url => tMetaContentUrl(c, s),
        .js => tJs(arena, c, s),
        .js_dq_str, .js_sq_str, .js_regexp => tJsDelimited(arena, c, s),
        .js_tmpl_lit => tJsTmpl(arena, c, s),
        .js_block_cmt, .css_block_cmt => tBlockComment(c, s),
        .js_line_cmt, .js_html_open_cmt, .js_html_close_cmt, .css_line_cmt => tLineComment(c, s),
        .css => tCss(c, s),
        .css_dq_str, .css_sq_str, .css_dq_url, .css_sq_url, .css_url => tCssStr(arena, c, s),
    };
}

fn eatWhiteSpace(s: Bytes, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) switch (s[i]) {
        ' ', '\t', '\n', 12, '\r' => {},
        else => return i,
    };
    return s.len;
}

fn eatTagName(s: Bytes, i: usize) struct { end: usize, element: Element } {
    if (i == s.len or !std.ascii.isAlphabetic(s[i])) return .{ .end = i, .element = .none };
    var j = i + 1;
    while (j < s.len) {
        const x = s[j];
        if (std.ascii.isAlphanumeric(x)) {
            j += 1;
        } else if ((x == ':' or x == '-') and j + 1 < s.len and std.ascii.isAlphanumeric(s[j + 1])) {
            j += 2;
        } else break;
    }
    for ([_]Element{ .script, .style, .textarea, .title, .meta }) |element| {
        if (std.ascii.eqlIgnoreCase(s[i..j], @tagName(element))) return .{ .end = j, .element = element };
    }
    return .{ .end = j, .element = .none };
}

fn tText(c: Context, s: Bytes) Step {
    var k: usize = 0;
    while (true) {
        var i = std.mem.findScalarPos(u8, s, k, '<') orelse return .{ .context = c, .read = s.len };
        if (i + 1 == s.len) return .{ .context = c, .read = s.len };
        if (std.mem.startsWith(u8, s[i..], "<!--")) return .{ .context = .{ .state = .html_cmt }, .read = i + 4 };
        i += 1;
        var end = false;
        if (s[i] == '/') {
            if (i + 1 == s.len) return .{ .context = c, .read = s.len };
            end = true;
            i += 1;
        }
        const tag = eatTagName(s, i);
        if (tag.end != i) return .{ .context = .{ .state = .tag, .element = if (end) .none else tag.element }, .read = tag.end };
        k = tag.end;
    }
}

/// The end of the attribute name from `i`, or null for a character that can not be in one.
fn eatAttrName(s: Bytes, i: usize) ?usize {
    for (s[i..], i..) |byte, j| switch (byte) {
        ' ', '\t', '\n', 12, '\r', '=', '>' => return j,
        '\'', '"', '<' => return null,
        else => {},
    };
    return s.len;
}

fn badName(arena: Allocator, s: Bytes) Allocator.Error!Step {
    // Only called when `eatAttrName` met one of these.
    const at = std.mem.findAny(u8, s, "'\"<").?;
    return .{ .context = try failed(arena, "{s} in attribute name: {s}", .{ try quoted(arena, s[at..][0..1], 1), try quoted(arena, s, 32) }), .read = s.len };
}

fn tTag(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    const i = eatWhiteSpace(s, 0);
    if (i == s.len) return .{ .context = c, .read = s.len };
    if (s[i] == '>') {
        if (c.element == .meta) return .{ .context = .{}, .read = i + 1 };
        const state: State = switch (c.element) {
            .none, .meta => .text,
            .script => .js,
            .style => .css,
            .textarea, .title => .rcdata,
        };
        return .{ .context = .{ .state = state, .element = c.element }, .read = i + 1 };
    }
    const j = eatAttrName(s, i) orelse return badName(arena, s);
    if (i == j) return .{ .context = try failed(arena, "expected space, attr name, or end of tag, but got {s}", .{try quoted(arena, s[i..], s.len)}), .read = s.len };
    const name = try std.ascii.allocLowerString(arena, s[i..j]);
    var attr: Attr = .none;
    if (c.element == .script and std.mem.eql(u8, name, "type")) {
        attr = .script_type;
    } else if (c.element == .meta and std.mem.eql(u8, name, "content")) {
        attr = .meta_content;
    } else attr = switch (escapers.attrType(name)) {
        .url => .url,
        .css => .style,
        .js => .script,
        .srcset => .srcset,
        else => .none,
    };
    return .{ .context = .{ .state = if (j == s.len) .attr_name else .after_name, .element = c.element, .attr = attr }, .read = j };
}

fn tAttrName(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    const i = eatAttrName(s, 0) orelse return badName(arena, s);
    var next = c;
    if (i != s.len) next.state = .after_name;
    return .{ .context = next, .read = i };
}

fn tAfterName(c: Context, s: Bytes) Step {
    var next = c;
    const i = eatWhiteSpace(s, 0);
    if (i == s.len) return .{ .context = c, .read = s.len };
    if (s[i] != '=') {
        next.state = .tag;
        return .{ .context = next, .read = i };
    }
    next.state = .before_value;
    return .{ .context = next, .read = i + 1 };
}

pub fn attrStartState(attr: Attr) State {
    return switch (attr) {
        .none, .script_type => .attr,
        .script => .js,
        .style => .css,
        .url => .url,
        .srcset => .srcset,
        .meta_content => .meta_content,
    };
}

fn tBeforeValue(c: Context, s: Bytes) Step {
    var i = eatWhiteSpace(s, 0);
    if (i == s.len) return .{ .context = c, .read = s.len };
    var delim: Delim = .space_or_tag_end;
    if (s[i] == '\'') {
        delim = .single_quote;
        i += 1;
    } else if (s[i] == '"') {
        delim = .double_quote;
        i += 1;
    }
    var next = c;
    next.state = attrStartState(c.attr);
    next.delim = delim;
    return .{ .context = next, .read = i };
}

fn indexTagEnd(source: Bytes, tag: Bytes) ?usize {
    var s = source;
    var result: usize = 0;
    while (s.len > 0) {
        const i = std.mem.find(u8, s, "</") orelse return null;
        s = s[i + 2 ..];
        if (tag.len <= s.len and std.ascii.eqlIgnoreCase(tag, s[0..tag.len])) {
            s = s[tag.len..];
            if (s.len > 0 and std.mem.findScalar(u8, "> \t\n\x0c/", s[0]) != null) return result + i;
            result += tag.len;
        }
        result += i + 2;
    }
    return null;
}

pub fn tSpecialTagEnd(c: Context, s: Bytes) Step {
    if (c.element != .none) {
        if (c.element == .script and (c.state.inScriptLiteral() or c.state.isComment())) return .{ .context = c, .read = s.len };
        const tag: Bytes = if (c.element == .meta) "" else @tagName(c.element);
        if (indexTagEnd(s, tag)) |i| return .{ .context = .{}, .read = i };
    }
    return .{ .context = c, .read = s.len };
}

fn tUrl(c: Context, s: Bytes) Step {
    var next = c;
    if (std.mem.findAny(u8, s, "#?") != null) {
        next.url_part = .query_or_frag;
    } else if (s.len != eatWhiteSpace(s, 0) and c.url_part == .none) {
        next.url_part = .pre_query;
    }
    return .{ .context = next, .read = s.len };
}

const js_whitespace = [_]Bytes{ "\x0c", "\n", "\r", "\t", "\x0b", " ", "\u{a0}", "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}", "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}", "\u{3000}", "\u{feff}" };
const regexp_preceder_keywords = [_]Bytes{ "break", "case", "continue", "delete", "do", "else", "finally", "in", "instanceof", "return", "throw", "try", "typeof", "void" };

/// Whether a slash after `source` starts a regular expression or divides.
pub fn nextJsCtx(source: Bytes, preceding: JsCtx) JsCtx {
    var s = source;
    trim: while (s.len > 0) {
        for (js_whitespace) |space| if (std.mem.endsWith(u8, s, space)) {
            s = s[0 .. s.len - space.len];
            continue :trim;
        };
        break;
    }
    if (s.len == 0) return preceding;
    const n = s.len;
    const c = s[n - 1];
    switch (c) {
        '+', '-' => {
            var start = n - 1;
            while (start > 0 and s[start - 1] == c) start -= 1;
            return if ((n - start) & 1 == 1) .regexp else .div_op;
        },
        '.' => return if (n != 1 and std.ascii.isDigit(s[n - 2])) .div_op else .regexp,
        ',', '<', '>', '=', '*', '%', '&', '|', '^', '?', '!', '~', '(', '[', ':', ';', '{', '}' => return .regexp,
        else => {
            var j = n;
            while (j > 0 and (std.ascii.isAlphanumeric(s[j - 1]) or s[j - 1] == '_' or s[j - 1] == '$')) j -= 1;
            for (regexp_preceder_keywords) |keyword| if (std.mem.eql(u8, s[j..], keyword)) return .regexp;
        },
    }
    return .div_op;
}

pub fn isJsType(full: Bytes) bool {
    const end = std.mem.findScalar(u8, full, ';') orelse full.len;
    const mime = std.mem.trim(u8, full[0..end], " \t\r\n\x0b\x0c");
    const types = [_]Bytes{ "", "application/ecmascript", "application/javascript", "application/json", "application/ld+json", "application/x-ecmascript", "application/x-javascript", "module", "text/ecmascript", "text/javascript", "text/javascript1.0", "text/javascript1.1", "text/javascript1.2", "text/javascript1.3", "text/javascript1.4", "text/javascript1.5", "text/jscript", "text/livescript", "text/x-ecmascript", "text/x-javascript" };
    for (types) |other| if (std.ascii.eqlIgnoreCase(mime, other)) return true;
    return false;
}

fn changeDepth(arena: Allocator, depth: []const i32, by: i32) Allocator.Error![]i32 {
    const result = try arena.dupe(i32, depth);
    result[result.len - 1] += by;
    return result;
}

fn tJs(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    var next = c;
    var i = std.mem.findAny(u8, s, "\"`'/{}<-#") orelse {
        next.js_ctx = nextJsCtx(s, c.js_ctx);
        return .{ .context = next, .read = s.len };
    };
    next.js_ctx = nextJsCtx(s[0..i], c.js_ctx);
    switch (s[i]) {
        '"', '\'', '`' => {
            next.state = switch (s[i]) {
                '"' => .js_dq_str,
                '\'' => .js_sq_str,
                else => .js_tmpl_lit,
            };
            next.js_ctx = .regexp;
        },
        '/' => {
            if (i + 1 < s.len and s[i + 1] == '/') {
                next.state = .js_line_cmt;
                i += 1;
            } else if (i + 1 < s.len and s[i + 1] == '*') {
                next.state = .js_block_cmt;
                i += 1;
            } else switch (next.js_ctx) {
                .regexp => next.state = .js_regexp,
                .div_op => next.js_ctx = .regexp,
                .unknown => return .{ .context = try failed(arena, "'/' could start a division or regexp: {s}", .{try quoted(arena, s[i..], 32)}), .read = s.len },
            }
        },
        '<' => if (i + 3 < s.len and std.mem.startsWith(u8, s[i..], "<!--")) {
            next.state = .js_html_open_cmt;
            i += 3;
        },
        '-' => if (i + 2 < s.len and std.mem.startsWith(u8, s[i..], "-->")) {
            next.state = .js_html_close_cmt;
            i += 2;
        },
        '#' => if (i + 1 < s.len and s[i + 1] == '!') {
            next.state = .js_line_cmt;
            i += 1;
        },
        '{' => {
            if (c.js_brace_depth.len > 0) next.js_brace_depth = try changeDepth(arena, c.js_brace_depth, 1);
            next.js_ctx = nextJsCtx(s[i .. i + 1], next.js_ctx);
        },
        '}' => {
            if (c.js_brace_depth.len == 0) {
                next.js_ctx = nextJsCtx(s[i .. i + 1], next.js_ctx);
                return .{ .context = next, .read = i + 1 };
            }
            const depth = try changeDepth(arena, c.js_brace_depth, -1);
            if (depth[depth.len - 1] >= 0) {
                next.js_brace_depth = depth;
                next.js_ctx = nextJsCtx(s[i .. i + 1], next.js_ctx);
                return .{ .context = next, .read = i + 1 };
            }
            next.js_brace_depth = depth[0 .. depth.len - 1];
            next.state = .js_tmpl_lit;
        },
        // `findAny` above gives only the characters handled here.
        else => unreachable,
    }
    return .{ .context = next, .read = i + 1 };
}

fn partialEscape(arena: Allocator, language: Bytes, s: Bytes) Allocator.Error!Step {
    return .{ .context = try failed(arena, "unfinished escape sequence in {s} string: {s}", .{ language, try quoted(arena, s, s.len) }), .read = s.len };
}

fn tJsTmpl(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    var next = c;
    var k: usize = 0;
    while (std.mem.findAnyPos(u8, s, k, "`\\$")) |found| {
        var i = found;
        switch (s[i]) {
            '\\' => {
                i += 1;
                if (i == s.len) return partialEscape(arena, "JS", s);
            },
            '$' => if (s.len >= i + 2 and s[i + 1] == '{') {
                const depth = try arena.alloc(i32, c.js_brace_depth.len + 1);
                @memcpy(depth[0..c.js_brace_depth.len], c.js_brace_depth);
                depth[c.js_brace_depth.len] = 0;
                next.js_brace_depth = depth;
                next.state = .js;
                return .{ .context = next, .read = i + 2 };
            },
            else => {
                next.state = .js;
                return .{ .context = next, .read = i + 1 };
            },
        }
        k = i + 1;
    }
    return .{ .context = c, .read = s.len };
}

fn tJsDelimited(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    const specials: Bytes = switch (c.state) {
        .js_sq_str => "\\'",
        .js_regexp => "\\/[]",
        else => "\\\"",
    };
    var k: usize = 0;
    var in_charset = false;
    var next = c;
    next.state = .js;
    next.js_ctx = .div_op;
    while (std.mem.findAnyPos(u8, s, k, specials)) |found| {
        var i = found;
        switch (s[i]) {
            '\\' => {
                i += 1;
                if (i == s.len) return partialEscape(arena, "JS", s);
            },
            '[' => in_charset = true,
            ']' => in_charset = false,
            '/' => {
                if (i > 0 and i + 7 <= s.len and std.ascii.eqlIgnoreCase(s[i - 1 .. i + 7], "</script")) {
                    i += 1;
                } else if (!in_charset) return .{ .context = next, .read = i + 1 };
            },
            else => if (!in_charset) return .{ .context = next, .read = i + 1 },
        }
        k = i + 1;
    }
    if (in_charset) return .{ .context = try failed(arena, "unfinished JS regexp charset: {s}", .{try quoted(arena, s, s.len)}), .read = s.len };
    return .{ .context = c, .read = s.len };
}

fn tBlockComment(c: Context, s: Bytes) Step {
    const i = std.mem.find(u8, s, "*/") orelse return .{ .context = c, .read = s.len };
    var next = c;
    next.state = if (c.state == .js_block_cmt) .js else .css;
    return .{ .context = next, .read = i + 2 };
}

fn tLineComment(c: Context, s: Bytes) Step {
    var next = c;
    var end: ?usize = null;
    if (c.state == .css_line_cmt) {
        next.state = .css;
        end = std.mem.findAny(u8, s, "\n\x0c\r");
    } else {
        next.state = .js;
        end = std.mem.findAny(u8, s, "\n\r");
        for ([_]Bytes{ "\u{2028}", "\u{2029}" }) |terminator| {
            if (std.mem.find(u8, s, terminator)) |i| end = @min(i, end orelse i);
        }
    }
    const i = end orelse return .{ .context = c, .read = s.len };
    // The line terminator is not part of the comment.
    return .{ .context = next, .read = i };
}

fn tCss(c: Context, s: Bytes) Step {
    var next = c;
    var k: usize = 0;
    while (std.mem.findAnyPos(u8, s, k, "(\"'/")) |i| {
        switch (s[i]) {
            '(' => {
                const before = std.mem.trimEnd(u8, s[0..i], "\t\n\x0c\r ");
                if (escapers.endsWithCssKeyword(before, "url")) {
                    var j = s.len - std.mem.trimStart(u8, s[i + 1 ..], "\t\n\x0c\r ").len;
                    if (j != s.len and s[j] == '"') {
                        next.state = .css_dq_url;
                        j += 1;
                    } else if (j != s.len and s[j] == '\'') {
                        next.state = .css_sq_url;
                        j += 1;
                    } else next.state = .css_url;
                    return .{ .context = next, .read = j };
                }
            },
            '/' => if (i + 1 < s.len and (s[i + 1] == '/' or s[i + 1] == '*')) {
                next.state = if (s[i + 1] == '/') .css_line_cmt else .css_block_cmt;
                return .{ .context = next, .read = i + 2 };
            },
            '"', '\'' => {
                next.state = if (s[i] == '"') .css_dq_str else .css_sq_str;
                return .{ .context = next, .read = i + 1 };
            },
            // `findAnyPos` gives only the characters handled here.
            else => unreachable,
        }
        k = i + 1;
    }
    return .{ .context = c, .read = s.len };
}

fn tCssStr(arena: Allocator, c: Context, s: Bytes) Allocator.Error!Step {
    const specials: Bytes = switch (c.state) {
        .css_dq_str, .css_dq_url => "\\\"",
        .css_sq_str, .css_sq_url => "\\'",
        else => "\\\t\n\x0c\r )",
    };
    var next = c;
    var k: usize = 0;
    while (true) {
        var i = std.mem.findAnyPos(u8, s, k, specials) orelse {
            const tail = tUrl(next, try escapers.decodeCss(arena, s[k..]));
            return .{ .context = tail.context, .read = k + tail.read };
        };
        if (s[i] == '\\') {
            i += 1;
            if (i == s.len) return partialEscape(arena, "CSS", s);
        } else {
            next.state = .css;
            return .{ .context = next, .read = i + 1 };
        }
        next = tUrl(next, try escapers.decodeCss(arena, s[0 .. i + 1])).context;
        k = i + 1;
    }
}

fn tMetaContent(c: Context, s: Bytes) Step {
    var next = c;
    for (0..s.len) |i| {
        if (i + 3 <= s.len - 1 and std.ascii.eqlIgnoreCase(s[i .. i + 3], "url")) {
            const j = eatWhiteSpace(s, i + 3);
            if (j < s.len and s[j] == '=') {
                next.state = .meta_content_url;
                return .{ .context = next, .read = j + 1 };
            }
        }
    }
    return .{ .context = c, .read = s.len };
}

fn tMetaContentUrl(c: Context, s: Bytes) Step {
    const i = std.mem.findScalar(u8, s, ';') orelse return .{ .context = c, .read = s.len };
    var next = c;
    next.state = .meta_content;
    return .{ .context = next, .read = i + 1 };
}

fn named(key: Bytes) ?Bytes {
    var low: usize = 0;
    var high: usize = entities.names.len;
    while (low < high) {
        const mid = (low + high) / 2;
        switch (std.mem.order(u8, key, entities.names[mid][0])) {
            .eq => return entities.names[mid][1],
            .lt => high = mid,
            .gt => low = mid + 1,
        }
    }
    return null;
}

/// html.UnescapeString.
pub fn unescapeHtml(arena: Allocator, s: Bytes) Allocator.Error!Bytes {
    if (std.mem.findScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '&') {
            try out.append(arena, s[i]);
            i += 1;
            continue;
        }
        const rest = s[i + 1 ..];
        if (rest.len > 1 and rest[0] == '#') {
            var end: usize = 1;
            const hex = rest[1] == 'x' or rest[1] == 'X';
            if (hex) end += 1;
            const start = end;
            var code: u32 = 0;
            while (end < rest.len and (if (hex) std.ascii.isHex(rest[end]) else std.ascii.isDigit(rest[end]))) : (end += 1) {
                // The loop takes only digits, and `code` stops growing before it could overflow.
                if (code <= 0x10ffff) code = code * @as(u32, if (hex) 16 else 10) + (std.fmt.charToDigit(rest[end], 16) catch unreachable);
            }
            if (end > start) {
                if (end < rest.len and rest[end] == ';') end += 1;
                const windows = [_]u21{ 0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f, 0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178 };
                if (code >= 0x80 and code <= 0x9f) code = windows[code - 0x80];
                if (code == 0 or code > 0x10ffff or (code >= 0xd800 and code <= 0xdfff)) code = 0xfffd;
                var buf: [4]u8 = undefined;
                // Out of range and surrogates were replaced above.
                const n = std.unicode.utf8Encode(@intCast(code), &buf) catch unreachable;
                try out.appendSlice(arena, buf[0..n]);
                i += end + 1;
                continue;
            }
        }
        var end: usize = 0;
        while (end < rest.len and end < 32 and std.ascii.isAlphanumeric(rest[end])) end += 1;
        if (end < rest.len and rest[end] == ';') end += 1;
        while (end > 0) : (end = @min(end - 1, 6)) {
            if (named(rest[0..end])) |found| {
                try out.appendSlice(arena, found);
                break;
            }
        }
        if (end == 0) try out.append(arena, '&');
        i += end + 1;
    }
    return out.items;
}
