// Partial port of: regexp/regexp.go, exec.go, backtrack.go, onepass.go, syntax/compile.go (missing: full one-pass
// analysis, canonical simplification, POSIX longest matching and the parts of the API PocketBase does not use)
// Copyright The Go Authors. BSD license in tables.zig.
const std = @import("std");
pub const syntax = @import("syntax.zig");
const Node = syntax.Node;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Regexp = @This();
pub const unset: usize = ~@as(usize, 0);
const Inst = struct {
    op: enum { accept, save, fork, check, consume },
    next: usize = 0,
    arg: usize = 0,
    /// Set for every consume, which makes `node.?` safe there.
    node: ?*const Node = null,
};

arena: std.heap.ArenaAllocator,
tree: *const Node,
names: []const Bytes,
code: []const Inst,
start: usize,
prefix: Bytes,
literal: bool,
minimum_bytes: usize,
pool: *Pool,

// One retained arena per compiled expression. Contending callers use
// their own scratch allocator without waiting on a worker thread.
const Pool = struct {
    busy: std.atomic.Value(bool) = .init(false),
    scratch: std.heap.ArenaAllocator,
};

pub fn compile(gpa: Allocator, pattern: Bytes) syntax.Error!Regexp {
    return compileDetailed(gpa, pattern, null);
}
/// On a syntax error the diagnostic borrows pattern.
pub fn compileDetailed(gpa: Allocator, pattern: Bytes, diagnostic: ?*syntax.Diagnostic) syntax.Error!Regexp {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var parser = syntax.Parser{ .allocator = allocator, .input_bytes = try allocator.dupe(u8, pattern) };
    const root = try allocator.create(Node);
    root.* = parser.parse() catch |err| {
        if (diagnostic) |d| d.* = parser.diagnostic(pattern, err);
        return err;
    };
    var builder = Builder{ .allocator = allocator };
    _ = try builder.emit(.{ .op = .accept });
    const start = builder.build(root) catch |err| {
        if (diagnostic) |d| d.* = .{ .code = err, .expr = pattern };
        return err;
    };
    var prefix: std.ArrayList(u8) = .empty;
    var pc = start;
    while (builder.code.items[pc].op == .consume) {
        const instruction_node = builder.code.items[pc].node.?;
        if (instruction_node.op != .literal or instruction_node.insensitive or instruction_node.c == 0xfffd) break;
        var buf: [4]u8 = undefined;
        // The parser gives no rune above 0x10ffff.
        const len = std.unicode.utf8Encode(@intCast(instruction_node.c), &buf) catch break;
        try prefix.appendSlice(allocator, buf[0..len]);
        pc = builder.code.items[pc].next;
    }
    const pool = try allocator.create(Pool);
    pool.* = .{ .scratch = .init(gpa) };
    return .{ .minimum_bytes = parser.minimum_bytes, .pool = pool, .arena = arena, .tree = root, .names = parser.names.items, .code = builder.code.items, .start = start, .prefix = prefix.items, .literal = pc == 0 };
}
pub fn deinit(re: *Regexp) void {
    re.pool.scratch.deinit();
    re.arena.deinit();
    re.* = undefined;
}
const Builder = struct {
    allocator: Allocator,
    code: std.ArrayList(Inst) = .empty,

    fn emit(builder: *Builder, inst: Inst) syntax.Error!usize {
        try builder.code.append(builder.allocator, inst);
        return builder.code.items.len - 1;
    }
    fn fork(lazy: bool, body: usize, exit: usize) Inst {
        return .{ .op = .fork, .next = if (lazy) exit else body, .arg = if (lazy) body else exit };
    }
    const Frame = struct {
        node: *const Node,
        exit: usize,
        factor: usize,
        done: usize = 0,
        saved: usize = 0,
    };

    // Emit from right to left. pc is the entry of the last finished child.
    fn build(builder: *Builder, root: *const Node) syntax.Error!usize {
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(builder.allocator, .{ .node = root, .exit = 0, .factor = 1 });
        var pc: usize = 0;
        while (stack.items.len != 0) {
            if (stack.items.len > 1000) return error.NestingDepth;
            const frame = &stack.items[stack.items.len - 1];
            const instruction_node = frame.node;
            const exit = frame.exit;
            const factor = frame.factor;
            switch (instruction_node.op) {
                .literal, .class, .dot => pc = try builder.emit(.{ .op = .consume, .next = exit, .node = instruction_node }),
                .assertion => pc = try builder.emit(.{ .op = .check, .next = exit, .arg = instruction_node.c }),
                .capture => {
                    if (frame.done == 0) {
                        frame.done = 1;
                        pc = try builder.emit(.{ .op = .save, .next = exit, .arg = instruction_node.index * 2 + 1 });
                        try stack.append(builder.allocator, .{ .node = &instruction_node.children[0], .exit = pc, .factor = factor });
                        continue;
                    }
                    pc = try builder.emit(.{ .op = .save, .next = pc, .arg = instruction_node.index * 2 });
                },
                .alternate, .concat => {
                    const alt = instruction_node.op == .alternate;
                    if (frame.done == 0) pc = exit;
                    if (alt and frame.done > 1) pc = try builder.emit(fork(false, pc, frame.saved));
                    if (frame.done < instruction_node.children.len) {
                        frame.saved = pc;
                        frame.done += 1;
                        const child = &instruction_node.children[instruction_node.children.len - frame.done];
                        try stack.append(builder.allocator, .{ .node = child, .exit = if (alt) exit else pc, .factor = factor });
                        continue;
                    }
                },
                .repeat => {
                    const open = instruction_node.max == syntax.infinity;
                    const copies = if (open) @max(1, instruction_node.min) else instruction_node.max;
                    const count = factor * @max(1, copies);
                    if (count > 1000) return error.InvalidRepeatSize;
                    if (frame.done == 0) {
                        pc = exit;
                        if (open) {
                            pc = try builder.emit(.{ .op = .fork });
                            frame.saved = pc;
                        }
                    } else if (open and frame.done == 1) {
                        builder.code.items[frame.saved] = fork(instruction_node.lazy, pc, exit);
                        // A separate entry preserves nullable star captures.
                        if (instruction_node.min == 0) pc = try builder.emit(fork(instruction_node.lazy, pc, exit));
                    } else if (!open and frame.done <= copies - instruction_node.min) {
                        pc = try builder.emit(fork(instruction_node.lazy, pc, exit));
                    }
                    if (frame.done < copies) {
                        frame.done += 1;
                        try stack.append(builder.allocator, .{ .node = &instruction_node.children[0], .exit = pc, .factor = count });
                        continue;
                    }
                },
            }
            _ = stack.pop();
        }
        return pc;
    }
};
fn check(kind: usize, input_bytes: Bytes, pos: usize) bool {
    return switch (kind) {
        'A' => pos == 0,
        'z' => pos == input_bytes.len,
        '^' => pos == 0 or input_bytes[pos - 1] == '\n',
        '$' => pos == input_bytes.len or input_bytes[pos] == '\n',
        else => ((pos > 0 and syntax.word(input_bytes[pos - 1])) != (pos < input_bytes.len and syntax.word(input_bytes[pos]))) == (kind == 'b'),
    };
}
const Job = struct { pc: usize, pos: usize, caps: []const usize };
const MatchError = error{ OutOfMemory, BufferTooSmall };
pub fn captureLen(re: *const Regexp) usize {
    return re.names.len * 2;
}
// Try anchored programs without allocating threads. Ambiguous forks
// and nullable cycles restart in the ordered machine.
fn onePass(re: *const Regexp, input_bytes: Bytes, out: []usize) ?bool {
    var pc = re.start;
    var pos: usize = 0;
    var steps: usize = 0;
    out[0] = 0;
    while (steps < re.code.len) : (steps += 1) {
        const inst = re.code[pc];
        pc = inst.next;
        switch (inst.op) {
            .accept => {
                out[1] = pos;
                return true;
            },
            .save => if (inst.arg < out.len) {
                out[inst.arg] = pos;
            },
            .check => if (!check(inst.arg, input_bytes, pos)) return false,
            .consume => {
                if (pos == input_bytes.len) return false;
                const r = syntax.decode(input_bytes[pos..]);
                if (!inst.node.?.matches(r.c)) return false;
                pos += r.size;
                steps = 0;
            },
            .fork => {
                if (!re.viable(pc, input_bytes, pos)) {
                    pc = inst.arg;
                } else if (re.viable(inst.arg, input_bytes, pos)) return null;
            },
        }
    }
    return null;
}
fn viable(re: *const Regexp, start: usize, input_bytes: Bytes, pos: usize) bool {
    var pc = start;
    for (0..re.code.len) |_| {
        const inst = re.code[pc];
        switch (inst.op) {
            .check => if (!check(inst.arg, input_bytes, pos)) return false,
            .save => {},
            .consume => return pos < input_bytes.len and inst.node.?.matches(syntax.decode(input_bytes[pos..]).c),
            else => return true,
        }
        pc = inst.next;
    }
    return true;
}
fn search(re: *const Regexp, gpa: Allocator, input_bytes: Bytes, from: usize, out: []usize) Allocator.Error!bool {
    return re.execute(gpa, input_bytes, from, out, null);
}
fn execute(re: *const Regexp, fallback: Allocator, input_bytes: Bytes, from: usize, out: []usize, steps: ?*usize) Allocator.Error!bool {
    @memset(out, unset);
    if (input_bytes.len - from < re.minimum_bytes) return false;
    if (re.literal) {
        out[0] = from + (std.mem.find(u8, input_bytes[from..], re.prefix) orelse return false);
        out[1] = out[0] + re.prefix.len;
        return true;
    }
    if (re.code[re.start].op == .check and re.code[re.start].arg == 'A') {
        if (from != 0) return false;
        if (re.code.len < 1000) {
            if (re.onePass(input_bytes, out)) |result| return result;
        }
        @memset(out, unset);
    }
    const len = re.code.len;
    // Cap capture storage as well as the visited set for small searches.
    const dfs = len <= 500 and input_bytes.len < 32768 / len and out.len <= 32;
    const slots = if (dfs) (input_bytes.len + 1) * len else len;
    if (out.len > 16_777_216 / slots) return error.OutOfMemory;
    const leased = !re.pool.busy.swap(true, .acquire);
    defer if (leased) {
        // A long input must not keep its memory for as long as the expression lives.
        _ = re.pool.scratch.reset(.{ .retain_with_limit = 1 << 20 });
        re.pool.busy.store(false, .release);
    };
    const gpa = if (leased) re.pool.scratch.allocator() else fallback;
    const seen = try gpa.alloc(usize, slots);
    defer gpa.free(seen);
    @memset(seen, unset);
    const rows = try gpa.alloc(usize, slots * out.len * (if (dfs) @as(usize, 1) else 2));
    defer gpa.free(rows);
    const jobs = try gpa.alloc(Job, slots * 2 + 2);
    defer gpa.free(jobs);
    const queue = try gpa.alloc(Job, if (dfs) 0 else len);
    defer gpa.free(queue);
    var pending: usize = 0;
    var base: usize = 0;
    var pos = from;
    var found = false;
    while (true) {
        var top: usize = 0;
        if (!found) {
            if (pending == 0 and re.prefix.len != 0) pos += std.mem.find(u8, input_bytes[pos..], re.prefix) orelse return false;
            out[0] = pos;
            jobs[0] = .{ .pc = re.start, .pos = pos, .caps = out };
            top = 1;
        }
        while (pending > 0) {
            pending -= 1;
            jobs[top] = queue[pending];
            top += 1;
        }
        // First thread to reach (pc,position) wins. Only higher priority
        // continuations already queued may supersede an accepted match.
        while (top > 0) {
            if (steps) |counter| counter.* += 1;
            top -= 1;
            const j = jobs[top];
            const key = if (dfs) j.pos * len + j.pc else j.pc;
            if (seen[key] == j.pos) continue;
            seen[key] = j.pos;
            const offset = (base + key) * out.len;
            const caps = rows[offset..][0..out.len];
            @memcpy(caps, j.caps);
            const inst = re.code[j.pc];
            var next = Job{ .pc = inst.next, .pos = j.pos, .caps = caps };
            switch (inst.op) {
                .accept => {
                    @memcpy(out, caps);
                    out[1] = j.pos;
                    found = true;
                    break;
                },
                .save => if (inst.arg < caps.len) {
                    caps[inst.arg] = j.pos;
                },
                .check => if (!check(inst.arg, input_bytes, j.pos)) continue,
                .fork => {
                    jobs[top] = .{ .pc = inst.arg, .pos = j.pos, .caps = caps };
                    top += 1;
                },
                .consume => {
                    if (j.pos == input_bytes.len) continue;
                    const r = syntax.decode(input_bytes[j.pos..]);
                    if (!inst.node.?.matches(r.c)) continue;
                    next.pos += r.size;
                    if (!dfs) {
                        queue[pending] = next;
                        pending += 1;
                        continue;
                    }
                },
            }
            jobs[top] = next;
            top += 1;
        }
        if ((found and pending == 0) or pos == input_bytes.len) return found;
        pos += syntax.decode(input_bytes[pos..]).size;
        base = if (dfs) 0 else len - base;
    }
}
/// Byte offsets in pairs, unset for unmatched captures.
pub fn findSubmatch(re: *const Regexp, allocator: Allocator, input_bytes: Bytes, out: []usize) MatchError!bool {
    if (out.len < re.captureLen()) return error.BufferTooSmall;
    return re.search(allocator, input_bytes, 0, out[0..re.captureLen()]);
}
pub fn find(re: *const Regexp, allocator: Allocator, input_bytes: Bytes) Allocator.Error!?[2]usize {
    var pair: [2]usize = undefined;
    return if (try re.search(allocator, input_bytes, 0, &pair)) pair else null;
}
pub fn isMatch(re: *const Regexp, allocator: Allocator, input_bytes: Bytes) Allocator.Error!bool {
    return try re.find(allocator, input_bytes) != null;
}
pub const Iterator = struct {
    re: *const Regexp,
    allocator: Allocator,
    input_bytes: Bytes,
    pos: usize = 0,
    last: usize = unset,

    pub fn next(it: *Iterator, out: []usize) MatchError!bool {
        if (out.len < it.re.captureLen()) return error.BufferTooSmall;
        while (it.pos <= it.input_bytes.len) {
            if (!try it.re.search(it.allocator, it.input_bytes, it.pos, out[0..it.re.captureLen()])) break;
            const empty = out[0] == out[1];
            it.pos = out[1];
            if (empty) it.pos += if (it.pos == it.input_bytes.len) 1 else syntax.decode(it.input_bytes[it.pos..]).size;
            if (empty and it.last == out[1]) continue;
            it.last = out[1];
            return true;
        }
        return false;
    }
};
pub fn findAll(re: *const Regexp, allocator: Allocator, input_bytes: Bytes) Iterator {
    return .{ .re = re, .allocator = allocator, .input_bytes = input_bytes };
}
/// Caller owns the returned bytes.
pub fn quoteMeta(allocator: Allocator, input_bytes: Bytes) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (input_bytes) |c| {
        if (std.mem.findScalar(u8, "\\.+*?()|[]{}^$", c) != null) try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}
