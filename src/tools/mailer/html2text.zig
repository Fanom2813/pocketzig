// Partial port of: tools/mailer/html2text.go (missing: the tree repair of Go's HTML5 parser beyond the implied end tags of paragraphs, list items, links, options and table parts)
//! A plain text version of the HTML of a mail: "[text](url)" for links, "- " before list items.
const std = @import("std");
const text = @import("../text.zig");
const names = @import("../entities.zig").names;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Go's html.Parse refuses more open elements.
const max_open = 510;

const skipped = "style script iframe applet object svg img button form textarea input select option template";
const inlines = "a span small strike strong sub sup em b u i";
const voids = "area base br col embed hr img input link meta param source track wbr";
const raw_text = "script style textarea title iframe noembed noframes noscript xmp plaintext";
const closes_paragraph = "address article aside blockquote center details dialog dir div dl fieldset figcaption figure footer header hgroup main menu nav ol p search section summary ul pre listing li dd dt table form h1 h2 h3 h4 h5 h6 hr";
const in_head = "html head base basefont bgsound link meta noframes noscript script style template title";

fn listed(list: Bytes, name: Bytes) bool {
    var it = std.mem.splitScalar(u8, list, ' ');
    while (it.next()) |item| {
        if (std.ascii.eqlIgnoreCase(item, name)) return true;
    }
    return false;
}

const Attribute = struct { name: Bytes, value: Bytes };

const Tag = struct {
    name: Bytes,
    href: ?Bytes,
    /// Where the tag ends in the input.
    end: usize,
};

/// Reads the attributes after the name; null when the input ends inside the tag.
fn readTag(input: Bytes, start: usize) ?Tag {
    var i = start;
    while (i < input.len and std.mem.findScalar(u8, " \t\n\x0c/>", input[i]) == null) i += 1;
    var tag: Tag = .{ .name = input[start..i], .href = null, .end = 0 };
    while (i < input.len) {
        if (input[i] == '>') {
            tag.end = i + 1;
            return tag;
        }
        if (std.mem.findScalar(u8, " \t\n\x0c/", input[i]) != null) {
            i += 1;
            continue;
        }
        const name_start = i;
        i += 1;
        while (i < input.len and std.mem.findScalar(u8, " \t\n\x0c/>=", input[i]) == null) i += 1;
        const name = input[name_start..i];
        while (i < input.len and std.mem.findScalar(u8, " \t\n\x0c", input[i]) != null) i += 1;
        var value: Bytes = "";
        if (i < input.len and input[i] == '=') {
            i += 1;
            while (i < input.len and std.mem.findScalar(u8, " \t\n\x0c", input[i]) != null) i += 1;
            if (i < input.len and (input[i] == '"' or input[i] == '\'')) {
                const close = std.mem.findScalarPos(u8, input, i + 1, input[i]) orelse return null;
                value = input[i + 1 .. close];
                i = close + 1;
            } else {
                const value_start = i;
                while (i < input.len and std.mem.findScalar(u8, " \t\n\x0c>", input[i]) == null) i += 1;
                value = input[value_start..i];
            }
        }
        // The first of two attributes of one name counts.
        if (tag.href == null and std.ascii.eqlIgnoreCase(name, "href")) tag.href = value;
    }
    return null;
}

/// Appends `source` with its character references resolved.
fn unescape(arena: Allocator, out: *std.ArrayList(u8), source: Bytes, attribute: bool) Allocator.Error!void {
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] != '&') {
            try out.append(arena, source[i]);
            i += 1;
            continue;
        }
        const rest = source[i + 1 ..];
        var end: usize = 0;
        if (rest.len > 0 and rest[0] == '#') {
            end = 1;
            const hex = end < rest.len and std.ascii.toLower(rest[end]) == 'x';
            if (hex) end += 1;
            const start = end;
            var code: u32 = 0;
            while (end < rest.len and (if (hex) std.ascii.isHex(rest[end]) else std.ascii.isDigit(rest[end]))) : (end += 1) {
                const digit = std.fmt.charToDigit(rest[end], 16) catch 0;
                code = @min(code *| (if (hex) @as(u32, 16) else 10) +| digit, 0x110000);
            }
            if (end > start) {
                if (code == 0 or code > 0x10ffff or (code >= 0xd800 and code < 0xe000)) code = 0xfffd;
                if (code >= 128 and code < 160) {
                    const windows = [_]u21{ 0x20ac, 129, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 141, 0x17d, 143, 144, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 157, 0x17e, 0x178 };
                    code = windows[code - 128];
                }
                try text.append(arena, out, code);
                if (end < rest.len and rest[end] == ';') end += 1;
                i += 1 + end;
                continue;
            }
        } else {
            while (end < rest.len and end < 32 and std.ascii.isAlphanumeric(rest[end])) end += 1;
            if (end < rest.len and rest[end] == ';') end += 1;
            // The longest name that the table knows.
            const found: ?Bytes = while (end > 0) : (end -= 1) {
                if (named(rest[0..end])) |value| break value;
            } else null;
            if (found) |value| {
                const after = if (end < rest.len) rest[end] else 0;
                // In an attribute "&amp=" and "&ampx" stay as they are.
                if (!(attribute and rest[end - 1] != ';' and (after == '=' or std.ascii.isAlphanumeric(after)))) {
                    try out.appendSlice(arena, value);
                    i += 1 + end;
                    continue;
                }
            }
        }
        try out.append(arena, '&');
        i += 1;
    }
}

