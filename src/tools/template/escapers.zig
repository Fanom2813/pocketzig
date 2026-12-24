// Partial port of: html/template/content.go, html.go, attr.go, css.go, js.go, url.go, text/template/funcs.go (missing: values that marshal themselves or are Stringers)
//! The functions that make a value safe for one place of a page.
const std = @import("std");
const value = @import("value.zig");
const json = @import("../json.zig");
const transition = @import("transition.zig");
const Value = value.Value;
const ContentType = value.ContentType;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// Written in place of a value that would be unsafe.
pub const filter_failsafe = "ZgotmplZ";

/// The escapers the escaper adds to pipelines, by the names Go gives them.
pub const Escaper = enum {
    attrescaper,
    commentescaper,
    cssescaper,
    cssvaluefilter,
    htmlnamefilter,
    htmlescaper,
    jsregexpescaper,
    jsstrescaper,
    jstmpllitescaper,
    jsvalescaper,
    nospaceescaper,
    rcdataescaper,
    srcsetescaper,
    urlescaper,
    urlfilter,
    urlnormalizer,
    eval_args,

    pub const prefix = "_html_template_";

    pub fn name(comptime escaper: Escaper) Bytes {
        return if (escaper == .eval_args) "_eval_args_" else prefix ++ @tagName(escaper);
    }

    pub fn named(text: Bytes) ?Escaper {
        if (std.mem.eql(u8, text, "_eval_args_")) return .eval_args;
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        return std.meta.stringToEnum(Escaper, text[prefix.len..]);
    }

    pub fn apply(escaper: Escaper, arena: Allocator, args: []const Value) !Bytes {
        if (escaper == .eval_args) {
            if (args.len == 1) if (args[0] == .string) return args[0].string;
            return value.sprint(arena, args);
        }
        const arg: Value = if (args.len == 1) args[0] else .{ .string = try value.sprint(arena, args) };
        if (escaper == .jsvalescaper) return jsValue(arena, arg);
        const content = try stringify(arena, arg);
        const s = content.text;
        const t = content.kind;
        return switch (escaper) {
            .attrescaper => if (t == .html) htmlReplace(arena, try stripTags(arena, s), .norm) else htmlReplace(arena, s, .full),
            .commentescaper => "",
            .cssescaper => cssEscape(arena, s),
            .cssvaluefilter => if (t == .css) s else cssValueFilter(arena, s),
            .htmlnamefilter => if (t == .html_attr) s else htmlNameFilter(arena, s),
            .htmlescaper => if (t == .html) s else htmlReplace(arena, s, .full),
            .jsregexpescaper => blk: {
                const result = try jsReplace(arena, s, regexpReplacement);
                break :blk if (result.len == 0) "(?:)" else result;
            },
            .jsstrescaper => jsReplace(arena, s, if (t == .js_str) &strNormReplacement else &strReplacement),
            .jstmpllitescaper => jsReplace(arena, s, templateReplacement),
            .nospaceescaper => if (s.len == 0)
                filter_failsafe
            else if (t == .html)
                htmlReplace(arena, try stripTags(arena, s), .nospace_norm)
            else
                htmlReplace(arena, s, .nospace),
            .rcdataescaper => if (t == .html) htmlReplace(arena, s, .norm) else htmlReplace(arena, s, .full),
            .srcsetescaper => srcsetFilterAndEscaper(arena, s, t),
            .urlescaper => urlProcess(arena, s, t == .url),
            .urlfilter => if (t == .url or isSafeUrl(s)) s else "#" ++ filter_failsafe,
            .urlnormalizer => urlProcess(arena, s, true),
            // Both returned above.
            .jsvalescaper, .eval_args => unreachable,
        };
    }
};

const Content = struct { text: Bytes, kind: ContentType };

fn stringify(arena: Allocator, v: Value) !Content {
    return switch (v) {
        .string => |s| .{ .text = s, .kind = .plain },
        .safe => |s| .{ .text = s.text, .kind = s.kind },
        .missing, .nil => .{ .text = "", .kind = .plain },
        else => .{ .text = try value.sprint(arena, &.{v}), .kind = .plain },
    };
}

