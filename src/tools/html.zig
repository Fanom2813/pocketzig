// Partial port of: tools/picker/excerpt_modifier.go (missing: HTML5 tree repair outside editor fragments)
const std = @import("std");
const text = @import("text.zig");
const names = @import("entities.zig").names;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

fn named(key: Bytes) ?Bytes {
    var entries: []const @TypeOf(names[0]) = &names;
    while (entries.len > 0) {
        const mid = entries.len / 2;
        switch (std.mem.order(u8, key, entries[mid][0])) {
            .eq => return entries[mid][1],
            .lt => entries = entries[0..mid],
            .gt => entries = entries[mid + 1 ..],
        }
    }
    return null;
}

fn entity(arena: Allocator, output: *std.ArrayList(u8), input: Bytes) !usize {
    var end: usize = 0;
    if (std.mem.startsWith(u8, input, "#")) {
        end = 1;
        const hex = end < input.len and std.ascii.toLower(input[end]) == 'x';
        if (hex) end += 1;
        const start = end;
        while (end < input.len and (if (hex) std.ascii.isHex(input[end]) else std.ascii.isDigit(input[end]))) end += 1;
        if (end == start) return 0;
        var code = std.fmt.parseInt(u32, input[start..end], if (hex) 16 else 10) catch 0xfffd;
        if (code == 0 or code > 0x10ffff) code = 0xfffd;
        const win = [_]u32{ 0x20ac, 129, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 141, 0x17d, 143, 144, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 157, 0x17e, 0x178 };
        if (code >= 128 and code < 160) code = win[code - 128];
        try text.append(arena, output, code);
        if (end < input.len and input[end] == ';') end += 1;
        return end;
    }
    while (end < input.len and end < 32 and std.ascii.isAlphanumeric(input[end])) end += 1;
    if (end < input.len and input[end] == ';') end += 1;
    while (end > 0) {
        if (named(input[0..end])) |value| {
            try output.appendSlice(arena, value);
            return end;
        }
        end = @min(end - 1, 6);
    }
    return 0;
}

fn listed(words: Bytes, name: Bytes) bool {
    var it = std.mem.splitScalar(u8, words, ' ');
    while (it.next()) |word| if (std.ascii.eqlIgnoreCase(word, name)) return true;
    return false;
}
fn tagEnd(input: Bytes, start: usize) ?usize {
    var quote: u8 = 0;
    for (input[start..], start..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;
        } else if (byte == '"' or byte == '\'') {
            quote = byte;
        } else if (byte == '>') return index;
    }
    return null;
}
fn closes(input: Bytes, name: Bytes) bool {
    const end = name.len + 2;
    return input.len > end and std.mem.startsWith(u8, input, "</") and
        std.ascii.eqlIgnoreCase(input[2..end], name) and (input[end] == '>' or std.ascii.isWhitespace(input[end]));
}

const excluded = "head style script iframe embed applet object svg img picture dialog template button form textarea input select option";
const inlines = "a abbr acronym b bdo big br button cite code em i label q small span strong strike sub sup time";
const voids = "area base br col embed hr img input link meta param source track wbr";
const headings = "h1 h2 h3 h4 h5 h6";
const table_parts = "caption col colgroup tbody td tfoot th thead tr";
const closes_paragraph = "address article aside blockquote center details dialog dir div dl fieldset figcaption figure footer header hgroup main menu nav ol p search section summary ul pre listing li dd dt";
const same = std.ascii.eqlIgnoreCase;
const max_open = 510;

const Element = struct {
    name: Bytes,
    block: bool,
    skip: bool,
};