/// Caller owns the returned bytes.
pub fn replaceAll(re: *const Regexp, allocator: Allocator, input_bytes: Bytes, repl: Bytes) MatchError![]u8 {
    const caps = try allocator.alloc(usize, re.captureLen());
    defer allocator.free(caps);
    var it = re.findAll(allocator, input_bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var end: usize = 0;
    while (try it.next(caps)) {
        try out.appendSlice(allocator, input_bytes[end..caps[0]]);
        end = caps[1];
        var i: usize = 0;
        while (i < repl.len) {
            const c = repl[i];
            i += 1;
            if (c != '$' or i == repl.len or repl[i] == '$') {
                if (c == '$' and i < repl.len) i += 1;
                try out.append(allocator, c);
                continue;
            }
            const brace = repl[i] == '{';
            const begin = i + @as(usize, @intFromBool(brace));
            var j = begin;
            while (j < repl.len) {
                const r = syntax.decode(repl[j..]);
                if (!syntax.replacementWord(r.c)) break;
                j += r.size;
            }
            if (j == begin or (brace and (j == repl.len or repl[j] != '}'))) {
                try out.append(allocator, '$');
                continue;
            }
            const name = repl[begin..j];
            i = j + @as(usize, @intFromBool(brace));
            var numeric = name.len <= 9 and (name.len == 1 or name[0] != '0');
            for (name) |digit| if (!std.ascii.isDigit(digit)) {
                numeric = false;
            };
            const id = if (numeric) std.fmt.parseInt(usize, name, 10) catch unset else unset;
            for (re.names, 0..) |key, k| {
                if ((if (id == unset) std.mem.eql(u8, key, name) else k == id) and caps[k * 2] != unset) {
                    try out.appendSlice(allocator, input_bytes[caps[k * 2]..caps[k * 2 + 1]]);
                    break;
                }
            }
        }
    }
    try out.appendSlice(allocator, input_bytes[end..]);
    return out.toOwnedSlice(allocator);
}

test "Go findTests including submatch byte offsets" {
    const allocator = std.testing.allocator;
    const Case = struct { Bytes, Bytes, isize, []const usize };
    const cases = [_]Case{
        .{ "", "", -1, &.{ 0, 0 } },
        .{ "^abcdefg", "abcdefg", -1, &.{ 0, 7 } },
        .{ "a+", "baaab", -1, &.{ 1, 4 } },
        .{ "a", "bababaab", -1, &.{ 1, 2, 3, 4, 5, 6, 6, 7 } },
        .{ "a", "bababaab", 0, &.{} },
        .{ "a", "bababaab", 1, &.{ 1, 2 } },
        .{ "a", "bababaab", 2, &.{ 1, 2, 3, 4 } },
        .{ "a", "bababaab", 3, &.{ 1, 2, 3, 4, 5, 6 } },
        .{ "a", "bababaab", 4, &.{ 1, 2, 3, 4, 5, 6, 6, 7 } },
        .{ "a", "bababaab", 5, &.{ 1, 2, 3, 4, 5, 6, 6, 7 } },
        .{ "abcd..", "abcdef", -1, &.{ 0, 6 } },
        .{ "a", "a", -1, &.{ 0, 1 } },
        .{ "x", "y", -1, &.{} },
        .{ "b", "abc", -1, &.{ 1, 2 } },
        .{ ".", "a", -1, &.{ 0, 1 } },
        .{ ".*", "abcdef", -1, &.{ 0, 6 } },
        .{ "^", "abcde", -1, &.{ 0, 0 } },
        .{ "$", "abcde", -1, &.{ 5, 5 } },
        .{ "^abcd$", "abcd", -1, &.{ 0, 4 } },
        .{ "^bcd'", "abcdef", -1, &.{} },
        .{ "^abcd$", "abcde", -1, &.{} },
        .{ "a+", "baaab", -1, &.{ 1, 4 } },
        .{ "a*", "baaab", -1, &.{ 0, 0, 1, 4, 5, 5 } },
        .{ "[a-z]+", "abcd", -1, &.{ 0, 4 } },
        .{ "[^a-z]+", "ab1234cd", -1, &.{ 2, 6 } },
        .{ "[a\\-\\]z]+", "az]-bcz", -1, &.{ 0, 4, 6, 7 } },
        .{ "[^\\n]+", "abcd\n", -1, &.{ 0, 4 } },
        .{ "[日本語]+", "日本語日本語", -1, &.{ 0, 18 } },
        .{ "日本語+", "日本語", -1, &.{ 0, 9 } },
        .{ "日本語+", "日本語語語語", -1, &.{ 0, 18 } },
        .{ "()", "", -1, &.{ 0, 0, 0, 0 } },
        .{ "(a)", "a", -1, &.{ 0, 1, 0, 1 } },
        .{ "(.)(.)", "日a", -1, &.{ 0, 4, 0, 3, 3, 4 } },
        .{ "(.*)", "", -1, &.{ 0, 0, 0, 0 } },
        .{ "(.*)", "abcd", -1, &.{ 0, 4, 0, 4 } },
        .{ "(..)(..)", "abcd", -1, &.{ 0, 4, 0, 2, 2, 4 } },
        .{ "(([^xyz]*)(d))", "abcd", -1, &.{ 0, 4, 0, 4, 0, 3, 3, 4 } },
        .{ "((a|b|c)*(d))", "abcd", -1, &.{ 0, 4, 0, 4, 2, 3, 3, 4 } },
        .{ "(((a|b|c)*)(d))", "abcd", -1, &.{ 0, 4, 0, 4, 0, 3, 2, 3, 3, 4 } },
        .{ "\\a\\f\\n\\r\\t\\v", "\x07\x0c\n\r\t\x0b", -1, &.{ 0, 6 } },
        .{ "[\\a\\f\\n\\r\\t\\v]+", "\x07\x0c\n\r\t\x0b", -1, &.{ 0, 6 } },
        .{ "a*(|(b))c*", "aacc", -1, &.{ 0, 4, 2, 2, unset, unset } },
        .{ "(.*).*", "ab", -1, &.{ 0, 2, 0, 2 } },
        .{ "[.]", ".", -1, &.{ 0, 1 } },
        .{ "/$", "/abc/", -1, &.{ 4, 5 } },
        .{ "/$", "/abc", -1, &.{} },
        .{ ".", "abc", -1, &.{ 0, 1, 1, 2, 2, 3 } },
        .{ "(.)", "abc", -1, &.{ 0, 1, 0, 1, 1, 2, 1, 2, 2, 3, 2, 3 } },
        .{ ".(.)", "abcd", -1, &.{ 0, 2, 1, 2, 2, 4, 3, 4 } },
        .{ "ab*", "abbaab", -1, &.{ 0, 3, 3, 4, 4, 6 } },
        .{ "a(b*)", "abbaab", -1, &.{ 0, 3, 1, 3, 3, 4, 4, 4, 4, 6, 5, 6 } },
        .{ "ab$", "cab", -1, &.{ 1, 3 } },
        .{ "axxb$", "axxcb", -1, &.{} },
        .{ "data", "daXY data", -1, &.{ 5, 9 } },
        .{ "da(.)a$", "daXY data", -1, &.{ 5, 9, 7, 8 } },
        .{ "zx+", "zzx", -1, &.{ 1, 3 } },
        .{ "ab$", "abcab", -1, &.{ 3, 5 } },
        .{ "(aa)*$", "a", -1, &.{ 1, 1, unset, unset } },
        .{ "(?:.|(?:.a))", "", -1, &.{} },
        .{ "(?:A(?:A|a))", "Aa", -1, &.{ 0, 2 } },
        .{ "(?:A|(?:A|a))", "a", -1, &.{ 0, 1 } },
        .{ "(a){0}", "", -1, &.{ 0, 0, unset, unset } },
        .{ "(?-s)(?:(?:^).)", "\n", -1, &.{} },
        .{ "(?s)(?:(?:^).)", "\n", -1, &.{ 0, 1 } },
        .{ "(?:(?:^).)", "\n", -1, &.{} },
        .{ "\\b", "x", -1, &.{ 0, 0, 1, 1 } },
        .{ "\\b", "xx", -1, &.{ 0, 0, 2, 2 } },
        .{ "\\b", "x y", -1, &.{ 0, 0, 1, 1, 2, 2, 3, 3 } },
        .{ "\\b", "xx yy", -1, &.{ 0, 0, 2, 2, 3, 3, 5, 5 } },
        .{ "\\B", "x", -1, &.{} },
        .{ "\\B", "xx", -1, &.{ 1, 1 } },
        .{ "\\B", "x y", -1, &.{} },
        .{ "\\B", "xx yy", -1, &.{ 1, 1, 4, 4 } },
        .{ "(|a)*", "aa", -1, &.{ 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2 } },
        .{ "0A|0[aA]", "0a", -1, &.{ 0, 2 } },
        .{ "0[aA]|0A", "0a", -1, &.{ 0, 2 } },
        .{ "[^\\S\\s]", "abcd", -1, &.{} },
        .{ "[^\\S[:space:]]", "abcd", -1, &.{} },
        .{ "[^\\D\\d]", "abcd", -1, &.{} },
        .{ "[^\\D[:digit:]]", "abcd", -1, &.{} },
        .{ "(?i)\\W", "x", -1, &.{} },
        .{ "(?i)\\W", "k", -1, &.{} },
        .{ "(?i)\\W", "s", -1, &.{} },
        .{ "\\!\\\"\\#\\$\\%\\&\\'\\(\\)\\*\\+\\,\\-\\.\\/\\:\\;\\<\\=\\>\\?\\@\\[\\\\\\]\\^\\_\\{\\|\\}\\~", "!\"#$%&'()*+,-./:;<=>?@[\\]^_{|}~", -1, &.{ 0, 31 } },
        .{ "[\\!\\\"\\#\\$\\%\\&\\'\\(\\)\\*\\+\\,\\-\\.\\/\\:\\;\\<\\=\\>\\?\\@\\[\\\\\\]\\^\\_\\{\\|\\}\\~]+", "!\"#$%&'()*+,-./:;<=>?@[\\]^_{|}~", -1, &.{ 0, 31 } },
        .{ "\\`", "`", -1, &.{ 0, 1 } },
        .{ "[\\`]+", "`", -1, &.{ 0, 1 } },
        .{ "�", "\xff", -1, &.{ 0, 1 } },
        .{ "�", "hello\xffworld", -1, &.{ 5, 6 } },
        .{ ".*", "hello\xffworld", -1, &.{ 0, 11 } },
        .{ "\\x{fffd}", "\xc2\x00", -1, &.{ 0, 1 } },
        .{ "[�]", "\xff", -1, &.{ 0, 1 } },
        .{ "[\\x{fffd}]", "\xc2\x00", -1, &.{ 0, 1 } },
        .{ ".", "qwertyuiopasdfghjklzxcvbnm1234567890", -1, &.{ 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24, 25, 25, 26, 26, 27, 27, 28, 28, 29, 29, 30, 30, 31, 31, 32, 32, 33, 33, 34, 34, 35, 35, 36 } },
    };
    for (cases) |case| {
        var re = try compile(allocator, case[0]);
        defer re.deinit();
        const out = try allocator.alloc(usize, re.captureLen());
        defer allocator.free(out);
        if (case[2] != 0) {
            const expected = case[3].len != 0;
            try std.testing.expect(try re.isMatch(allocator, case[1]) == expected);
            const first = try re.find(allocator, case[1]);
            try std.testing.expect((first != null) == expected);
            try std.testing.expect(try re.findSubmatch(allocator, case[1], out) == expected);
            if (first) |pair| {
                try std.testing.expectEqualSlices(usize, case[3][0..2], &pair);
                try std.testing.expectEqualSlices(usize, case[3][0..out.len], out);
            }
        }
        var it = re.findAll(allocator, case[1]);
        var i: usize = 0;
        while ((case[2] < 0 or i / out.len < @as(usize, @intCast(case[2]))) and try it.next(out)) {
            try std.testing.expect(i + out.len <= case[3].len);
            try std.testing.expect(std.mem.eql(usize, out, case[3][i..][0..out.len]));
            i += out.len;
        }
        try std.testing.expect(i == case[3].len);
    }
}

test "Go ReplaceAllString" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, Bytes, Bytes, Bytes }{
        .{ "", "", "", "" },
        .{ "", "x", "", "x" },
        .{ "", "", "abc", "abc" },
        .{ "", "x", "abc", "xaxbxcx" },
        .{ "b", "", "", "" },
        .{ "b", "x", "", "" },
        .{ "b", "", "abc", "ac" },
        .{ "b", "x", "abc", "axc" },
        .{ "y", "", "", "" },
        .{ "y", "x", "", "" },
        .{ "y", "", "abc", "abc" },
        .{ "y", "x", "abc", "abc" },
        .{ "[a-c]*", "x", "日", "x日x" },
        .{ "[^日]", "x", "abc日def", "xxx日xxx" },
        .{ "^[a-c]*", "x", "abcdabc", "xdabc" },
        .{ "[a-c]*$", "x", "abcdabc", "abcdx" },
        .{ "^[a-c]*$", "x", "abcdabc", "abcdabc" },
        .{ "^[a-c]*", "x", "abc", "x" },
        .{ "[a-c]*$", "x", "abc", "x" },
        .{ "^[a-c]*$", "x", "abc", "x" },
        .{ "^[a-c]*", "x", "dabce", "xdabce" },
        .{ "[a-c]*$", "x", "dabce", "dabcex" },
        .{ "^[a-c]*$", "x", "dabce", "dabce" },
        .{ "^[a-c]*", "x", "", "x" },
        .{ "[a-c]*$", "x", "", "x" },
        .{ "^[a-c]*$", "x", "", "x" },
        .{ "^[a-c]+", "x", "abcdabc", "xdabc" },
        .{ "[a-c]+$", "x", "abcdabc", "abcdx" },
        .{ "^[a-c]+$", "x", "abcdabc", "abcdabc" },
        .{ "^[a-c]+", "x", "abc", "x" },
        .{ "[a-c]+$", "x", "abc", "x" },
        .{ "^[a-c]+$", "x", "abc", "x" },
        .{ "^[a-c]+", "x", "dabce", "dabce" },
        .{ "[a-c]+$", "x", "dabce", "dabce" },
        .{ "^[a-c]+$", "x", "dabce", "dabce" },
        .{ "^[a-c]+", "x", "", "" },
        .{ "[a-c]+$", "x", "", "" },
        .{ "^[a-c]+$", "x", "", "" },
        .{ "abc", "def", "abcdefg", "defdefg" },
        .{ "bc", "BC", "abcbcdcdedef", "aBCBCdcdedef" },
        .{ "abc", "", "abcdabc", "d" },
        .{ "x", "xXx", "xxxXxxx", "xXxxXxxXxXxXxxXxxXx" },
        .{ "abc", "d", "", "" },
        .{ "abc", "d", "abc", "d" },
        .{ ".+", "x", "abc", "x" },
        .{ "[a-c]*", "x", "def", "xdxexfx" },
        .{ "[a-c]+", "x", "abcbcdcdedef", "xdxdedef" },
        .{ "[a-c]*", "x", "abcbcdcdedef", "xdxdxexdxexfx" },
        .{ "a+", "($0)", "banana", "b(a)n(a)n(a)" },
        .{ "a+", "(${0})", "banana", "b(a)n(a)n(a)" },
        .{ "a+", "(${0})$0", "banana", "b(a)an(a)an(a)a" },
        .{ "a+", "(${0})$0", "banana", "b(a)an(a)an(a)a" },
        .{ "hello, (.+)", "goodbye, ${1}", "hello, world", "goodbye, world" },
        .{ "hello, (.+)", "goodbye, $1x", "hello, world", "goodbye, " },
        .{ "hello, (.+)", "goodbye, ${1}x", "hello, world", "goodbye, worldx" },
        .{ "hello, (.+)", "<$0><$1><$2><$3>", "hello, world", "<hello, world><world><><>" },
        .{ "hello, (?P<noun>.+)", "goodbye, $noun!", "hello, world", "goodbye, world!" },
        .{ "hello, (?P<noun>.+)", "goodbye, ${noun}", "hello, world", "goodbye, world" },
        .{ "(?P<x>hi)|(?P<x>bye)", "$x$x$x", "hi", "hihihi" },
        .{ "(?P<x>hi)|(?P<x>bye)", "$x$x$x", "bye", "byebyebye" },
        .{ "(?P<x>hi)|(?P<x>bye)", "$xyz", "hi", "" },
        .{ "(?P<x>hi)|(?P<x>bye)", "${x}yz", "hi", "hiyz" },
        .{ "(?P<x>hi)|(?P<x>bye)", "hello $$x", "hi", "hello $x" },
        .{ "a+", "${oops", "aaa", "${oops" },
        .{ "a+", "$$", "aaa", "$" },
        .{ "a+", "$", "aaa", "$" },
        .{ "(x)?", "$1", "123", "123" },
        .{ "abc", "$1", "123", "123" },
        .{ "(a)(b){0}(c)", ".$1|$3.", "xacxacx", "x.a|c.x.a|c.x" },
        .{ "(a)(((b))){0}c", ".$1.", "xacxacx", "x.a.x.a.x" },
        .{ "((a(b){0}){3}){5}(h)", "y caramb$2", "say aaaaaaaaaaaaaaaah", "say ay caramba" },
        .{ "((a(b){0}){3}){5}h", "y caramb$2", "say aaaaaaaaaaaaaaaah", "say ay caramba" },
    };
    for (cases) |case| {
        var re = try compile(allocator, case[0]);
        defer re.deinit();
        const actual = try re.replaceAll(allocator, case[2], case[1]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(case[3], actual);
    }
}
test "Go goodRe and invalidRegexps" {
    const allocator = std.testing.allocator;
    const good = [_]Bytes{
        "",
        ".",
        "^.$",
        "a",
        "a*",
        "a+",
        "a?",
        "a|b",
        "a*|b*",
        "(a*|b)(c*|d)",
        "[a-z]",
        "[a-abc-c\\-\\]\\[]",
        "[a-z]+",
        "[abc]",
        "[^1234]",
        "[^\\n]",
        "\\!\\\\",
    };
    for (good) |pat| {
        var re = try compile(allocator, pat);
        re.deinit();
    }
    const invalid = [_]Bytes{
        "(",
        ")",
        "(a",
        "a)",
        "(a))",
        "(a|b|",
        "a|b|)",
        "(a|b|))",
        "(a|b",
        "a|b)",
        "(a|b))",
        "[a-z",
        "([a-z)",
        "[a-z)",
        "([a-z]))",
        "x{1001}",
        "x{9876543210}",
        "x{2,1}",
        "x{1,9876543210}",
        "\xff",
        "[\xff]",
        "[\\\xff]",
        "\\\xff",
        "(?P<name>a",
        "(?P<name>",
        "(?P<name",
        "(?P<x y>a)",
        "(?P<>a)",
        "(?<name>a",
        "(?<name>",
        "(?<name",
        "(?<x y>a)",
        "(?<>a)",
        "[a-Z]",
        "(?i)[a-Z]",
        "\\Q\\E*",
        "a{100000}",
        "a{100000,}",
        "((((((((((x{2}){2}){2}){2}){2}){2}){2}){2}){2}){2})",
    };
    for (invalid) |pat| {
        var re = compile(allocator, pat) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        re.deinit();
        return error.ExpectedInvalidPattern;
    }
}