const Table = enum { full, norm, nospace, nospace_norm };

fn htmlReplacement(table: Table, code: u21) ?Bytes {
    const nospace = table == .nospace or table == .nospace_norm;
    return switch (code) {
        0 => if (nospace) "&#xfffd;" else "\u{fffd}",
        '"' => "&#34;",
        '&' => if (table == .full or table == .nospace) "&amp;" else null,
        '\'' => "&#39;",
        '+' => "&#43;",
        '<' => "&lt;",
        '>' => "&gt;",
        '\t' => if (nospace) "&#9;" else null,
        '\n' => if (nospace) "&#10;" else null,
        11 => if (nospace) "&#11;" else null,
        12 => if (nospace) "&#12;" else null,
        '\r' => if (nospace) "&#13;" else null,
        ' ' => if (nospace) "&#32;" else null,
        '=' => if (nospace) "&#61;" else null,
        '`' => if (nospace) "&#96;" else null,
        else => null,
    };
}

pub fn htmlReplace(arena: Allocator, s: Bytes, table: Table) !Bytes {
    var out: Writer.Allocating = .init(arena);
    var written: usize = 0;
    var i: usize = 0;
    const nospace = table == .nospace or table == .nospace_norm;
    while (i < s.len) {
        const rune = value.decode(s[i..]);
        const bad = nospace and (rune.code >= 0xfdd0 and rune.code <= 0xfdef or rune.code >= 0xfff0 and rune.code <= 0xffff);
        const replacement = htmlReplacement(table, rune.code);
        if (replacement != null or bad) {
            try out.writer.writeAll(s[written..i]);
            if (replacement) |r| try out.writer.writeAll(r) else try out.writer.print("&#x{x};", .{rune.code});
            written = i + rune.width;
        }
        i += rune.width;
    }
    if (written == 0) return s;
    try out.writer.writeAll(s[written..]);
    return out.written();
}

pub fn stripTags(arena: Allocator, html: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var c: transition.Context = .{};
    var i: usize = 0;
    var all_text = true;
    while (i != html.len) {
        if (c.delim == .none) {
            const state = if (c.element != .none and !c.state.inTag()) .rcdata else c.state;
            const d = try transition.run(arena, state, c, html[i..]);
            const next = i + d.read;
            if (c.state == .text or c.state == .rcdata) {
                var end = next;
                if (d.context.state != c.state) {
                    var j = end;
                    while (j > i) : (j -= 1) if (html[j - 1] == '<') {
                        end = j - 1;
                        break;
                    };
                }
                try out.appendSlice(arena, html[i..end]);
            } else all_text = false;
            if (next == i and d.context.state == c.state) return error.UnsupportedHtml;
            c = d.context;
            i = next;
            continue;
        }
        var next = std.mem.findAnyPos(u8, html, i, c.delim.ends()) orelse break;
        if (c.delim != .space_or_tag_end) next += 1;
        c = .{ .state = .tag, .element = c.element };
        i = next;
    }
    if (all_text) return html;
    if (c.state == .text or c.state == .rcdata) try out.appendSlice(arena, html[i..]);
    return out.items;
}

fn htmlNameFilter(arena: Allocator, s: Bytes) !Bytes {
    if (s.len == 0) return filter_failsafe;
    const lower = try std.ascii.allocLowerString(arena, s);
    if (attrType(lower) != .plain) return filter_failsafe;
    for (lower) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte)) return filter_failsafe;
    return lower;
}

pub const AttrType = enum { plain, unsafe, url, html, css, js, srcset };

