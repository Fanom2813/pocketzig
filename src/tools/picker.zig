// Partial port of: tools/picker/pick.go, modifiers.go, excerpt_modifier.go (missing: HTML5 tree repair outside editor fragments)
const std = @import("std");
const json = @import("json.zig");
const Tokenizer = @import("tokenizer.zig").Tokenizer;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = json.Value;
pub const Modifier = struct {
    state: ?*anyopaque = null,
    apply: *const fn (?*anyopaque, Allocator, Value) anyerror!Value,
};
pub const Factory = *const fn (Allocator, []const Bytes) anyerror!Modifier;
pub const Registry = std.StringArrayHashMapUnmanaged(Factory);
const Operation = union(enum) { excerpt: Excerpt, custom: Modifier };
const Field = struct { path: Bytes, modifier: ?Operation };
fn operation(arena: Allocator, registry: Registry, expression: Bytes) !Operation {
    var tokens: Tokenizer = .{ .input = expression, .separators = "(), ", .ignore_parenthesis = true };
    const name = try tokens.scan() orelse return error.InvalidModifier;
    if (registry.get(name)) |factory| return .{ .custom = try factory(arena, try tokens.scanAll(arena)) };
    return .{ .excerpt = try Excerpt.parse(expression) };
}
fn eq(left: Bytes, right: Bytes) bool {
    return std.mem.eql(u8, left, right);
}

/// The result borrows unchanged values. All new containers belong to arena.
pub fn pick(arena: Allocator, value: Value, raw: Bytes, search_result: bool) !Value {
    return pickWith(arena, value, raw, search_result, .empty);
}
pub fn pickWith(arena: Allocator, value: Value, raw: Bytes, search_result: bool, registry: Registry) !Value {
    var tokens: Tokenizer = .{ .input = try @import("text.zig").clean(arena, raw) };
    var fields: std.ArrayList(Field) = .empty;
    while (try tokens.scan()) |s| {
        const end = std.mem.findScalar(u8, s, ':') orelse s.len;
        try fields.append(arena, .{ .path = s[0..end], .modifier = if (end == s.len) null else try operation(arena, registry, s[end + 1 ..]) });
    }
    if (!search_result or value != .object) return select(arena, value, fields.items);
    var result: Value = .{ .object = .empty };
    for (value.object.keys(), value.object.values()) |key, item| {
        try result.object.put(arena, key, if (eq(key, "items")) try select(arena, item, fields.items) else item);
    }
    return result;
}
/// The names of a `?fields=` that only names members, such as "id,title" or "*". Null for paths and modifiers, for
/// what the tokenizer treats in a special way, and for no names at all.
pub fn plainNames(arena: Allocator, raw: Bytes) Allocator.Error!?[]const Bytes {
    for (raw) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "_@*, ", b) == null) return null;
    var names: std.ArrayList(Bytes) = .empty;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " ");
        if (name.len > 0) try names.append(arena, name);
    }
    return if (names.items.len > 0) names.items else null;
}
fn select(allocator: Allocator, value: Value, fields: []const Field) error{ OutOfMemory, InvalidModifierData }!Value {
    if (fields.len == 0) return value;
    if (value == .array and value.array.len > 0 and value.array[0] == .object) {
        const items = try allocator.alloc(Value, value.array.len);
        for (items, value.array) |*out, item| out.* = try select(allocator, item, fields);
        return .{ .array = items };
    }
    if (value != .object) return value;
    var result: Value = .{ .object = .empty };
    var children: std.ArrayList(Field) = .empty;
    for (value.object.keys(), value.object.values()) |key, item| {
        children.clearRetainingCapacity();
        var exact: ?Field = null;
        var wildcard: ?Field = null;
        for (fields) |field_spec| {
            if (eq(field_spec.path, "*")) wildcard = field_spec;
            if (eq(field_spec.path, key)) {
                exact = field_spec;
            } else if (field_spec.path.len > key.len and field_spec.path[key.len] == '.' and std.mem.startsWith(u8, field_spec.path, key)) {
                try children.append(allocator, .{ .path = field_spec.path[key.len + 1 ..], .modifier = field_spec.modifier });
            }
        }
        if (exact == null and children.items.len != 0) {
            try result.object.put(allocator, key, try select(allocator, item, children.items));
            continue;
        }
        const field = exact orelse wildcard orelse continue;
        var picked = item;
        if (field.modifier) |mod| {
            const modified: anyerror!Value = switch (mod) {
                .excerpt => |excerpt| excerpt.apply(allocator, item),
                .custom => |custom| custom.apply(custom.state, allocator, item),
            };
            picked = modified catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidModifierData,
            };
        }
        try result.object.put(allocator, key, picked);
    }
    return result;
}
const Excerpt = struct {
    max: usize,
    ellipsis: bool,
    fn parse(source: Bytes) !Excerpt {
        var tokens: Tokenizer = .{ .input = source, .separators = "(), ", .ignore_parenthesis = true };
        if (!eq(try tokens.scan() orelse return error.InvalidModifier, "excerpt")) return error.InvalidModifier;
        const limit = std.fmt.parseInt(usize, try tokens.scan() orelse return error.InvalidModifier, 10) catch return error.InvalidModifier;
        const flag = try tokens.scan() orelse "";
        if (limit == 0 or try tokens.scan() != null) return error.InvalidModifier;
        const ellipsis = for ([_]Bytes{ "true", "t", "1" }) |yes| {
            if (std.ascii.eqlIgnoreCase(flag, yes)) break true;
        } else false;
        return .{ .max = limit, .ellipsis = ellipsis };
    }
    fn apply(self: Excerpt, allocator: Allocator, value: Value) !Value {
        return if (value == .string) .{ .string = try self.modify(allocator, value.string) } else value;
    }
    fn modify(self: Excerpt, allocator: Allocator, source: Bytes) !Bytes {
        const plain = try @import("html.zig").plain(allocator, source, self.max);
        var count: usize = 0;
        for (plain, 0..) |b, j| {
            if (b & 0xc0 == 0x80) continue;
            if (count == self.max) {
                const prefix = @import("text.zig").trim(plain[0..j]);
                return if (self.ellipsis) try std.mem.concat(allocator, u8, &.{ prefix, "..." }) else prefix;
            }
            count += 1;
        }
        return plain;
    }
};

