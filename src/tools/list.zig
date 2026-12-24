// Partial port of: tools/list/list.go (missing: regex cache, non-JSON casts; standard slice operations left to callers)
const std = @import("std");
const json = @import("json.zig");
const Regexp = @import("regexp/Regexp.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub fn matches(allocator: Allocator, item: Bytes, fields: []const Bytes) !bool {
    for (fields) |field| {
        if (field.len >= 2 and field[0] == '^' and field[field.len - 1] == '$') {
            var re = Regexp.compile(allocator, field) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer re.deinit();
            if (try re.isMatch(allocator, item)) return true;
        } else if (std.mem.eql(u8, item, field)) return true;
    }
    return false;
}
const Set = std.StringArrayHashMapUnmanaged(void);
fn insert(allocator: Allocator, set: *Set, value: json.Value) !void {
    const s: Bytes = switch (value) {
        .null, .array, .object => return,
        .string => value.string,
        .bool => if (value.bool) "true" else "false",
        .integer => try std.fmt.allocPrint(allocator, "{d}", .{value.integer}),
        .float => try std.fmt.allocPrint(allocator, "{d}", .{value.float}),
    };
    if (s.len > 0) try set.put(allocator, s, {});
}

/// Request arena owns the slice. Existing strings borrow their input.
pub fn uniqueStrings(allocator: Allocator, value: json.Value) ![]const Bytes {
    var set: Set = .empty;
    if (value == .array) {
        for (value.array) |item| try insert(allocator, &set, item);
    } else if (value == .string and std.mem.findScalar(u8, value.string, '[') != null) {
        const parsed: json.Value = json.parse(allocator, value.string, .strict) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        };
        if (parsed == .array) {
            for (parsed.array) |item| {
                if (item != .string and item != .null) {
                    try insert(allocator, &set, value);
                    break;
                }
                try insert(allocator, &set, item);
            }
        } else try insert(allocator, &set, value);
    } else try insert(allocator, &set, value);
    return set.keys();
}

test "ToUniqueStringSlice and nonzero unique strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { Bytes, []const Bytes }{
        .{ "null", &.{} },                                              .{ "\"\"", &.{} },                                                                .{ "[]", &.{} },                                                                                           .{ "[\"\"]", &.{} },
        .{ "\"test\"", &.{"test"} },                                    .{ "[1,2,3]", &.{ "1", "2", "3" } },                                              .{ "[0,1,\"test\",\"\"]", &.{ "0", "1", "test" } },                                                        .{ "[\"1\",\"test\"]", &.{ "1", "test" } },
        .{ "[\"test1\",\"test2\",\"test1\"]", &.{ "test1", "test2" } }, .{ "\"[\\\"test1\\\", \\\"test2\\\", \\\"test2\\\"]\"", &.{ "test1", "test2" } }, .{ "[\"test1\",\"\",\"test2\",\"Test2\",\"test1\",\"test3\"]", &.{ "test1", "test2", "Test2", "test3" } },
    };
    for (cases) |case| {
        const got = try uniqueStrings(allocator, try json.parse(allocator, case[0], .strict));
        try std.testing.expect(got.len == case[1].len);
        for (got, case[1]) |actual, want| try std.testing.expectEqualStrings(want, actual);
    }
}
test "ExistInSliceWithRegex" {
    const pattern = "^\\W+$";
    const cases = [_]struct { Bytes, []const Bytes, bool }{
        .{ "", &.{""}, true },                     .{ "", &.{pattern}, false },                  .{ " ", &.{pattern}, true },
        .{ "test", &.{"^\\invalid[+$"}, false },   .{ "test", &.{ pattern, "test" }, true },     .{ pattern, &.{ pattern, "test" }, false },
        .{ "\\W+$", &.{ "\\W+$", "test" }, true }, .{ "!?@", &.{ "\\W+$", "test" }, false },     .{ "!?@", &.{ "^\\W+", "test" }, false },
        .{ "!?@", &.{ pattern, "test" }, true },   .{ "!?@test", &.{ pattern, "test" }, false },
    };
    for (cases) |case| try std.testing.expect(try matches(std.testing.allocator, case[0], case[1]) == case[2]);
}