test "Go QuoteMeta" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, Bytes }{
        .{ "", "" },
        .{ "foo", "foo" },
        .{ "日本語+", "日本語\\+" },
        .{ "foo\\.\\$", "foo\\\\\\.\\\\\\$" },
        .{ "foo.\\$", "foo\\.\\\\\\$" },
        .{ "!@#$%^&*()_+-=[{]}\\|,<.>/?~", "!@#\\$%\\^&\\*\\(\\)_\\+-=\\[\\{\\]\\}\\\\\\|,<\\.>/\\?~" },
    };
    for (cases) |case| {
        const actual = try quoteMeta(allocator, case[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(case[1], actual);
        if (case[0].len != 0) {
            var re = try compile(allocator, actual);
            defer re.deinit();
            const source = try std.mem.concat(allocator, u8, &.{ "abc", case[0], "def" });
            defer allocator.free(source);
            const replaced = try re.replaceAll(allocator, source, "xyz");
            defer allocator.free(replaced);
            try std.testing.expectEqualStrings("abcxyzdef", replaced);
        }
    }
}
test "Go SwitchBacktrack" {
    const allocator = std.testing.allocator;
    var re = try compile(allocator, "a|b");
    defer re.deinit();
    const long = try allocator.alloc(u8, 256 * 1024 + 1);
    defer allocator.free(long);
    @memset(long, 0);
    try std.testing.expect(!try re.isMatch(allocator, long));
    try std.testing.expect(!try re.isMatch(allocator, long[0..1]));
}

test "Go badRe" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, Bytes }{
        .{ "*", "missing argument to repetition operator: `*`" },
        .{ "+", "missing argument to repetition operator: `+`" },
        .{ "?", "missing argument to repetition operator: `?`" },
        .{ "(abc", "missing closing ): `(abc`" },
        .{ "abc)", "unexpected ): `abc)`" },
        .{ "x[a-z", "missing closing ]: `[a-z`" },
        .{ "[z-a]", "invalid character class range: `z-a`" },
        .{ "abc\\", "trailing backslash at end of expression" },
        .{ "a**", "invalid nested repetition operator: `**`" },
        .{ "a*+", "invalid nested repetition operator: `*+`" },
        .{ "\\x", "invalid escape sequence: `\\x`" },
    };
    for (cases) |case| {
        var d: syntax.Diagnostic = undefined;
        var re = compileDetailed(allocator, case[0], &d) catch |err| {
            if (err == error.OutOfMemory) return err;
            const msg = try d.message(allocator);
            defer allocator.free(msg);
            try std.testing.expect(std.mem.find(u8, msg, case[1]) != null);
            continue;
        };
        re.deinit();
        return error.ExpectedInvalidPattern;
    }
    const large = try allocator.alloc(u8, 27000 * 3);
    defer allocator.free(large);
    for (0..27000) |i| @memcpy(large[i * 3 ..][0..3], "\\pL");
    try std.testing.expectError(error.Large, compile(allocator, large));
}