const url_attributes = [_]Bytes{ "action", "archive", "background", "cite", "classid", "codebase", "data", "formaction", "href", "icon", "longdesc", "manifest", "poster", "profile", "src", "usemap", "xmlns" };
const unsafe_attributes = [_]Bytes{ "accept-charset", "async", "challenge", "charset", "content", "crossorigin", "defer", "enctype", "form", "formenctype", "formmethod", "formnovalidate", "http-equiv", "keytype", "language", "method", "novalidate", "pattern", "rel", "sandbox", "type", "value" };
const plain_attributes = [_]Bytes{ "accept", "alt", "autocomplete", "autofocus", "autoplay", "border", "checked", "class", "cols", "colspan", "contenteditable", "contextmenu", "controls", "coords", "datetime", "default", "dir", "dirname", "disabled", "draggable", "dropzone", "for", "formtarget", "headers", "height", "hidden", "high", "hreflang", "id", "ismap", "kind", "label", "lang", "list", "loop", "low", "max", "maxlength", "media", "mediagroup", "min", "multiple", "name", "open", "optimum", "placeholder", "preload", "pubdate", "radiogroup", "readonly", "required", "reversed", "rows", "rowspan", "spellcheck", "scope", "scoped", "seamless", "selected", "shape", "size", "sizes", "span", "srclang", "start", "step", "tabindex", "target", "title", "width", "wrap" };

/// The kind of content of an attribute, by its lower case name.
pub fn attrType(full: Bytes) AttrType {
    var name = full;
    if (std.mem.startsWith(u8, name, "data-")) {
        name = name[5..];
    } else if (std.mem.findScalar(u8, name, ':')) |colon| {
        if (std.mem.eql(u8, name[0..colon], "xmlns")) return .url;
        name = name[colon + 1 ..];
    }
    for (url_attributes) |other| if (std.mem.eql(u8, name, other)) return .url;
    for (unsafe_attributes) |other| if (std.mem.eql(u8, name, other)) return .unsafe;
    for (plain_attributes) |other| if (std.mem.eql(u8, name, other)) return .plain;
    if (std.mem.eql(u8, name, "srcdoc")) return .html;
    if (std.mem.eql(u8, name, "srcset")) return .srcset;
    if (std.mem.eql(u8, name, "style")) return .css;
    if (std.mem.startsWith(u8, name, "on")) return .js;
    for ([_]Bytes{ "src", "uri", "url" }) |part| if (std.mem.find(u8, name, part) != null) return .url;
    return .plain;
}

pub fn isCssNmchar(r: u21) bool {
    return switch (r) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', 0x80...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => true,
        else => false,
    };
}

pub fn endsWithCssKeyword(b: Bytes, keyword: Bytes) bool {
    if (b.len < keyword.len) return false;
    const i = b.len - keyword.len;
    if (i != 0) {
        var start = i - 1;
        while (start > 0 and i - start < 4 and b[start] & 0xc0 == 0x80) start -= 1;
        const rune = value.decode(b[start..i]);
        if (isCssNmchar(if (start + rune.width == i) rune.code else 0xfffd)) return false;
    }
    return std.ascii.eqlIgnoreCase(b[i..], keyword);
}

fn isCssSpace(b: u8) bool {
    return b == '\t' or b == '\n' or b == 12 or b == '\r' or b == ' ';
}

fn skipCssSpace(c: Bytes) Bytes {
    if (c.len == 0) return c;
    return switch (c[0]) {
        '\t', '\n', 12, ' ' => c[1..],
        '\r' => if (c.len >= 2 and c[1] == '\n') c[2..] else c[1..],
        else => c,
    };
}