test "slice membership and subtraction" {
    const strings = [_]struct { Bytes, []const Bytes, bool }{
        .{ "", &.{""}, true },                          .{ "", &.{ "1", "2", "test 123" }, false },
        .{ "test", &.{}, false },                       .{ "test", &.{"TEST"}, false },
        .{ "test", &.{ "1", "2", "test 123" }, false }, .{ "test", &.{ "1", "2", "test" }, true },
    };
    for (strings) |row| try std.testing.expect(try matches(std.testing.allocator, row[0], row[1]) == row[2]);
    const integers = [_]struct { i32, []const i32, bool }{
        .{ 0, &.{}, false },         .{ 0, &.{0}, true },              .{ 4, &.{ 1, 2, 3 }, false },
        .{ 1, &.{ 1, 2, 3 }, true }, .{ -1, &.{ 0, 1, 2, 3 }, false }, .{ -1, &.{ 0, -1, -2, -3, -4 }, true },
    };
    for (integers) |row| try std.testing.expect((std.mem.findScalar(i32, row[1], row[0]) != null) == row[2]);
    const cases = [_]struct { Bytes, Bytes, Bytes }{
        .{ "", "", "" },         .{ "", "1234", "" },         .{ "1234", "", "1234" },
        .{ "1234", "1234", "" }, .{ "12347", "2456", "137" },
    };
    for (cases) |row| {
        var position: usize = 0;
        for (row[0]) |digit| {
            const string: Bytes = &.{digit};
            var excluded = false;
            for (row[1]) |other| {
                if (std.mem.eql(u8, string, &.{other})) excluded = true;
            }
            try std.testing.expect(excluded == (std.mem.findScalar(u8, row[1], digit) != null));
            if (!excluded) {
                try std.testing.expect(position < row[2].len and row[2][position] == digit);
                position += 1;
            }
        }
        try std.testing.expect(position == row[2].len);
    }
}

test "ToChunks via windows" {
    const cases = [_]struct { usize, i32, Bytes }{
        .{ 0, 2, "[]" },                .{ 0, 2, "[]" },            .{ 4, -1, "[[1],[2],[3],[4]]" },
        .{ 4, 0, "[[1],[2],[3],[4]]" }, .{ 4, 2, "[[1,2],[3,4]]" }, .{ 5, 2, "[[1,2],[3,4],[5]]" },
        .{ 5, 10, "[[1,2,3,4,5]]" },
    };
    const values = [_]json.Value{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 }, .{ .integer = 4 }, .{ .integer = 5 } };
    for (cases) |row| {
        const size: usize = @intCast(@max(1, row[1]));
        var windows = std.mem.window(json.Value, values[0..row[0]], size, size);
        var chunks: std.ArrayList(json.Value) = .empty;
        defer chunks.deinit(std.testing.allocator);
        while (windows.next()) |chunk| try chunks.append(std.testing.allocator, .{ .array = chunk });
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try (json.Value{ .array = chunks.items }).write(std.testing.allocator, &out.writer);
        try std.testing.expectEqualStrings(row[2], out.written());
    }
}

test "raw strings retain malformed bytes until JSON output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try uniqueStrings(arena.allocator(), .{ .string = "x\xc3" });
    try std.testing.expectEqualStrings("x\xc3", result[0]);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try json.writeString(&out.writer, result[0]);
    try std.testing.expectEqualStrings("\"x�\"", out.written());
}

test "matches frees all it takes when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            try std.testing.expect(try matches(gpa, "abc", &.{ "x", "^a.+$" }));
        }
    }.run, .{});
}