test "ordered machine visits at most two edges per instruction and position" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 100000);
    defer allocator.free(input);
    for ([_]Bytes{ "(a*)*b", "(a|aa)+$", "(x+x+)+y" }, [_]u8{ 'a', 'a', 'x' }) |pattern, letter| {
        @memset(input, letter);
        input[input.len - 1] = '!';
        var re = try compile(allocator, pattern);
        defer re.deinit();
        var offsets: [2]usize = undefined;
        var steps: usize = 0;
        try std.testing.expect(!try re.execute(allocator, input, 0, &offsets, &steps));
        try std.testing.expect(steps >= input.len and steps <= (2 * re.code.len + 1) * (input.len + 1));
        const retained = re.pool.scratch.queryCapacity();
        try std.testing.expect(retained > 0);
        try std.testing.expect(!try re.isMatch(allocator, input));
        try std.testing.expect(retained == re.pool.scratch.queryCapacity());
    }
}

test "Go TestParseAndCompile and TestOnePassCutoff" {
    const allocator = std.testing.allocator;
    for ([_]Bytes{ "a$", "(?m)a$" }, [_]bool{ false, true }) |pattern, expected| {
        var re = try compile(allocator, pattern);
        defer re.deinit();
        try std.testing.expect(try re.isMatch(allocator, "a\nb") == expected);
    }
    var large = try compile(allocator, "^x{1,1000}y{1,1000}$");
    defer large.deinit();
    try std.testing.expect(large.code.len >= 1000);
}