fn named(key: Bytes) ?Bytes {
    var low: usize = 0;
    var high: usize = names.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, key, names[mid][0])) {
            .eq => return names[mid][1],
            .lt => high = mid,
            .gt => low = mid + 1,
        }
    }
    return null;
}

const Element = struct { name: Bytes, skip: bool };

const Converter = struct {
    arena: Allocator,
    stack: std.ArrayList(Element) = .empty,
    out: std.ArrayList(u8) = .empty,
    /// The text of the open link.
    link: std.ArrayList(u8) = .empty,
    href: Bytes = "",
    /// Where the open link is on the stack.
    link_at: ?usize = null,
    /// The text node that is being read.
    pending: std.ArrayList(u8) = .empty,
    can_break: bool = false,
    in_body: bool = false,

    fn skipping(c: *const Converter) bool {
        return c.stack.items.len > 0 and c.stack.items[c.stack.items.len - 1].skip;
    }

    fn active(c: *Converter) *std.ArrayList(u8) {
        return if (c.link_at != null) &c.link else &c.out;
    }

    /// Writes the text node read so far.
    fn flush(c: *Converter) Allocator.Error!void {
        const source = c.pending.items;
        if (source.len == 0) return;
        var i: usize = 0;
        var wrote = false;
        const target = c.active();
        while (i < source.len) : (i += 1) {
            if (std.mem.findScalar(u8, " \t\n\x0c\r", source[i]) != null) {
                while (i + 1 < source.len and std.mem.findScalar(u8, " \t\n\x0c\r", source[i + 1]) != null) i += 1;
                // After a line break the indentation is dropped.
                if (!wrote and !c.can_break) continue;
                try target.append(c.arena, ' ');
            } else try target.append(c.arena, source[i]);
            wrote = true;
        }
        if (wrote) c.can_break = true;
        c.pending.clearRetainingCapacity();
    }

    fn element(c: *Converter, name: Bytes) Allocator.Error!void {
        if (c.skipping() or listed(skipped, name)) return;
        const target = c.active();
        if (std.ascii.eqlIgnoreCase(name, "br")) {
            try target.appendSlice(c.arena, "\r\n");
            c.can_break = false;
        } else if (c.can_break and !listed(inlines, name)) {
            try target.appendSlice(c.arena, "\r\n");
            c.can_break = false;
        }
        if (std.ascii.eqlIgnoreCase(name, "li")) try target.appendSlice(c.arena, "- ");
    }

    fn enterBody(c: *Converter) Allocator.Error!void {
        if (c.in_body) return;
        try c.flush();
        c.in_body = true;
        try c.element("body");
    }

    fn find(c: *const Converter, name: Bytes, boundary: Bytes) ?usize {
        var depth = c.stack.items.len;
        while (depth > 0) {
            depth -= 1;
            const open = c.stack.items[depth].name;
            if (std.ascii.eqlIgnoreCase(open, name)) return depth;
            if (listed(boundary, open)) break;
        }
        return null;
    }

    fn popTo(c: *Converter, depth: usize) Allocator.Error!void {
        try c.flush();
        c.stack.shrinkRetainingCapacity(depth);
        const link = c.link_at orelse return;
        if (depth > link) return;
        c.link_at = null;
        var label: Bytes = text.trim(c.link.items);
        if (label.len == 0) label = "LINK";
        try c.out.append(c.arena, '[');
        try c.out.appendSlice(c.arena, label);
        try c.out.append(c.arena, ']');
        if (c.href.len > 0) {
            try c.out.append(c.arena, '(');
            try c.out.appendSlice(c.arena, c.href);
            try c.out.append(c.arena, ')');
        }
        c.link.clearRetainingCapacity();
    }

    fn startTag(c: *Converter, tag: Tag) !void {
        const name = tag.name;
        if (std.ascii.eqlIgnoreCase(name, "html") or std.ascii.eqlIgnoreCase(name, "head")) return;
        if (std.ascii.eqlIgnoreCase(name, "body")) return c.enterBody();
        if (!c.in_body and !listed(in_head, name)) try c.enterBody();
        if (listed(closes_paragraph, name)) {
            if (c.find("p", "table td th button")) |depth| try c.popTo(depth);
        }
        if (std.ascii.eqlIgnoreCase(name, "li")) {
            if (c.find("li", "ul ol table")) |depth| try c.popTo(depth);
        }
        if (listed("option optgroup", name)) {
            if (c.find("option", "select")) |depth| try c.popTo(depth);
        }
        if (std.ascii.eqlIgnoreCase(name, "tr")) {
            if (c.find("tr", "table")) |depth| try c.popTo(depth);
        }
        if (listed("td th", name)) {
            if (c.find("td", "tr table") orelse c.find("th", "tr table")) |depth| try c.popTo(depth);
        }
        if (std.ascii.eqlIgnoreCase(name, "a")) {
            if (c.link_at) |depth| try c.popTo(depth);
        }
        try c.flush();
        const skip = c.skipping() or listed(skipped, name);
        const is_link = std.ascii.eqlIgnoreCase(name, "a") and !skip;
        if (is_link) {
            c.link_at = c.stack.items.len;
            var href: std.ArrayList(u8) = .empty;
            try unescape(c.arena, &href, tag.href orelse "", true);
            c.href = href.items;
        }
        try c.element(name);
        if (listed(voids, name)) return;
        if (c.stack.items.len >= max_open) return error.NestingDepth;
        try c.stack.append(c.arena, .{ .name = name, .skip = skip });
    }

    fn endTag(c: *Converter, name: Bytes) !void {
        if (std.ascii.eqlIgnoreCase(name, "body") or std.ascii.eqlIgnoreCase(name, "html")) return;
        if (std.ascii.eqlIgnoreCase(name, "br")) return c.startTag(.{ .name = "br", .href = null, .end = 0 });
        if (c.find(name, "")) |depth| {
            try c.popTo(depth);
        } else if (std.ascii.eqlIgnoreCase(name, "p")) {
            // A stray </p> is an empty paragraph to the parser.
            try c.startTag(.{ .name = "p", .href = null, .end = 0 });
            if (c.find("p", "")) |depth| try c.popTo(depth);
        }
    }

    fn characters(c: *Converter, bytes: Bytes, decode: bool) Allocator.Error!void {
        if (bytes.len == 0 or c.skipping()) return;
        if (!c.in_body and c.stack.items.len == 0 and std.mem.findNone(u8, bytes, " \t\n\x0c\r") != null) try c.enterBody();
        if (decode) try unescape(c.arena, &c.pending, bytes, false) else try c.pending.appendSlice(c.arena, bytes);
    }
};