pub fn decodeCss(arena: Allocator, source: Bytes) !Bytes {
    var s = source;
    if (std.mem.findScalar(u8, s, '\\') == null) return s;
    var b: std.ArrayList(u8) = .empty;
    while (s.len != 0) {
        const i = std.mem.findScalar(u8, s, '\\') orelse s.len;
        try b.appendSlice(arena, s[0..i]);
        s = s[i..];
        if (s.len < 2) break;
        if (std.ascii.isHex(s[1])) {
            var j: usize = 2;
            while (j < s.len and j < 7 and std.ascii.isHex(s[j])) j += 1;
            // One to six hex digits fit, and the value is then made a valid rune, so neither can fail.
            var r = std.fmt.parseInt(u32, s[1..j], 16) catch unreachable;
            if (r > 0x10ffff) {
                r /= 16;
                j -= 1;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(if (r >= 0xd800 and r < 0xe000) 0xfffd else @intCast(r), &buf) catch unreachable;
            try b.appendSlice(arena, buf[0..n]);
            s = skipCssSpace(s[j..]);
        } else {
            const n = value.decode(s[1..]).width;
            try b.appendSlice(arena, s[1 .. 1 + n]);
            s = s[1 + n ..];
        }
    }
    return b.items;
}

fn cssReplacement(byte: u8) ?Bytes {
    return switch (byte) {
        0 => "\\0",
        '\t' => "\\9",
        '\n' => "\\a",
        12 => "\\c",
        '\r' => "\\d",
        '"' => "\\22",
        '&' => "\\26",
        '\'' => "\\27",
        '(' => "\\28",
        ')' => "\\29",
        '+' => "\\2b",
        '/' => "\\2f",
        ':' => "\\3a",
        ';' => "\\3b",
        '<' => "\\3c",
        '>' => "\\3e",
        '\\' => "\\\\",
        '{' => "\\7b",
        '}' => "\\7d",
        else => null,
    };
}

pub fn cssEscape(arena: Allocator, s: Bytes) !Bytes {
    var out: Writer.Allocating = .init(arena);
    var written: usize = 0;
    for (s, 0..) |byte, i| {
        const replacement = cssReplacement(byte) orelse continue;
        try out.writer.writeAll(s[written..i]);
        try out.writer.writeAll(replacement);
        written = i + 1;
        if (byte != '\\' and (written == s.len or std.ascii.isHex(s[written]) or isCssSpace(s[written]))) try out.writer.writeByte(' ');
    }
    if (written == 0) return s;
    try out.writer.writeAll(s[written..]);
    return out.written();
}

pub fn cssValueFilter(arena: Allocator, s: Bytes) !Bytes {
    const b = try decodeCss(arena, s);
    var id: std.ArrayList(u8) = .empty;
    for (b, 0..) |c, i| switch (c) {
        0, '"', '\'', '(', ')', '/', ';', '@', '[', '\\', ']', '`', '{', '}', '<', '>' => return filter_failsafe,
        '-' => if (i != 0 and b[i - 1] == '-') return filter_failsafe,
        else => if (c < 0x80 and isCssNmchar(c)) try id.append(arena, std.ascii.toLower(c)),
    };
    if (std.mem.find(u8, id.items, "expression") != null or std.mem.find(u8, id.items, "mozbinding") != null) return filter_failsafe;
    return b;
}

fn lowReplacement(code: u21) ?Bytes {
    const table = comptime blk: {
        var result: [32]Bytes = undefined;
        for (&result, 0..) |*entry, i| entry.* = std.fmt.comptimePrint("\\u{x:0>4}", .{i});
        result['\t'] = "\\t";
        result['\n'] = "\\n";
        result[12] = "\\f";
        result['\r'] = "\\r";
        break :blk result;
    };
    return if (code < 32) table[code] else null;
}

fn strNormReplacement(code: u21) ?Bytes {
    return switch (code) {
        '"' => "\\u0022",
        '`' => "\\u0060",
        '&' => "\\u0026",
        '\'' => "\\u0027",
        '+' => "\\u002b",
        '/' => "\\/",
        '<' => "\\u003c",
        '>' => "\\u003e",
        else => null,
    };
}

fn strReplacement(code: u21) ?Bytes {
    return if (code == '\\') "\\\\" else strNormReplacement(code);
}

fn templateReplacement(code: u21) ?Bytes {
    return switch (code) {
        '$' => "\\u0024",
        '{' => "\\u007b",
        '}' => "\\u007d",
        else => strReplacement(code),
    };
}

fn regexpReplacement(code: u21) ?Bytes {
    return switch (code) {
        '"' => "\\u0022",
        '$' => "\\$",
        '&' => "\\u0026",
        '\'' => "\\u0027",
        '(' => "\\(",
        ')' => "\\)",
        '*' => "\\*",
        '+' => "\\u002b",
        '-' => "\\-",
        '.' => "\\.",
        '/' => "\\/",
        '<' => "\\u003c",
        '>' => "\\u003e",
        '?' => "\\?",
        '[' => "\\[",
        '\\' => "\\\\",
        ']' => "\\]",
        '^' => "\\^",
        '{' => "\\{",
        '|' => "\\|",
        '}' => "\\}",
        else => null,
    };
}

fn separatorReplacement(code: u21) ?Bytes {
    return switch (code) {
        0x2028 => "\\u2028",
        0x2029 => "\\u2029",
        else => null,
    };
}

fn jsReplace(arena: Allocator, s: Bytes, table: *const fn (u21) ?Bytes) !Bytes {
    var out: Writer.Allocating = .init(arena);
    var written: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const rune = value.decode(s[i..]);
        const replacement = lowReplacement(rune.code) orelse table(rune.code) orelse separatorReplacement(rune.code);
        if (replacement) |r| {
            try out.writer.writeAll(s[written..i]);
            try out.writer.writeAll(r);
            written = i + rune.width;
        }
        i += rune.width;
    }
    if (written == 0) return s;
    try out.writer.writeAll(s[written..]);
    return out.written();
}

