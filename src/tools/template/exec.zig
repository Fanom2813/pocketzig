// Partial port of: text/template/exec.go, funcs.go (missing: methods and function values of data, so `call` always fails; channels, iterators and complex numbers; only missingkey=error of the options; calls are limited to `max_template_depth` and nesting to `max_nesting`)
const std = @import("std");
const parse = @import("parse.zig");
const value = @import("value.zig");
const escapers = @import("escapers.zig");
const Value = value.Value;
const Node = parse.Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

/// Templates calling templates. Go allows 100000, more than a fiber stack holds.
pub const max_template_depth = 100;
/// Lists inside lists, templates called on the way included: what recursion really costs.
pub const max_nesting = 300;

/// A function given to templates. Arguments live for the execution, and so must the result (`arena`).
pub const Function = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, arena: Allocator, args: []const Value) anyerror!Value,
};

pub const Funcs = std.StringArrayHashMapUnmanaged(Function);

pub const Error = Allocator.Error || Writer.Error || error{TemplateExec};

const Variable = struct { name: Bytes, value: Value };
const Flow = enum { next, @"break", @"continue" };

const Builtin = enum { @"and", call, html, index, slice, js, len, not, @"or", print, printf, println, urlquery, eq, ge, gt, le, lt, ne };

const Kind = enum { invalid, bool, int, float, string };

fn basicKind(v: Value) Kind {
    return switch (v) {
        .bool => .bool,
        .int => .int,
        .float => .float,
        .string, .safe => .string,
        else => .invalid,
    };
}

