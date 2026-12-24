// Partial port of: tools/tokenizer/tokenizer.go (missing: formatted error text)
const std = @import("std");
const Bytes = []const u8;
pub const Tokenizer = struct {
    input: Bytes,
    separators: Bytes = ",",
    keep_separator: bool = false,
    keep_empty: bool = false,
    ignore_parenthesis: bool = false,

    /// Repairs malformed input once. Returned slices borrow the input or arena.
    pub fn init(arena: std.mem.Allocator, input: Bytes) !Tokenizer {
        return .{ .input = try @import("text.zig").clean(arena, input) };
    }
    /// For direct struct initialization, input must be valid UTF-8.
    pub fn scan(self: *Tokenizer) !?Bytes {
        while (self.input.len > 0 and self.input[0] != 0) {
            const source = self.input;
            var depth: usize = 0;
            var quote: u8 = 0;
            var index: usize = 0;
            var first: ?usize = null;
            var last: usize = 0;
            while (index < source.len) {
                const byte = source[index];
                const width = std.unicode.utf8ByteSequenceLength(byte) catch return error.InvalidUtf8;
                if (width > source.len - index) return error.InvalidUtf8;
                const ch = source[index..][0..width];
                if (width > 1 and !std.unicode.utf8ValidateSlice(ch)) return error.InvalidUtf8;
                const start = index;
                index += width;
                if (byte == 0) break;
                if (start == 0 or source[start - 1] != '\\') {
                    if (quote != 0) {
                        if (quote == byte) quote = 0;
                    } else if (byte == '"' or byte == '\'' or byte == 96) {
                        quote = byte;
                    } else if (!self.ignore_parenthesis) {
                        if (byte == '(') depth += 1;
                        if (byte == ')' and depth > 0) depth -= 1;
                    }
                }
                const sep = std.mem.find(u8, self.separators, ch) != null;
                const end = sep and depth == 0 and quote == 0;
                if (end and !self.keep_separator) break;
                if (sep or std.mem.find(u8, "\t\n\x0b\x0c\r \u{85}\u{a0}", ch) == null) {
                    if (first == null) first = start;
                    last = index;
                }
                if (end) break;
            }
            self.input = source[index..];
            if (depth != 0 or quote != 0) return error.Unbalanced;
            if (first != null or self.keep_empty) return source[first orelse 0 .. last];
        }
        return null;
    }
    /// For malformed input use an arena. Otherwise caller frees the outer slice.
    pub fn scanAll(self: *Tokenizer, allocator: std.mem.Allocator) ![]Bytes {
        self.input = try @import("text.zig").clean(allocator, self.input);
        var items: std.ArrayList(Bytes) = .empty;
        errdefer items.deinit(allocator);
        while (try self.scan()) |source| try items.append(allocator, source);
        return items.toOwnedSlice(allocator);
    }
};
test "Scan" {
    var tokenizer: Tokenizer = .{ .input = "abc, 123.456, (abc)" };
    for ([_]Bytes{ "abc", "123.456", "(abc)" }) |s| try std.testing.expectEqualStrings(s, (try tokenizer.scan()).?);
    try std.testing.expect(try tokenizer.scan() == null);
}
test "empty string" {
    var tokenizer: Tokenizer = .{ .input = "", .separators = ",", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{};
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "unbalanced parenthesis" {
    var tokenizer: Tokenizer = .{ .input = "(a,b() c", .separators = ",", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    try std.testing.expectError(error.Unbalanced, tokenizer.scanAll(std.testing.allocator));
}
test "unmatching quotes" {
    var tokenizer: Tokenizer = .{ .input = "'asd\"", .separators = ",", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    try std.testing.expectError(error.Unbalanced, tokenizer.scanAll(std.testing.allocator));
}
test "no separators" {
    var tokenizer: Tokenizer = .{ .input = "a, b, c, d, e 123, \"abc\"", .separators = "", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{"a, b, c, d, e 123, \"abc\""};
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "default separators" {
    var tokenizer: Tokenizer = .{ .input = "a, b , c  , d e  , \"a,b,  c  \" , ,, ,\t  (123, 456)\n\t\t\t", .separators = ",", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{ "a", "b", "c", "d e", "\"a,b,  c  \"", "(123, 456)" };
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "keep separators" {
    var tokenizer: Tokenizer = .{ .input = "a, b, c, d  e, \"a,b,  c  \",\t(123, 456)", .separators = ", ", .keep_separator = true, .keep_empty = true, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{ "a,", " ", "b,", " ", "c,", " ", "d ", " ", "e,", " ", "\"a,b,  c  \",", "(123, 456)" };
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "custom separators" {
    var tokenizer: Tokenizer = .{ .input = "a | b c  d &(e + f) &  \"g & h\" & & &", .separators = "|&", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{ "a", "b c  d", "(e + f)", "\"g & h\"" };
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "ignoring parenthesis" {
    var tokenizer: Tokenizer = .{ .input = "a, b, (c,d)", .separators = ",", .keep_separator = false, .keep_empty = false, .ignore_parenthesis = true };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{ "a", "b", "(c", "d)" };
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}
test "keep empty tokens" {
    var tokenizer: Tokenizer = .{ .input = "a, b, (c, d), ,, , e, , f", .separators = ",", .keep_separator = false, .keep_empty = true, .ignore_parenthesis = false };
    const tokens = try tokenizer.scanAll(std.testing.allocator);
    defer std.testing.allocator.free(tokens);
    const expected = [_]Bytes{ "a", "b", "(c, d)", "", "", "", "e", "", "f" };
    try std.testing.expect(tokens.len == expected.len);
    for (tokens, expected) |a, b| try std.testing.expectEqualStrings(b, a);
}

test "factory defaults and trim cutset" {
    var tokenizer: Tokenizer = .{ .input = "test" };
    try std.testing.expect(!tokenizer.keep_separator and !tokenizer.keep_empty and !tokenizer.ignore_parenthesis);
    try std.testing.expectEqualStrings(",", tokenizer.separators);
    try std.testing.expectEqualStrings("test", (try tokenizer.scan()).?);
    const all = "\t\n\x0b\x0c\r \u{85}\u{a0}";
    tokenizer.input = all ++ "x" ++ all;
    try std.testing.expectEqualStrings("x", (try tokenizer.scan()).?);
    const custom = "\n\x0b\x0c\u{85}\u{a0}";
    tokenizer.input = custom ++ "x" ++ custom ++ " ";
    tokenizer.separators = "\t \r,";
    try std.testing.expectEqualStrings("x", (try tokenizer.scan()).?);
}

test "malformed UTF-8 replaces each invalid byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tokens = try Tokenizer.init(arena.allocator(), "a\xc3,\xff\xed\xa0\x80");
    try std.testing.expectEqualStrings("a�", (try tokens.scan()).?);
    try std.testing.expectEqualStrings("����", (try tokens.scan()).?);
}

test "scanAll frees all it takes when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var tokens: Tokenizer = .{ .input = "a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t" };
            gpa.free(try tokens.scanAll(gpa));
        }
    }.run, .{});
}