test "PickFields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { Bytes, Bytes, ?Bytes, bool }{
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\"}", "", "{\"a\":1,\"b\":2,\"c\":\"test\"}", false },
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\"}", "missing", "{}", false },
        .{ "\"test\"", "a,b,test", "\"test\"", false },
        .{ "[\"a\",\"b\",\"test\"]", "a,test", "[\"a\",\"b\",\"test\"]", false },
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\"}", "missing", "{}", false },
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\"}", "a,  c  ,missing", "{\"a\":1,\"c\":\"test\"}", false },
        .{ "[{\"a\":11,\"b\":11,\"c\":\"test1\"},{\"a\":22,\"b\":22,\"c\":\"\"}]", "a,  c  ,missing", "[{\"a\":11,\"c\":\"test1\"},{\"a\":22,\"c\":\"�\"}]", false },
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\",\"anySlice\":[{\"A\":[1,2,3],\"B\":[\"1\",\"2\",3],\"C\":\"test\",\"D\":{\"DA\":1,\"DB\":2}},{\"A\":\"test\"}],\"mapSlice\":[{\"A\":[1,2,3],\"B\":[\"1\",\"2\",3],\"C\":\"test\",\"D\":[{\"DA\":1}]},{\"B\":[\"1\",\"2\",3],\"D\":[{\"DA\":2},{\"DA\":3},{\"DB\":4}]}],\"fullMap\":[{\"A\":[1,2,3],\"B\":[\"1\",\"2\",3],\"C\":\"test\"},{\"B\":[\"1\",\"2\",3],\"D\":[{\"DA\":2},{\"DA\":3}]}]}", "a, c, anySlice.A, mapSlice.C, mapSlice.D.DA, anySlice.D,fullMap", "{\"a\":1,\"anySlice\":[{\"A\":[1,2,3],\"D\":{\"DA\":1,\"DB\":2}},{\"A\":\"test\"}],\"c\":\"test\",\"fullMap\":[{\"A\":[1,2,3],\"B\":[\"1\",\"2\",3],\"C\":\"test\"},{\"B\":[\"1\",\"2\",3],\"D\":[{\"DA\":2},{\"DA\":3}]}],\"mapSlice\":[{\"C\":\"test\",\"D\":[{\"DA\":1}]},{\"D\":[{\"DA\":2},{\"DA\":3},{}]}]}", false },
        .{ "{\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30,\"items\":[{\"a\":11,\"b\":11,\"c\":\"test1\"},{\"a\":22,\"b\":22,\"c\":\"test2\"}]}", "a,c,missing", "{\"items\":[{\"a\":11,\"c\":\"test1\"},{\"a\":22,\"c\":\"test2\"}],\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30}", true },
        .{ "{\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30,\"items\":[{\"a\":11,\"b\":11,\"c\":\"test1\"},{\"a\":22,\"b\":22,\"c\":\"test2\"}]}", "a,c", "{\"items\":[{\"a\":11,\"c\":\"test1\"},{\"a\":22,\"c\":\"test2\"}],\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30}", true },
        .{ "{\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30,\"items\":[{\"a\":11,\"b\":11,\"c\":\"test1\"},{\"a\":22,\"b\":22,\"c\":\"test2\"}]}", "*", "{\"items\":[{\"a\":11,\"b\":11,\"c\":\"test1\"},{\"a\":22,\"b\":22,\"c\":\"test2\"}],\"page\":1,\"perPage\":10,\"totalItems\":20,\"totalPages\":30}", true },
        .{ "{\"id\":\"123\",\"title\":\"lorem\",\"rel\":{\"id\":\"456\",\"title\":\"rel_title\"}}", "*,rel.id", "{\"id\":\"123\",\"rel\":{\"id\":\"456\"},\"title\":\"lorem\"}", false },
        .{ "{\"id\":\"123\",\"title\":\"lorem\",\"rel\":{\"id\":\"456\",\"title\":\"rel_title\",\"sub\":{\"id\":\"789\",\"title\":\"sub_title\"}}}", "id,rel.*", "{\"id\":\"123\",\"rel\":{\"id\":\"456\",\"sub\":{\"id\":\"789\",\"title\":\"sub_title\"},\"title\":\"rel_title\"}}", false },
        .{ "{\"id\":\"123\",\"title\":\"lorem\",\"rel\":{\"id\":\"456\",\"title\":\"rel_title\",\"sub\":{\"id\":\"789\",\"title\":\"sub_title\"}}}", "id,rel.*,rel.sub.id", "{\"id\":\"123\",\"rel\":{\"id\":\"456\",\"sub\":{\"id\":\"789\"},\"title\":\"rel_title\"}}", false },
        .{ "{\"a\":1}", "*:broken", null, false },
        .{ "{\"a\":1,\"b\":2,\"c\":\"test\"}", "*:excerpt", null, false },
        .{ "{\"id\":\"123\",\"title\":\"lorem\",\"rel\":{\"id\":\"456\",\"title\":\"<p>rel_title</p>\",\"sub\":{\"id\":\"789\",\"title\":\"sub_title\"}}}", "*:excerpt(2),rel.title:excerpt(3, true)", "{\"id\":\"12\",\"rel\":{\"title\":\"rel...\"},\"title\":\"lo\"}", false },
        .{ "{\"a\":\"\",\"b\":{\"a\":2}}", "a, b", "{\"a\":\"test�\",\"b\":{\"a\":2}}", false },
    };
    for (cases, 0..) |tc, i| {
        var value = try json.parse(allocator, tc[0], .{ .allow_invalid_utf8 = false });
        if (i == 6) {
            const items = try allocator.dupe(Value, value.array);
            try items[1].object.put(allocator, "c", .{ .string = "\xc3" });
            value.array = items;
        }
        if (i == 17) {
            try value.object.put(allocator, "a", .{ .string = "test\xc3" });
            try value.object.put(allocator, "b", try json.parse(allocator, "{\"a\":1,\"a\":2}", .{ .allow_invalid_utf8 = false }));
        }
        if (tc[2]) |expected| {
            const result = try pick(allocator, value, tc[1], tc[3]);
            var out = std.Io.Writer.Allocating.init(allocator);
            try @import("types/json.zig").write(allocator, result, &out.writer);
            try std.testing.expectEqualStrings(expected, out.written());
        } else if (i == 14) {
            const Broken = struct {
                fn create(_: Allocator, _: []const Bytes) !Modifier {
                    return .{ .apply = fail };
                }
                fn fail(_: ?*anyopaque, _: Allocator, _: Value) !Value {
                    return error.TestError;
                }
            };
            var registry: Registry = .empty;
            try registry.put(allocator, "broken", Broken.create);
            try std.testing.expectError(error.InvalidModifierData, pickWith(allocator, value, tc[1], tc[3], registry));
        } else try std.testing.expectError(error.InvalidModifier, pick(allocator, value, tc[1], tc[3]));
    }
}
test "Excerpt argument checks, HTML and rune lengths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]Bytes{ "excerpt", "excerpt(12,false,something)", "excerpt(something)", "excerpt(-1)", "excerpt(0)" }) |s|
        try std.testing.expectError(error.InvalidModifier, Excerpt.parse(s));
    for ([_]Bytes{ "excerpt(12)", "excerpt(12,something)", "excerpt(12,t)" }, 0..) |s, i| {
        const m = try Excerpt.parse(s);
        try std.testing.expect(m.max == 12 and m.ellipsis == (i == 2));
    }
    const html = " <script>var a = 123;</script>   <p>Hello</p><div id=\"test_id\">t   est<b>12\n\t3</b><span>456</span></div><span>word <b>7</b> 89<span>!<b>?</b><b> a </b><b>b </b>c</span>#<h1>title</h1>";
    const plain = "Hello t est12 3456 word 7 89!? a b c# title";
    for ([_]bool{ false, true }) |flag| {
        for ([_]usize{ 2, plain.len, plain.len + 5 }) |n| {
            const m: Excerpt = .{ .max = n, .ellipsis = flag };
            try std.testing.expectEqualStrings(if (n > 2) plain else if (flag) "He..." else "He", try m.modify(allocator, html));
        }
    }
    try std.testing.expectEqualStrings("аб в", try (try Excerpt.parse("excerpt(4,t)")).modify(allocator, "аб\nв "));
    try std.testing.expectEqualStrings("аб...", try (try Excerpt.parse("excerpt(3,t)")).modify(allocator, "аб\nв "));
}