pub const jsStrEscape = struct {
    pub fn apply(arena: Allocator, s: Bytes) !Bytes {
        return jsReplace(arena, s, strReplacement);
    }
}.apply;

/// encoding/json.Marshal as html/template uses it: sorted keys, and <, > and & escaped.
const max_print_depth = value.max_print_depth;

fn marshal(arena: Allocator, w: *Writer, v: Value, depth: usize) !void {
    if (depth > max_print_depth) return error.TooDeep;
    switch (v) {
        .missing, .nil => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .float => |f| {
            if (!std.math.isFinite(f)) return error.UnsupportedNumber;
            try (json.Value{ .float = f }).write(arena, w);
        },
        .string => |s| try marshalString(w, s),
        .safe => |s| try marshalString(w, s.text),
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try marshal(arena, w, .from(item), depth + 1);
            }
            try w.writeByte(']');
        },
        .object, .map => {
            try w.writeByte('{');
            for (try v.entries(arena), 0..) |field, i| {
                if (i > 0) try w.writeByte(',');
                try marshalString(w, field.name);
                try w.writeByte(':');
                try marshal(arena, w, field.value, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

fn marshalString(w: *Writer, s: Bytes) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const rune = value.decode(s[i..]);
        switch (rune.code) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            8 => try w.writeAll("\\b"),
            12 => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '<', '>', '&', 0x2028, 0x2029 => try w.print("\\u{x:0>4}", .{rune.code}),
            0...7, 11, 14...31 => try w.print("\\u{x:0>4}", .{rune.code}),
            else => if (rune.code == 0xfffd and rune.width == 1) try w.writeAll("\\ufffd") else try w.writeAll(s[i..][0..rune.width]),
        }
        i += rune.width;
    }
    try w.writeByte('"');
}

fn isJsIdentPart(byte: u8) bool {
    return byte == '$' or byte == '_' or std.ascii.isAlphanumeric(byte);
}

pub fn jsValue(arena: Allocator, v: Value) !Bytes {
    if (v == .safe) switch (v.safe.kind) {
        .js => return v.safe.text,
        .js_str => return std.fmt.allocPrint(arena, "\"{s}\"", .{v.safe.text}),
        else => {},
    };
    var out: Writer.Allocating = .init(arena);
    try marshal(arena, &out.writer, v, 0);
    const b = out.written();
    // Keeps the value apart from identifiers and keywords around it.
    if (b.len > 0 and (isJsIdentPart(b[0]) or isJsIdentPart(b[b.len - 1]))) return std.fmt.allocPrint(arena, " {s} ", .{b});
    return b;
}

pub fn isSafeUrl(s: Bytes) bool {
    const colon = std.mem.findScalar(u8, s, ':') orelse return true;
    const protocol = s[0..colon];
    if (std.mem.findScalar(u8, protocol, '/') != null) return true;
    return std.ascii.eqlIgnoreCase(protocol, "http") or std.ascii.eqlIgnoreCase(protocol, "https") or std.ascii.eqlIgnoreCase(protocol, "mailto");
}