const State = struct {
    arena: Allocator,
    writer: *Writer,
    trees: *const parse.Trees,
    funcs: *const Funcs,
    tree: *const parse.Tree,
    vars: std.ArrayList(Variable) = .empty,
    depth: usize,
    nesting: usize = 0,
    diag: *parse.Diagnostic,
    /// The "missingkey=error" option.
    strict: bool,
    node: ?*const Node = null,
    /// The arguments of the command whose function failed, to name the whole call.
    command_args: []const *Node = &.{},

    fn fail(s: *State, comptime format: []const u8, args: anytype) Error {
        s.describe(format, args) catch return error.OutOfMemory;
        return error.TemplateExec;
    }

    fn describe(s: *State, comptime format: []const u8, args: anytype) !void {
        var out: Writer.Allocating = .init(s.arena);
        const w = &out.writer;
        try w.writeAll("template: ");
        if (s.node) |node| {
            const before = s.tree.text[0..@min(node.pos, s.tree.text.len)];
            const line = 1 + std.mem.countScalar(u8, before, '\n');
            const start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
            try w.print("{s}:{d}:{d}: executing \"{s}\" at <", .{ s.tree.parse_name, line, before.len - start, s.tree.name });
            if (s.command_args.len > 1) {
                for (s.command_args, 0..) |arg, i| {
                    if (i > 0) try w.writeByte(' ');
                    try parse.writeNode(w, arg, false);
                }
            } else try parse.writeNode(w, node, false);
            try w.writeAll(">: ");
        } else try w.print("{s}: ", .{s.tree.name});
        try w.print(format, args);
        s.diag.message = out.written();
    }

    fn at(s: *State, node: *const Node) void {
        s.node = node;
        s.command_args = &.{};
    }

    fn nodeString(s: *State, node: *const Node) Error!Bytes {
        var out: Writer.Allocating = .init(s.arena);
        parse.writeNode(&out.writer, node, false) catch return error.OutOfMemory;
        return out.written();
    }

    fn setVar(s: *State, name: Bytes, v: Value) Error!void {
        var i = s.vars.items.len;
        while (i > 0) : (i -= 1) {
            if (std.mem.eql(u8, s.vars.items[i - 1].name, name)) {
                s.vars.items[i - 1].value = v;
                return;
            }
        }
        return s.fail("undefined variable: {s}", .{name});
    }

    fn varValue(s: *State, name: Bytes) Error!Value {
        var i = s.vars.items.len;
        while (i > 0) : (i -= 1) {
            if (std.mem.eql(u8, s.vars.items[i - 1].name, name)) return s.vars.items[i - 1].value;
        }
        return s.fail("undefined variable: {s}", .{name});
    }

    fn walk(s: *State, dot: Value, list: *const parse.List) Error!Flow {
        if (s.nesting >= max_nesting) return s.fail("exceeded maximum template depth ({d})", .{max_nesting});
        s.nesting += 1;
        defer s.nesting -= 1;
        for (list.items) |node| {
            s.at(node);
            switch (node.data) {
                .text => |t| try s.writer.writeAll(t),
                .action => |pipe| {
                    const v = try s.pipeline(dot, pipe);
                    if (pipe.decl.items.len == 0) {
                        s.at(node);
                        if (v.isNil()) try s.writer.writeAll("<no value>") else value.write(s.arena, s.writer, v) catch |err| return s.sink(err);
                    }
                },
                inline .@"if", .with => |branch, tag| {
                    const mark = s.vars.items.len;
                    defer s.vars.shrinkRetainingCapacity(mark);
                    const v = try s.pipeline(dot, branch.pipe);
                    const flow = if (v.isTrue())
                        try s.walk(if (tag == .with) v else dot, branch.list)
                    else if (branch.else_list) |other| try s.walk(dot, other) else Flow.next;
                    if (flow != .next) return flow;
                },
                .range => |branch| {
                    const flow = try s.range(dot, node, branch);
                    if (flow != .next) return flow;
                },
                .template => |call| try s.callTemplate(dot, call),
                .@"break" => return .@"break",
                .@"continue" => return .@"continue",
                else => return s.fail("unknown node: {s}", .{try s.nodeString(node)}),
            }
        }
        return .next;
    }

    fn sink(s: *State, err: anyerror) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => error.WriteFailed,
            else => s.fail("{s}", .{@errorName(err)}),
        };
    }

    /// One iteration of a range; true when it breaks out.
    fn iteration(s: *State, branch: parse.Branch, mark: usize, index: Value, element: Value) Error!bool {
        const pipe = branch.pipe;
        const count = pipe.decl.items.len;
        if (count > 0) {
            if (pipe.is_assign) {
                // With two variables the index comes first, with one it is the element.
                try s.setVar(pipe.decl.items[0], if (count > 1) index else element);
                if (count > 1) try s.setVar(pipe.decl.items[1], element);
            } else {
                s.vars.items[mark - 1].value = element;
                if (count > 1) s.vars.items[mark - 2].value = index;
            }
        }
        defer s.vars.shrinkRetainingCapacity(mark);
        return try s.walk(element, branch.list) == .@"break";
    }

    fn range(s: *State, dot: Value, node: *const Node, branch: parse.Branch) Error!Flow {
        const before = s.vars.items.len;
        defer s.vars.shrinkRetainingCapacity(before);
        const v = try s.pipeline(dot, branch.pipe);
        const mark = s.vars.items.len;
        s.at(node);
        switch (v) {
            .int => |count| {
                if (branch.pipe.decl.items.len > 1) return s.fail("can't use {d} to iterate over more than one variable", .{count});
                var i: i64 = 0;
                while (i < count) : (i += 1) {
                    if (try s.iteration(branch, mark, .missing, .{ .int = i })) return .next;
                }
                if (count > 0) return .next;
            },
            .array => |items| {
                for (items, 0..) |item, i| {
                    // An index of a slice fits in 64 bits, and so does a length below.
                    if (try s.iteration(branch, mark, .{ .int = @intCast(i) }, .from(item))) return .next;
                }
                if (items.len > 0) return .next;
            },
            .object, .map => {
                const entries = try v.entries(s.arena);
                for (entries) |entry| {
                    if (try s.iteration(branch, mark, .{ .string = entry.name }, entry.value)) return .next;
                }
                if (entries.len > 0) return .next;
            },
            .missing, .nil => {},
            else => {
                var out: Writer.Allocating = .init(s.arena);
                value.write(s.arena, &out.writer, v) catch |err| return s.sink(err);
                return s.fail("range can't iterate over {s}", .{out.written()});
            },
        }
        return if (branch.else_list) |other| s.walk(dot, other) else .next;
    }

    fn callTemplate(s: *State, dot: Value, call: parse.TemplateCall) Error!void {
        const tree = s.trees.get(call.name) orelse return s.fail("template \"{s}\" not defined", .{call.name});
        if (s.depth >= max_template_depth) return s.fail("exceeded maximum template depth ({d})", .{max_template_depth});
        const v: Value = if (call.pipe) |pipe| try s.pipeline(dot, pipe) else .missing;
        // Template invocations inherit no variables.
        var inner: State = .{ .arena = s.arena, .writer = s.writer, .trees = s.trees, .funcs = s.funcs, .tree = tree, .depth = s.depth + 1, .nesting = s.nesting, .diag = s.diag, .strict = s.strict };
        try inner.vars.append(s.arena, .{ .name = "$", .value = v });
        _ = try inner.walk(v, tree.root);
    }

    fn pipeline(s: *State, dot: Value, pipe: *const parse.Pipe) Error!Value {
        var final: ?Value = null;
        for (pipe.cmds.items) |command| final = try s.evalCommand(dot, command, final);
        var result = final orelse .missing;
        if (result == .nil) result = .missing;
        for (pipe.decl.items) |name| {
            if (pipe.is_assign) try s.setVar(name, result) else try s.vars.append(s.arena, .{ .name = name, .value = result });
        }
        return result;
    }

    fn notAFunction(s: *State, args: []const *Node, final: ?Value) Error!void {
        if (args.len > 1 or final != null) return s.fail("can't give argument to non-function {s}", .{try s.nodeString(args[0])});
    }

    fn evalCommand(s: *State, dot: Value, cmd: parse.Command, final: ?Value) Error!Value {
        const args = cmd.args.items;
        const first = args[0];
        s.at(first);
        switch (first.data) {
            .field => |parts| return s.fieldChain(dot, dot, parts, args, final),
            .chain => |chain| {
                if (chain.node.data == .nil) return s.fail("indirection through explicit nil in {s}", .{try s.nodeString(first)});
                const receiver = try s.argument(dot, chain.node);
                s.at(first);
                return s.fieldChain(dot, receiver, chain.fields, args, final);
            },
            .identifier => |name| return s.function(dot, first, name, args[1..], final, args),
            .variable => |parts| {
                const v = try s.varValue(parts[0]);
                if (parts.len == 1) {
                    try s.notAFunction(args, final);
                    return v;
                }
                return s.fieldChain(dot, v, parts[1..], args, final);
            },
            else => {},
        }
        try s.notAFunction(args, final);
        if (first.data == .nil) return s.fail("nil is not a command", .{});
        return s.argument(dot, first);
    }

    fn fieldChain(s: *State, dot: Value, receiver: Value, parts: []const Bytes, args: []const *Node, final: ?Value) Error!Value {
        _ = dot;
        var v = receiver;
        for (parts, 0..) |name, i| {
            const has_args = i == parts.len - 1 and (args.len > 1 or final != null);
            switch (v) {
                .missing => if (s.strict) return s.fail("nil data; no entry for key \"{s}\"", .{name}),
                .nil => return s.fail("nil pointer evaluating interface {{}}.{s}", .{name}),
                .object, .map => {
                    if (has_args) return s.fail("{s} is not a method but has arguments", .{name});
                    v = v.lookup(name) orelse if (s.strict) return s.fail("map has no entry for key \"{s}\"", .{name}) else .missing;
                },
                else => return s.fail("can't evaluate field {s} in type {s}", .{ name, v.typeName() }),
            }
        }
        return v;
    }

    /// The value of an operand used as an argument.
    fn argument(s: *State, dot: Value, node: *const Node) Error!Value {
        s.at(node);
        switch (node.data) {
            .dot => return dot,
            .nil => return .nil,
            .field => |parts| return s.fieldChain(dot, dot, parts, &.{}, null),
            .variable => |parts| return s.fieldChain(dot, try s.varValue(parts[0]), parts[1..], &.{}, null),
            .pipe => |pipe| return s.pipeline(dot, pipe),
            .identifier => |name| return s.function(dot, node, name, &.{}, null, &.{}),
            .chain => |chain| {
                if (chain.node.data == .nil) return s.fail("indirection through explicit nil in {s}", .{try s.nodeString(node)});
                const receiver = try s.argument(dot, chain.node);
                s.at(node);
                return s.fieldChain(dot, receiver, chain.fields, &.{}, null);
            },
            .bool => |b| return .{ .bool = b },
            .string => |string| return .{ .string = string.text },
            .number => |number| {
                // The syntax of a constant gives its type.
                const hex = number.text.len > 2 and number.text[0] == '0' and std.ascii.toLower(number.text[1]) == 'x' and std.mem.findAny(u8, number.text, "pP") == null;
                // `float.?` follows its own null check.
                if (number.float != null and !hex and number.text[0] != '\'' and std.mem.findAny(u8, number.text, ".eEpP") != null) return .{ .float = number.float.? };
                if (number.int) |v| return .{ .int = v };
                return s.fail("{s} overflows int", .{number.text});
            },
            else => return s.fail("can't handle {s}", .{try s.nodeString(node)}),
        }
    }

    fn function(s: *State, dot: Value, node: *const Node, name: Bytes, nodes: []const *Node, final: ?Value, whole: []const *Node) Error!Value {
        s.at(node);
        const custom = s.funcs.get(name);
        const builtin = if (custom == null) std.meta.stringToEnum(Builtin, name) else null;
        if (builtin == .@"and" or builtin == .@"or") {
            if (nodes.len == 0 and final == null) return s.fail("wrong number of args for {s}: want at least 1 got 0", .{name});
            var v: Value = .missing;
            for (nodes) |arg| {
                v = try s.argument(dot, arg);
                if (v.isTrue() == (builtin == .@"or")) return v;
            }
            return final orelse v;
        }
        const args = try s.arena.alloc(Value, nodes.len + @intFromBool(final != null));
        for (nodes, args[0..nodes.len]) |arg, *v| v.* = try s.argument(dot, arg);
        if (final) |v| args[args.len - 1] = v;
        s.at(node);
        s.command_args = whole;
        if (custom) |f| {
            return f.call(f.ctx, s.arena, args) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => s.fail("error calling {s}: {s}", .{ name, @errorName(err) }),
            };
        }
        if (escapers.Escaper.named(name)) |escaper| {
            return .{ .string = escaper.apply(s.arena, args) catch |err| return s.sink(err) };
        }
        return s.builtinCall(builtin orelse return s.fail("\"{s}\" is not a defined function", .{name}), name, args, nodes.len);
    }

    fn arity(s: *State, name: Bytes, args: []const Value, given: usize, min: usize, max: ?usize) Error!void {
        if (max != null and min == max.?) {
            if (args.len != min) return s.fail("wrong number of args for {s}: want {d} got {d}", .{ name, min, args.len });
        } else if (args.len < min) return s.fail("wrong number of args for {s}: want at least {d} got {d}", .{ name, min, given });
    }

    fn builtinCall(s: *State, builtin: Builtin, name: Bytes, args: []const Value, given: usize) Error!Value {
        switch (builtin) {
            // `function` evaluates these itself, they short-circuit.
            .@"and", .@"or" => unreachable,
            .call => {
                try s.arity(name, args, given, 1, null);
                if (args[0].isNil()) return s.fail("error calling call: call of nil", .{});
                return s.fail("error calling call: non-function of type {s}", .{args[0].typeName()});
            },
            .not => {
                try s.arity(name, args, given, 1, 1);
                return .{ .bool = !args[0].isTrue() };
            },
            .len => {
                try s.arity(name, args, given, 1, 1);
                const n = args[0].len() orelse return s.fail("error calling len: len of type {s}", .{args[0].typeName()});
                return .{ .int = @intCast(n) };
            },
            .index => {
                try s.arity(name, args, given, 1, null);
                return s.indexValue(args[0], args[1..]);
            },
            .slice => {
                try s.arity(name, args, given, 1, null);
                return s.sliceValue(args[0], args[1..]);
            },
            .print => return .{ .string = value.sprint(s.arena, args) catch |err| return s.sink(err) },
            .println => return .{ .string = value.sprintln(s.arena, args) catch |err| return s.sink(err) },
            .printf => {
                try s.arity(name, args, given, 1, null);
                const format = args[0].text() orelse return s.fail("expected string; found {s}", .{args[0].typeName()});
                return .{ .string = value.sprintf(s.arena, format, args[1..]) catch |err| return s.sink(err) };
            },
            .html => return .{ .string = escapers.htmlEscapeText(s.arena, try s.evalArgs(args)) catch |err| return s.sink(err) },
            .js => return .{ .string = escapers.jsEscapeText(s.arena, try s.evalArgs(args)) catch |err| return s.sink(err) },
            .urlquery => return .{ .string = escapers.queryEscape(s.arena, try s.evalArgs(args)) catch |err| return s.sink(err) },
            .eq => {
                try s.arity(name, args, given, 1, null);
                return .{ .bool = try s.equal(args[0], args[1..]) };
            },
            .ne => {
                try s.arity(name, args, given, 2, 2);
                return .{ .bool = !try s.equal(args[0], args[1..]) };
            },
            .lt, .le, .gt, .ge => {
                try s.arity(name, args, given, 2, 2);
                const a = args[0];
                const b = args[1];
                const less = try s.isLess(a, b);
                return .{ .bool = switch (builtin) {
                    .lt => less,
                    .le => less or try s.equal(a, args[1..]),
                    .gt => !(less or try s.equal(a, args[1..])),
                    else => !less,
                } };
            },
        }
    }

    /// The text that html, js and urlquery work on.
    fn evalArgs(s: *State, args: []const Value) Error!Bytes {
        if (args.len == 1) if (args[0].text()) |t| return t;
        const printed = try s.arena.dupe(Value, args);
        for (printed) |*v| {
            if (v.isNil()) v.* = .{ .string = "<no value>" };
        }
        return value.sprint(s.arena, printed) catch |err| s.sink(err);
    }

    fn equal(s: *State, a: Value, others: []const Value) Error!bool {
        if (others.len == 0) return s.fail("error calling eq: missing argument for comparison", .{});
        const kind = basicKind(a);
        for (others) |b| {
            const other = basicKind(b);
            var same = false;
            if (kind != other) {
                if (!a.isNil() and !b.isNil()) return s.fail("error calling eq: incompatible types for comparison: {s} and {s}", .{ a.typeName(), b.typeName() });
            } else switch (kind) {
                .bool => same = a.bool == b.bool,
                .int => same = a.int == b.int,
                .float => same = a.float == b.float,
                // Both are of the kind string, so both have a text.
                .string => same = std.mem.eql(u8, a.text().?, b.text().?),
                .invalid => {
                    if (a.isNil() or b.isNil()) {
                        same = a.isNil() == b.isNil();
                    } else return s.fail("error calling eq: non-comparable types {s} and {s}", .{ a.typeName(), b.typeName() });
                },
            }
            if (same) return true;
        }
        return false;
    }

    fn isLess(s: *State, a: Value, b: Value) Error!bool {
        const kind = basicKind(a);
        const other = basicKind(b);
        if (kind == .invalid or other == .invalid) return s.fail("error calling comparison: invalid type for comparison", .{});
        if (kind != other) return s.fail("error calling comparison: incompatible types for comparison: {s} and {s}", .{ a.typeName(), b.typeName() });
        return switch (kind) {
            .int => a.int < b.int,
            .float => a.float < b.float,
            // Both are of the kind string, so both have a text.
            .string => std.mem.lessThan(u8, a.text().?, b.text().?),
            else => s.fail("error calling comparison: invalid type for comparison", .{}),
        };
    }

    fn indexArgument(s: *State, v: Value, cap: usize) Error!usize {
        if (v != .int) {
            if (v.isNil()) return s.fail("error calling index: cannot index slice/array with nil", .{});
            return s.fail("error calling index: cannot index slice/array with type {s}", .{v.typeName()});
        }
        if (v.int < 0 or v.int > cap) return s.fail("error calling index: index out of range: {d}", .{v.int});
        return @intCast(v.int); // Between 0 and `cap`.
    }

    fn indexValue(s: *State, item: Value, indexes: []const Value) Error!Value {
        if (item.isNil()) return s.fail("error calling index: index of untyped nil", .{});
        var v = item;
        for (indexes) |i| {
            switch (v) {
                .array, .string, .safe => {
                    // Arrays and strings have a length and, the strings, a text.
                    const len = v.len().?;
                    const x = try s.indexArgument(i, len);
                    if (x == len) return s.fail("error calling index: reflect: index out of range", .{});
                    // Read before writing: `v` would be overwritten while it is read.
                    const element: Value = if (v == .array) .from(v.array[x]) else .{ .int = v.text().?[x] };
                    v = element;
                },
                .object, .map => {
                    const key = i.text() orelse {
                        if (i.isNil()) return s.fail("error calling index: value is nil; should be of type string", .{});
                        return s.fail("error calling index: value has type {s}; should be string", .{i.typeName()});
                    };
                    v = v.lookup(key) orelse .nil;
                },
                .nil, .missing => return s.fail("error calling index: index of nil pointer", .{}),
                else => return s.fail("error calling index: can't index item of type {s}", .{v.typeName()}),
            }
        }
        return v;
    }

    fn sliceValue(s: *State, item: Value, indexes: []const Value) Error!Value {
        if (item.isNil()) return s.fail("error calling slice: slice of untyped nil", .{});
        if (indexes.len > 3) return s.fail("error calling slice: too many slice indexes: {d}", .{indexes.len});
        // Arrays and strings have a length.
        const len = switch (item) {
            .array, .string, .safe => item.len().?,
            else => return s.fail("error calling slice: can't slice item of type {s}", .{item.typeName()}),
        };
        if (item != .array and indexes.len == 3) return s.fail("error calling slice: cannot 3-index slice a string", .{});
        var idx = [3]usize{ 0, len, len };
        for (indexes, 0..) |v, i| idx[i] = try s.indexArgument(v, len);
        if (idx[0] > idx[1]) return s.fail("error calling slice: invalid slice index: {d} > {d}", .{ idx[0], idx[1] });
        if (indexes.len == 3 and idx[1] > idx[2]) return s.fail("error calling slice: invalid slice index: {d} > {d}", .{ idx[1], idx[2] });
        return switch (item) {
            .array => |items| .{ .array = items[idx[0]..idx[1]] },
            .string => |t| .{ .string = t[idx[0]..idx[1]] },
            .safe => |t| .{ .safe = .{ .kind = t.kind, .text = t.text[idx[0]..idx[1]] } },
            // Other types were refused at the top.
            else => unreachable,
        };
    }
};

/// Executes `tree` with `data` as the dot. `arena` holds everything that is computed on the way.
pub fn execute(arena: Allocator, writer: *Writer, trees: *const parse.Trees, funcs: *const Funcs, tree: *const parse.Tree, data: Value, strict: bool, diag: *parse.Diagnostic) Error!void {
    var state: State = .{ .arena = arena, .writer = writer, .trees = trees, .funcs = funcs, .tree = tree, .depth = 0, .diag = diag, .strict = strict };
    const root: Value = if (data == .nil) .missing else data;
    try state.vars.append(arena, .{ .name = "$", .value = root });
    _ = try state.walk(root, tree.root);
}