const Fragment = struct {
    arena: Allocator,
    limit: usize,
    stack: std.ArrayList(Element) = .empty,
    output: std.ArrayList(u8) = .empty,
    before_body: bool = true,

    fn skipping(self: *const Fragment) bool {
        return self.stack.items.len != 0 and self.stack.items[self.stack.items.len - 1].skip;
    }

    fn space(self: *Fragment) !void {
        if (!std.mem.endsWith(u8, self.output.items, " ")) try self.output.append(self.arena, ' ');
    }

    // End tags outside their scope create no node. Table end tags can close
    // through cells, but ordinary end tags cannot reach across cell boundaries.
    fn find(self: *const Fragment, name: Bytes) ?usize {
        var depth = self.stack.items.len;
        while (depth > 0) {
            depth -= 1;
            const open = self.stack.items[depth].name;
            if (same(open, name) or (listed(headings, name) and listed(headings, open))) return depth;
            if (same(open, "table")) break;
            if (listed("td th caption", open) and !listed(table_parts ++ " table", name)) break;
            if (same(name, "li") and listed("ol ul", open)) break;
            if (same(name, "p") and same(open, "button")) break;
            if (listed(inlines, name) and !listed(inlines, open)) break;
        }
        return null;
    }

    fn popTo(self: *Fragment, depth: usize) !void {
        while (self.stack.items.len > depth) {
            const element = self.stack.pop().?; // Longer than depth, so not empty.
            if (element.block) try self.space();
        }
    }

    fn endTag(self: *Fragment, name: Bytes) !void {
        if (self.before_body) {
            if (!listed("body html br", name)) return;
            self.before_body = false;
        }
        if (self.find(name)) |depth| {
            try self.popTo(depth);
        } else if (same(name, "p") and !self.skipping()) {
            // The HTML parser inserts an empty paragraph for a stray </p>.
            try self.space();
        }
    }

    fn startTag(self: *Fragment, name: Bytes, self_closed: bool) !void {
        if (listed("head html", name)) return;
        if (self.before_body and listed("base basefont bgsound link meta noframes noscript script style template title", name)) return;
        self.before_body = false;
        if (same(name, "body")) return;
        if (listed(table_parts, name) and self.find("table") == null) return;
        if (listed(closes_paragraph, name) or listed(headings, name)) {
            if (self.find("p")) |depth| try self.popTo(depth);
        }
        if (listed("li tr option", name)) {
            if (self.find(name)) |depth| try self.popTo(depth);
        }
        if (listed("td th", name)) {
            if (self.find("td") orelse self.find("th")) |depth| try self.popTo(depth);
        }
        if (listed(headings, name) and self.stack.items.len > 0 and listed(headings, self.stack.items[self.stack.items.len - 1].name))
            try self.popTo(self.stack.items.len - 1);
        const hidden = self.skipping() or listed(excluded, name);
        const block = !hidden and !listed(inlines, name);
        if (block) try self.space();
        // Go's html.Parse fails past 512 open elements, html and body included. It also bounds the scans of `find`.
        if (self.stack.items.len >= max_open) return error.NestingDepth;
        if (listed(voids, name) or (same(name, "svg") and self_closed)) return;
        // PocketBase checks byte length on entry to each element. It still
        // visits text siblings, then truncates the final text by rune count.
        try self.stack.append(self.arena, .{
            .name = name,
            .block = block,
            .skip = hidden or self.output.items.len > self.limit +| 2,
        });
    }

    fn appendText(self: *Fragment, bytes: Bytes) !void {
        if (self.skipping()) return;
        for (bytes) |byte| {
            switch (byte) {
                0 => continue,
                ' ', '\t', '\n', '\r', 12 => try self.space(),
                else => {
                    self.before_body = false;
                    try self.output.append(self.arena, byte);
                },
            }
        }
    }
};

/// Returned text belongs to the request arena.
pub fn plain(arena: Allocator, input: Bytes, max: usize) !Bytes {
    const source = try text.clean(arena, input);
    var fragment: Fragment = .{ .arena = arena, .limit = max };
    // html.Parse always creates an outer html element. Its leading space
    // counts for the byte cutoff, even though TrimSpace removes it later.
    try fragment.space();
    var raw: ?Bytes = null;
    var decoded: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < source.len) {
        const rest = source[index..];
        if (raw) |name| {
            if (!same(name, "plaintext") and closes(rest, name)) raw = null;
        }
        if (raw == null and rest[0] == '<' and rest.len > 1) {
            if (std.mem.startsWith(u8, rest, "<!--")) {
                index = (std.mem.findPos(u8, source, index + 4, "-->") orelse break) + 3;
                continue;
            }
            const close = rest[1] == '/';
            const start: usize = if (close) 2 else 1;
            if (rest[1] == '!' or rest[1] == '?' or (rest.len > start and std.ascii.isAlphabetic(rest[start]))) {
                const end = tagEnd(rest, start) orelse break;
                const tag = rest[start..end];
                const name = tag[0 .. std.mem.findAny(u8, tag, " \t\r\n\x0c/") orelse tag.len];
                index += end + 1;
                if (rest[1] == '!' or rest[1] == '?') continue;
                if (close) {
                    try fragment.endTag(name);
                } else {
                    if (listed("script style iframe textarea title xmp noembed noframes noscript plaintext", name)) raw = name;
                    try fragment.startTag(name, std.mem.endsWith(u8, tag, "/"));
                }
                continue;
            }
        }
        index += 1;
        if (fragment.skipping() or (fragment.before_body and raw != null)) continue;
        // `raw.?` is only reached when raw is not null.
        if (rest[0] == '&' and (raw == null or listed("title textarea", raw.?))) {
            decoded.clearRetainingCapacity();
            const consumed = try entity(arena, &decoded, rest[1..]);
            if (consumed > 0) {
                index += consumed;
                try fragment.appendText(decoded.items);
                continue;
            }
        }
        try fragment.appendText(rest[0..1]);
    }
    return text.trim(fragment.output.items);
}

test "editor fragments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("A&B © 😀", try plain(allocator, "<p title='a>b'>A&amp;<b>B</b></p><!-- > -->&copy; &#x1f600;", 100));
    try std.testing.expectEqualStrings("ab c�", try plain(allocator, "a<img><input><script>if (a < b) '<style>'</script>b<hr><b>c\xff", 100));
    try std.testing.expectEqualStrings("open", try plain(allocator, "<div>open<style>hidden", 100));
}

test "elements nested as deep as Go allows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var input: std.ArrayList(u8) = .empty;
    for (0..max_open) |_| try input.appendSlice(allocator, "<div>");
    try input.appendSlice(allocator, "x");
    try std.testing.expectEqualStrings("x", try plain(allocator, input.items, 100));
    for ([_]Bytes{ "<div>", "<br>" }) |tag| {
        const deeper = try std.mem.concat(allocator, u8, &.{ input.items, tag });
        try std.testing.expectError(error.NestingDepth, plain(allocator, deeper, 100));
    }
}