// Witness strings derived from the expected Go parse trees.
test "Go parse and fold matches" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, Bytes, bool }{
        .{ "(?ms)a", "a", true },
        .{ "(?ms)a.", "ax", true },
        .{ "(?ms)a.b", "axb", true },
        .{ "(?ms)ab", "ab", true },
        .{ "(?ms)a.b.c", "axbxc", true },
        .{ "(?ms)abc", "abc", true },
        .{ "(?ms)a|^", "a", true },
        .{ "(?ms)a|b", "a", true },
        .{ "(?ms)(a)", "a", true },
        .{ "(?ms)(a)|b", "a", true },
        .{ "(?ms)a*", "a", true },
        .{ "(?ms)a+", "a", true },
        .{ "(?ms)a?", "a", true },
        .{ "(?ms)a{2}", "aa", true },
        .{ "(?ms)a{2,3}", "aa", true },
        .{ "(?ms)a{2,}", "aa", true },
        .{ "(?ms)a*?", "a", true },
        .{ "(?ms)a+?", "a", true },
        .{ "(?ms)a??", "a", true },
        .{ "(?ms)a{2}?", "aa", true },
        .{ "(?ms)a{2,3}?", "aa", true },
        .{ "(?ms)a{2,}?", "aa", true },
        .{ "(?ms)x{1001", "x{1001", true },
        .{ "(?ms)x{9876543210", "x{9876543210", true },
        .{ "(?ms)x{9876543210,", "x{9876543210,", true },
        .{ "(?ms)x{2,1", "x{2,1", true },
        .{ "(?ms)x{1,9876543210", "x{1,9876543210", true },
        .{ "(?ms)", "", true },
        .{ "(?ms)|", "", true },
        .{ "(?ms)|x|", "", true },
        .{ "(?ms).", "x", true },
        .{ "(?ms)^", "", true },
        .{ "(?ms)$", "", true },
        .{ "(?ms)\\|", "|", true },
        .{ "(?ms)\\(", "(", true },
        .{ "(?ms)\\)", ")", true },
        .{ "(?ms)\\*", "*", true },
        .{ "(?ms)\\+", "+", true },
        .{ "(?ms)\\?", "?", true },
        .{ "(?ms){", "{", true },
        .{ "(?ms)}", "}", true },
        .{ "(?ms)\\.", ".", true },
        .{ "(?ms)\\^", "^", true },
        .{ "(?ms)\\$", "$", true },
        .{ "(?ms)\\\\", "\\", true },
        .{ "(?ms)[ace]", "a", true },
        .{ "(?ms)[abc]", "a", true },
        .{ "(?ms)[a-z]", "a", true },
        .{ "(?ms)[a]", "a", true },
        .{ "(?ms)\\-", "-", true },
        .{ "(?ms)-", "-", true },
        .{ "(?ms)\\_", "_", true },
        .{ "(?ms)abc", "abc", true },
        .{ "(?ms)abc|def", "abc", true },
        .{ "(?ms)abc|def|ghi", "abc", true },
        .{ "(?ms)[[:lower:]]", "a", true },
        .{ "(?ms)[a-z]", "a", true },
        .{ "(?ms)[^[:lower:]]", "\x00", true },
        .{ "(?ms)[[:^lower:]]", "\x00", true },
        .{ "(?ms)(?i)[[:lower:]]", "A", true },
        .{ "(?ms)(?i)[a-z]", "A", true },
        .{ "(?ms)(?i)[^[:lower:]]", "\x00", true },
        .{ "(?ms)(?i)[[:^lower:]]", "\x00", true },
        .{ "(?ms)\\d", "0", true },
        .{ "(?ms)\\D", "\x00", true },
        .{ "(?ms)\\s", "\t", true },
        .{ "(?ms)\\S", "\x00", true },
        .{ "(?ms)\\w", "0", true },
        .{ "(?ms)\\W", "\x00", true },
        .{ "(?ms)(?i)\\w", "0", true },
        .{ "(?ms)(?i)\\W", "\x00", true },
        .{ "(?ms)[^\\\\]", "\x00", true },
        .{ "(?ms)\\p{Braille}", "⠀", true },
        .{ "(?ms)\\P{Braille}", "\x00", true },
        .{ "(?ms)\\p{^Braille}", "\x00", true },
        .{ "(?ms)\\P{^Braille}", "⠀", true },
        .{ "(?ms)\\pZ", " ", true },
        .{ "(?ms)[\\p{Braille}]", "⠀", true },
        .{ "(?ms)[\\P{Braille}]", "\x00", true },
        .{ "(?ms)[\\p{^Braille}]", "\x00", true },
        .{ "(?ms)[\\P{^Braille}]", "⠀", true },
        .{ "(?ms)[\\pZ]", " ", true },
        .{ "(?ms)\\p{Lu}", "A", true },
        .{ "(?ms)\\p{Uppercase_Letter}", "A", true },
        .{ "(?ms)\\p{upper case-let ter}", "A", true },
        .{ "(?ms)\\p{__upper case-let ter}", "A", true },
        .{ "(?ms)\\p{Canadian_Aboriginal}", "ᐁ", true },
        .{ "(?ms)[\\p{Lu}]", "A", true },
        .{ "(?ms)(?i)[\\p{Lu}]", "A", true },
        .{ "(?ms)\\p{Any}", "x", true },
        .{ "(?ms)\\p{^Any}", "", false },
        .{ "(?ms)(?i)\\p{ascii}", "\x00", true },
        .{ "(?ms)\\p{Assigned}", "A", true },
        .{ "(?ms)\\p{^Assigned}", "͸", true },
        .{ "(?ms)[\\012-\\234]\\141", "\na", true },
        .{ "(?ms)[\\x{41}-\\x7a]\\x61", "Aa", true },
        .{ "(?ms)a{,2}", "a{,2}", true },
        .{ "(?ms)\\.\\^\\$\\\\", ".^$\\", true },
        .{ "(?ms)[a-zABC]", "A", true },
        .{ "(?ms)[^a]", "\x00", true },
        .{ "(?ms)[α-ε☺]", "α", true },
        .{ "(?ms)a*{", "a{", true },
        .{ "(?ms)(?:ab)*", "ab", true },
        .{ "(?ms)(ab)*", "ab", true },
        .{ "(?ms)ab|cd", "ab", true },
        .{ "(?ms)a(b|c)d", "abd", true },
        .{ "(?ms)(?:a)", "a", true },
        .{ "(?ms)(?:ab)(?:cd)", "abcd", true },
        .{ "(?ms)(?:a+b+)(?:c+d+)", "abcd", true },
        .{ "(?ms)(?:a+|b+)|(?:c+|d+)", "a", true },
        .{ "(?ms)(?:a|b)|(?:c|d)", "a", true },
        .{ "(?ms)a|.", "x", true },
        .{ "(?ms).|a", "x", true },
        .{ "(?ms)(?:[abc]|A|Z|hello|world)", "A", true },
        .{ "(?ms)(?:[abc]|A|Z)", "A", true },
        .{ "(?ms)\\Q+|*?{[\\E", "+|*?{[", true },
        .{ "(?ms)\\Q+\\E+", "+", true },
        .{ "(?ms)\\Qab\\E+", "ab", true },
        .{ "(?ms)\\Q\\\\E", "\\", true },
        .{ "(?ms)\\Q\\\\\\E", "\\\\", true },
        .{ "(?ms)(?m)^", "", true },
        .{ "(?ms)(?m)$", "", true },
        .{ "(?ms)(?-m)^", "", true },
        .{ "(?ms)(?-m)$", "", true },
        .{ "(?ms)(?m)\\A", "", true },
        .{ "(?ms)(?m)\\z", "", true },
        .{ "(?ms)(?-m)\\A", "", true },
        .{ "(?ms)(?-m)\\z", "", true },
        .{ "(?ms)(?P<name>a)", "a", true },
        .{ "(?ms)(?<name>a)", "a", true },
        .{ "(?ms)[Aa]", "A", true },
        .{ "(?ms)[\\x{100}\\x{101}]", "Ā", true },
        .{ "(?ms)[Δδ]", "Δ", true },
        .{ "(?ms)abcde", "abcde", true },
        .{ "(?ms)[Aa][Bb]cd", "ABcd", true },
        .{ "(?ms)abc|abd|aef|bcx|bcy", "abc", true },
        .{ "(?ms)ax+y|ax+z|ay+w", "axy", true },
        .{ "(?ms)(?:.)", "x", true },
        .{ "(?ms)(?:x|(?:xa))", "x", true },
        .{ "(?ms)(?:.|(?:.a))", "x", true },
        .{ "(?ms)(?:A(?:A|a))", "AA", true },
        .{ "(?ms)(?:A|a)", "A", true },
        .{ "(?ms)A|(?:A|a)", "A", true },
        .{ "(?ms)(?s).", "x", true },
        .{ "(?ms)(?-s).", "x", true },
        .{ "(?ms)(?:(?:^).)", "x", true },
        .{ "(?ms)(?-s)(?:(?:^).)", "x", true },
        .{ "(?ms)[\\s\\S]a", "\x00a", true },
        .{ "(?ms)abc|abd", "abc", true },
        .{ "(?ms)a(?:b)c|abd", "abc", true },
        .{ "(?ms)abc|abd|aef|bcx|bcy", "abc", true },
        .{ "(?ms)abc|x|abd", "abc", true },
        .{ "(?ms)(?i)abc|ABD", "ABC", true },
        .{ "(?ms)[ab]c|[ab]d", "ac", true },
        .{ "(?ms).c|.d", "xc", true },
        .{ "(?ms)x{2}|x{2}[0-9]", "xx", true },
        .{ "(?ms)x{2}y|x{2}[0-9]y", "xxy", true },
        .{ "(?ms)a.*?c|a.*?b", "axc", true },
        .{ "(?ms)", "A", true },
        .{ "(?ms)", "A", true },
        .{ "(?ms)", "A", true },
        .{ "(?i)AbCdE", "ABCDE", true },
        .{ "(?i)[Aa]", "A", true },
        .{ "(?i)a", "A", true },
        .{ "(?i)A[F-g]", "AA", true },
        .{ "(?i)[[:upper:]]", "A", true },
        .{ "(?i)[[:lower:]]", "A", true },
    };
    for (cases) |case| {
        var re = try compile(allocator, case[0]);
        defer re.deinit();
        try std.testing.expect(try re.isMatch(allocator, case[1]) == case[2]);
    }
}
test "Go TestParseLiteral" {
    const allocator = std.testing.allocator;
    const literal = "(|)^$.[*+?]{5,10},\\";
    const pattern = try quoteMeta(allocator, literal);
    defer allocator.free(pattern);
    var re = try compile(allocator, pattern);
    defer re.deinit();
    try std.testing.expect(try re.isMatch(allocator, literal));
    try std.testing.expectEqualStrings(literal, re.prefix);
}

