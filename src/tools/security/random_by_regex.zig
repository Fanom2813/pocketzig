// Partial port of: tools/security/random_by_regex.go (missing: arbitrary syntax flags, exact operator diagnostics and normalization of equivalent class spellings)
// As in PocketBase, variable lengths make this unsuitable as a standalone secret generator.
const std = @import("std");
const Regexp = @import("../regexp/Regexp.zig");
const syntax = Regexp.syntax;
const secureBytes = @import("random.zig").secureBytes;
const Allocator = std.mem.Allocator;
pub const Flags = enum { perl, posix };
pub const Error = syntax.Error || std.Io.RandomSecureError || error{ UnsupportedOperator, NoRunes };

const Generator = struct {
    io: std.Io,
    /// Random numbers not used yet. One request to the system serves many characters.
    pool: [16]usize = undefined,
    left: usize = 0,
    allocator: Allocator,
    out: std.ArrayList(u8) = .empty,
    scratch: Allocator,
    cached: ?*const syntax.Node = null,
    ranges: std.ArrayList(Range) = .empty,
    total: usize = 0,

    const Range = struct { first: u32, end: usize };
    fn below(generator: *Generator, bound: usize) std.Io.RandomSecureError!usize {
        const skip = (0 -% bound) % bound;
        while (true) {
            if (generator.left == 0) {
                try secureBytes(generator.io, std.mem.asBytes(&generator.pool));
                generator.left = generator.pool.len;
            }
            generator.left -= 1;
            const x = generator.pool[generator.left];
            if (x >= skip) return x % bound;
        }
    }
    fn alphabet(generator: *Generator) Error!u32 {
        return "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"[try generator.below(62)];
    }
    fn range(generator: *Generator, first: u32, last: u32) Error!void {
        generator.total += last - first + 1;
        try generator.ranges.append(generator.scratch, .{ .first = first, .end = generator.total });
    }
    // Go coalesces adjacent single-rune alternatives before drawing uniformly
    // over the union. Overlapping and duplicate ranges count only once.
    fn choose(generator: *Generator, nodes: []const syntax.Node) Error!u32 {
        if (generator.cached != &nodes[0]) {
            generator.cached = &nodes[0];
            generator.ranges.clearRetainingCapacity();
            generator.total = 0;
            var limit: u32 = 0;
            for (nodes) |node| {
                if (node.op == .dot or node.neg or node.insensitive) limit = 0x10ffff;
                limit = @max(limit, node.c);
                for (node.parts) |part| {
                    if (part.neg) limit = 0x10ffff;
                    limit = @max(limit, part.hi);
                    if (part.ranges) |ranges| {
                        if (ranges.len > 0) limit = @max(limit, ranges[ranges.len - 1][1]);
                    }
                }
            }
            var start: ?u32 = null;
            var codepoint: u32 = 0;
            while (codepoint <= limit) : (codepoint += 1) {
                for (nodes) |node| {
                    if (node.matches(codepoint)) {
                        if (start == null) start = codepoint;
                        break;
                    }
                } else if (start) |first| {
                    try generator.range(first, codepoint - 1);
                    start = null;
                }
            }
            if (start) |first| try generator.range(first, limit);
        }
        if (generator.total == 0) return error.NoRunes;
        if (generator.total == 0x110000 or (generator.total == 0x10ffff and generator.ranges.items[0].end == 10)) return generator.alphabet();
        if (nodes.len == 1 and generator.total == 2 and generator.ranges.items.len == 2) {
            const first = generator.ranges.items[0].first;
            const second = generator.ranges.items[1].first;
            if (syntax.fold(first) == second and syntax.fold(second) == first) return first;
        }
        const ticket = try generator.below(generator.total);
        var previous: usize = 0;
        for (generator.ranges.items) |interval| {
            // Less than the number of runes.
            if (ticket < interval.end) return interval.first + @as(u32, @intCast(ticket - previous));
            previous = interval.end;
        }
        return error.NoRunes;
    }
    fn emit(generator: *Generator, codepoint: u32) Error!void {
        var bytes: [4]u8 = undefined;
        // Runes of the expression or of the alphabet, none above 0x10ffff.
        const len = std.unicode.utf8Encode(@intCast(codepoint), &bytes) catch {
            try generator.out.appendSlice(generator.allocator, "�");
            return;
        };
        try generator.out.appendSlice(generator.allocator, bytes[0..len]);
    }
    fn single(node: syntax.Node) bool {
        return node.op == .literal or node.op == .class or node.op == .dot;
    }
    fn sequence(node: *const syntax.Node) []const syntax.Node {
        return if (node.op == .concat) node.children else node[0..1];
    }
    fn samePrefix(left: syntax.Node, right: syntax.Node) bool {
        if (left.op != right.op) return false;
        if (left.op == .repeat) {
            if (left.min != left.max or left.min != right.min or left.max != right.max) return false;
            if (!single(left.children[0])) return false;
            return samePrefix(left.children[0], right.children[0]);
        }
        if (!single(left) or left.c != right.c or left.insensitive != right.insensitive or left.neg != right.neg) return false;
        if (left.parts.len != right.parts.len) return false;
        for (left.parts, right.parts) |lhs, rhs| {
            if (lhs.lo != rhs.lo or lhs.hi != rhs.hi or lhs.neg != rhs.neg) return false;
            if (lhs.ranges) |ranges| {
                const other = rhs.ranges orelse return false;
                if (ranges.len != other.len or ranges.ptr != other.ptr) return false;
            } else if (rhs.ranges != null) return false;
        }
        return true;
    }

    // A run sharing a prefix gets one ticket in its parent. Its suffixes
    // compete only if that ticket wins. Defer deeper factoring until then.
    fn factor(generator: *Generator, branches: []const syntax.Node) Error![]const syntax.Node {
        var result: std.ArrayList(syntax.Node) = .empty;
        var begin: usize = 0;
        while (begin < branches.len) {
            const first = sequence(&branches[begin]);
            var end = begin + 1;
            var common = first.len;
            while (end < branches.len) {
                const next = sequence(&branches[end]);
                if (first.len == 0 and next.len == 0) {
                    end += 1;
                    continue;
                }
                var count: usize = 0;
                while (count < @min(common, next.len) and samePrefix(first[count], next[count])) count += 1;
                if (count == 0) break;
                common = count;
                end += 1;
            }
            if (end == begin + 1 or first.len == 0) {
                try result.append(generator.scratch, branches[begin]);
            } else {
                var tails: std.ArrayList(syntax.Node) = .empty;
                for (branches[begin..end]) |*branch| {
                    const tail = sequence(branch)[common..];
                    if (tail.len == 0 and tails.items.len != 0) {
                        const previous = tails.items[tails.items.len - 1];
                        if (previous.op == .concat and previous.children.len == 0) continue;
                    }
                    try tails.append(generator.scratch, if (tail.len == 1) tail[0] else .{ .op = .concat, .children = tail });
                }
                if (tails.items.len == 1) {
                    try result.append(generator.scratch, branches[begin]);
                } else {
                    const joined = try generator.scratch.alloc(syntax.Node, common + 1);
                    @memcpy(joined[0..common], first[0..common]);
                    joined[common] = .{ .op = .alternate, .children = tails.items };
                    try result.append(generator.scratch, .{ .op = .concat, .children = joined });
                }
            }
            begin = end;
        }
        return result.items;
    }
    const Frame = struct { node: *const syntax.Node, done: usize = 0, count: usize = 0 };
    fn write(generator: *Generator, root: *const syntax.Node) Error!void {
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(generator.allocator);
        try stack.append(generator.allocator, .{ .node = root });
        while (stack.items.len != 0) {
            if (stack.items.len > 1000) return error.NestingDepth;
            const frame = &stack.items[stack.items.len - 1];
            const current_node = frame.node;
            switch (current_node.op) {
                .assertion => return error.UnsupportedOperator,
                .concat, .capture => {
                    if (current_node.children.len == 0) return error.UnsupportedOperator;
                    if (frame.done < current_node.children.len) {
                        const child = &current_node.children[frame.done];
                        frame.done += 1;
                        try stack.append(generator.allocator, .{ .node = child });
                        continue;
                    }
                },
                .alternate => {
                    const branches = try generator.factor(current_node.children);
                    var groups: usize = 0;
                    var last_single = false;
                    for (branches) |child| {
                        if (!last_single or !single(child)) groups += 1;
                        last_single = single(child);
                    }
                    var ticket = try generator.below(groups);
                    var begin: usize = 0;
                    while (begin < branches.len) {
                        var end = begin + 1;
                        if (single(branches[begin])) {
                            while (end < branches.len and single(branches[end])) end += 1;
                        }
                        if (ticket == 0) {
                            if (end == begin + 1) {
                                frame.node = &branches[begin];
                                break;
                            }
                            try generator.emit(try generator.choose(branches[begin..end]));
                            break;
                        }
                        ticket -= 1;
                        begin = end;
                    }
                    if (frame.node != current_node) continue;
                },
                .repeat => {
                    if (frame.done == 0) {
                        const high = if (current_node.max == syntax.infinity) @max(current_node.min, 6) else current_node.max;
                        frame.count = if (high == current_node.min) current_node.min else current_node.min + try generator.below(high - current_node.min);
                    }
                    if (frame.done < frame.count) {
                        frame.done += 1;
                        try stack.append(generator.allocator, .{ .node = &current_node.children[0] });
                        continue;
                    }
                },
                .dot => try generator.emit(try generator.alphabet()),
                .class => try generator.emit(try generator.choose(current_node[0..1])),
                .literal => {
                    var minimum = current_node.c;
                    var current = current_node.c;
                    if (current_node.insensitive) for (0..4) |_| {
                        current = syntax.fold(current);
                        minimum = @min(minimum, current);
                    };
                    try generator.emit(minimum);
                },
            }
            _ = stack.pop();
        }
    }
};
/// Caller owns the result. Use .perl for the PocketBase default.
pub fn randomStringByRegex(allocator: Allocator, io: std.Io, pattern: []const u8, flags: Flags) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var parser = syntax.Parser{ .allocator = arena.allocator(), .input_bytes = pattern, .posix = flags == .posix };
    const tree = try parser.parse();
    var generator = Generator{ .allocator = allocator, .io = io, .scratch = arena.allocator() };
    errdefer generator.out.deinit(allocator);
    try generator.write(&tree);
    return generator.out.toOwnedSlice(allocator);
}