/// The result lives in `arena`, as does what is needed to make it.
pub fn html2Text(arena: Allocator, html: Bytes) error{ OutOfMemory, NestingDepth }!Bytes {
    // Like the parser: CR LF and CR are LF.
    var input: std.ArrayList(u8) = try .initCapacity(arena, html.len);
    for (html, 0..) |b, i| {
        if (b == '\r') {
            if (i + 1 >= html.len or html[i + 1] != '\n') input.appendAssumeCapacity('\n');
        } else if (b != 0) input.appendAssumeCapacity(b);
    }
    const source = input.items;
    var c: Converter = .{ .arena = arena };
    var i: usize = 0;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, source, i, '<')) |open| {
        const rest = source[open..];
        const closing = rest.len > 2 and rest[1] == '/';
        const start: usize = if (closing) 2 else 1;
        const letter = rest.len > start and std.ascii.isAlphabetic(rest[start]);
        const declaration = rest.len > 1 and (rest[1] == '!' or rest[1] == '?' or (closing and !letter));
        if (!letter and !declaration) {
            i = open + 1;
            continue;
        }
        try c.characters(source[from..open], true);
        if (std.mem.startsWith(u8, rest, "<!--")) {
            // A comment parts two text nodes.
            try c.flush();
            i = if (std.mem.findPos(u8, source, open + 4, "-->")) |end| end + 3 else source.len;
        } else if (declaration) {
            try c.flush();
            i = if (std.mem.findScalarPos(u8, source, open + 2, '>')) |end| end + 1 else source.len;
        } else if (readTag(source, open + start)) |tag| {
            i = tag.end;
            if (closing) {
                try c.endTag(tag.name);
            } else {
                try c.startTag(tag);
                if (listed(raw_text, tag.name)) {
                    var end = i;
                    while (std.mem.findPos(u8, source, end, "</")) |at| {
                        const after = source[at + 2 ..];
                        if (after.len > tag.name.len and std.ascii.startsWithIgnoreCase(after, tag.name) and
                            std.mem.findScalar(u8, " \t\n\x0c/>", after[tag.name.len]) != null) break;
                        end = at + 2;
                    } else end = source.len;
                    const close = std.mem.findPos(u8, source, end, "</") orelse source.len;
                    try c.characters(source[i..close], listed("textarea title", tag.name));
                    i = close;
                }
            }
        } else i = source.len;
        from = i;
    }
    try c.characters(source[from..], true);
    try c.popTo(0);
    return text.trim(c.out.items);
}