pub fn subexpIndex(re: *const Regexp, name: Bytes) ?usize {
    if (name.len == 0) return null;
    for (re.names, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) return index;
    }
    return null;
}

test "Go TestSubexp" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, usize }{
        .{ "", 0 },                                     .{ ".*", 0 },            .{ "abba", 0 },            .{ "ab(b)a", 1 },           .{ "ab(.*)a", 1 },
        .{ "(.*)ab(.*)a", 2 },                          .{ "(.*)(ab)(.*)a", 3 }, .{ "(.*)((a)b)(.*)a", 4 }, .{ "(.*)(\\(ab)(.*)a", 3 }, .{ "(.*)(\\(a\\)b)(.*)a", 3 },
        .{ "(?P<foo>.*)(?P<bar>(a)b)(?P<foo>.*)a", 4 },
    };
    for (cases, 0..) |case, index| {
        var re = try compile(allocator, case[0]);
        defer re.deinit();
        try std.testing.expect(re.names.len == case[1] + 1);
        try std.testing.expect(re.subexpIndex("") == null);
        try std.testing.expect(re.subexpIndex("missing") == null);
        if (index + 1 == cases.len) {
            try std.testing.expect(re.subexpIndex("foo") == 1);
            try std.testing.expect(re.subexpIndex("bar") == 2);
            for (re.names, [_]Bytes{ "", "foo", "bar", "", "foo" }) |actual, expected| try std.testing.expectEqualStrings(expected, actual);
        } else {
            for (re.names) |name| try std.testing.expect(name.len == 0);
        }
    }
}

test "Go TestMinInputLen" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Bytes, usize }{
        .{ "", 0 },           .{ "a", 1 },      .{ "aa", 2 },     .{ "(aa)a", 3 },     .{ "(?:aa)a", 3 }, .{ "a?a", 1 },
        .{ "(aaa)|(aa)", 2 }, .{ "(aa)+a", 3 }, .{ "(aa)*a", 1 }, .{ "(aa){3,5}", 6 }, .{ "[a-z]", 1 },
        .{ "日", 3 },
    };
    for (cases) |case| {
        var re = try compile(allocator, case[0]);
        defer re.deinit();
        try std.testing.expect(re.minimum_bytes == case[1]);
    }
}

test "compile, match and replace free all they take when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var re = try compile(gpa, "(a+)(?:b|c)+");
            defer re.deinit();
            try std.testing.expect(try re.isMatch(gpa, "xxaabcab"));
            const replaced = try re.replaceAll(gpa, "xxaabcab", "$1$1$1$1$1$1$1$1");
            gpa.free(replaced);
        }
    }.run, .{});
}