test "RandomStringByRegex" {
    const allocator = std.testing.allocator;
    const patterns = [_][]const u8{ "", "test", "\\d+", "\\d+", "\\d*", "\\d{1,20}", "\\d{5}", "\\d{0,}-abc", "[a-zA-Z_]*", "[^a-zA-Z]{5,30}", "\\w+_abc", "[2-9]{10}-\\w+", "(a|b|c)" };
    var generated: std.ArrayList([]u8) = .empty;
    defer {
        for (generated.items) |input_bytes| allocator.free(input_bytes);
        generated.deinit(allocator);
    }
    for (patterns, 0..) |pattern, i| {
        attempts: for (0..4) |_| {
            const input_bytes = randomStringByRegex(allocator, std.testing.io, pattern, if (i == 2) .posix else .perl) catch |err| {
                if (i == 0 or i == 2) break;
                return err;
            };
            errdefer allocator.free(input_bytes);
            try std.testing.expect(i != 0 and i != 2);
            var re = try Regexp.compile(allocator, pattern);
            defer re.deinit();
            try std.testing.expect(try re.isMatch(allocator, input_bytes));
            for (generated.items) |prev| if (std.mem.eql(u8, input_bytes, prev)) {
                allocator.free(input_bytes);
                continue :attempts;
            };
            try generated.append(allocator, input_bytes);
            break;
        } else return error.Duplicate;
    }
}