/// Percent-encodes; `norm` keeps the delimiters of a URL and valid escapes.
pub fn urlProcess(arena: Allocator, s: Bytes, norm: bool) !Bytes {
    var out: Writer.Allocating = .init(arena);
    var written: usize = 0;
    for (s, 0..) |c, i| {
        switch (c) {
            '!', '#', '$', '&', '*', '+', ',', '/', ':', ';', '=', '?', '@', '[', ']' => if (norm) continue,
            '-', '.', '_', '~', 'a'...'z', 'A'...'Z', '0'...'9' => continue,
            '%' => if (norm and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) continue,
            else => {},
        }
        try out.writer.writeAll(s[written..i]);
        try out.writer.print("%{x:0>2}", .{c});
        written = i + 1;
    }
    if (written == 0) return s;
    try out.writer.writeAll(s[written..]);
    return out.written();
}

fn isHtmlSpace(c: u8) bool {
    return c == '\t' or c == '\n' or c == 12 or c == '\r' or c == ' ';
}

fn filterSrcsetElement(arena: Allocator, b: *std.ArrayList(u8), s: Bytes, left: usize, right: usize) !void {
    var start = left;
    while (start < right and isHtmlSpace(s[start])) start += 1;
    var end = right;
    for (start..right) |i| if (isHtmlSpace(s[i])) {
        end = i;
        break;
    };
    const url = s[start..end];
    if (isSafeUrl(url)) {
        const metadata_ok = for (s[end..right]) |c| {
            if (!isHtmlSpace(c) and !std.ascii.isAlphanumeric(c)) break false;
        } else true;
        if (metadata_ok) {
            try b.appendSlice(arena, s[left..start]);
            try b.appendSlice(arena, try urlProcess(arena, url, true));
            try b.appendSlice(arena, s[end..right]);
            return;
        }
    }
    try b.appendSlice(arena, "#" ++ filter_failsafe);
}

pub fn srcsetFilterAndEscaper(arena: Allocator, s: Bytes, t: ContentType) !Bytes {
    switch (t) {
        .srcset => return s,
        .url => return std.mem.replaceOwned(u8, arena, try urlProcess(arena, s, true), ",", "%2c"),
        else => {},
    }
    var b: std.ArrayList(u8) = .empty;
    var written: usize = 0;
    for (s, 0..) |c, i| if (c == ',') {
        try filterSrcsetElement(arena, &b, s, written, i);
        try b.append(arena, ',');
        written = i + 1;
    };
    try filterSrcsetElement(arena, &b, s, written, s.len);
    return b.items;
}

/// text/template's HTMLEscapeString.
pub fn htmlEscapeText(arena: Allocator, s: Bytes) !Bytes {
    var out: Writer.Allocating = .init(arena);
    for (s) |c| try out.writer.writeAll(switch (c) {
        0 => "\u{fffd}",
        '"' => "&#34;",
        '\'' => "&#39;",
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        else => &.{c},
    });
    return out.written();
}

/// text/template's JSEscapeString. Unassigned code points are not told apart from printable ones.
pub fn jsEscapeText(arena: Allocator, s: Bytes) !Bytes {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var i: usize = 0;
    while (i < s.len) {
        const rune = value.decode(s[i..]);
        switch (rune.code) {
            '\\' => try w.writeAll("\\\\"),
            '\'' => try w.writeAll("\\'"),
            '"' => try w.writeAll("\\\""),
            '<' => try w.writeAll("\\u003C"),
            '>' => try w.writeAll("\\u003E"),
            '&' => try w.writeAll("\\u0026"),
            '=' => try w.writeAll("\\u003D"),
            0...31 => try w.print("\\u00{X:0>2}", .{rune.code}),
            0x80...0xa0, 0xad, 0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x3000, 0xe000...0xf8ff, 0xfdd0...0xfdef, 0xfeff, 0xfff0...0xfffb, 0xfffe, 0xffff => try w.print("\\u{X:0>4}", .{rune.code}),
            else => try w.writeAll(s[i..][0..rune.width]),
        }
        i += rune.width;
    }
    return out.written();
}

/// url.QueryEscape.
pub fn queryEscape(arena: Allocator, s: Bytes) !Bytes {
    var out: Writer.Allocating = .init(arena);
    for (s) |c| switch (c) {
        '-', '.', '_', '~', 'a'...'z', 'A'...'Z', '0'...'9' => try out.writer.writeByte(c),
        ' ' => try out.writer.writeByte('+'),
        else => try out.writer.print("%{X:0>2}", .{c}),
    };
    return out.written();
}