test "merged character ranges and repeat bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var generator = Generator{ .allocator = allocator, .scratch = allocator, .io = std.testing.io };
    var parser = syntax.Parser{ .allocator = allocator, .input_bytes = "[a-c]|[b-e]|z" };
    const tree = try parser.parse();
    _ = try generator.choose(tree.children);
    try std.testing.expect(generator.total == 6);
    try std.testing.expect(generator.ranges.items.len == 2);
    try std.testing.expect(generator.ranges.items[0].first == 'a' and generator.ranges.items[0].end == 5);
    try std.testing.expect(generator.ranges.items[1].first == 'z');
    for ([_][]const u8{ "a?", "a{2,3}", "a{7,}", "(?i)a", "[Aa]" }, [_][]const u8{ "", "aa", "aaaaaaa", "A", "A" }) |pattern, expected| {
        try std.testing.expectEqualStrings(expected, try randomStringByRegex(allocator, std.testing.io, pattern, .perl));
    }
}

test "shared prefixes get one alternate ticket" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = syntax.Parser{ .allocator = allocator, .input_bytes = "foo|far|bar" };
    const tree = try parser.parse();
    var generator = Generator{ .allocator = allocator, .scratch = allocator, .io = std.testing.io };
    const alternatives = try generator.factor(tree.children);
    try std.testing.expect(alternatives.len == 2);
    try std.testing.expect(alternatives[0].children[1].children.len == 2);
}

test "random strings free all they take when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            // Fixed lengths and no choice, so that each run allocates alike.
            gpa.free(try randomStringByRegex(gpa, std.testing.io, "(ab){40}-c{30}", .perl));
        }
    }.run, .{});
}

test "an id needs one request for random bytes, not one for each character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = syntax.Parser{ .allocator = allocator, .input_bytes = "[a-z0-9]{15}" };
    const tree = try parser.parse();
    var generator = Generator{ .allocator = allocator, .scratch = allocator, .io = std.testing.io };
    try generator.write(&tree);
    try std.testing.expectEqual(15, generator.out.items.len);
    try std.testing.expectEqual(1, generator.left);
}
