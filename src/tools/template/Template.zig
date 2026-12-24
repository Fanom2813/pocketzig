// Partial port of: text/template/template.go, helper.go, html/template/template.go (missing: Clone, Delims, Lookup, AddParseTree, DefinedTemplates, block redefinition after execution)
//! A set of named templates, as text/template or as html/template.
const Template = @This();
const std = @import("std");
const parser = @import("parse.zig");
const exec = @import("exec.zig");
const escape = @import("escape.zig");
const value = @import("value.zig");
const zio = @import("zio");
const json = @import("../json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Value = value.Value;
pub const Function = exec.Function;
pub const Funcs = exec.Funcs;
pub const Diagnostic = parser.Diagnostic;
pub const Mode = enum { text, html };
pub const Error = exec.Error || error{TemplateParse};

/// Holds the sources, the trees, the functions and what the escaper made of them.
arena: std.heap.ArenaAllocator,
mode: Mode,
trees: parser.Trees = .empty,
funcs: exec.Funcs = .empty,
escaped: escape.State = .{},
/// Templates that were prepared and can be executed.
prepared: std.StringArrayHashMapUnmanaged(void) = .empty,
/// The option "missingkey=error".
strict: bool = false,

pub fn init(gpa: Allocator, mode: Mode) Template {
    return .{ .arena = .init(gpa), .mode = mode };
}

pub fn deinit(self: *Template) void {
    self.arena.deinit();
    self.* = undefined;
}

/// Makes `function` callable by the templates parsed from now on. `function.ctx` is not owned.
pub fn addFunc(self: *Template, name: Bytes, function: Function) Allocator.Error!void {
    const a = self.arena.allocator();
    try self.funcs.put(a, try a.dupe(u8, name), function);
}

/// Parses `text` as the template `name`. A template that is defined again replaces the earlier one,
/// unless it is empty. Nothing may be parsed once a template was prepared.
pub fn parse(self: *Template, name: Bytes, text: Bytes, diag: *Diagnostic) Error!void {
    const a = self.arena.allocator();
    if (self.prepared.count() > 0 or self.escaped.output.count() > 0) {
        diag.message = "html/template: cannot Parse after Execute";
        return error.TemplateParse;
    }
    var parsed: parser.Trees = .empty;
    try parser.parse(a, try a.dupe(u8, name), try a.dupe(u8, text), .{ .custom = self.funcs.keys() }, &parsed, diag);
    for (parsed.keys(), parsed.values()) |key, tree| {
        const found = try self.trees.getOrPut(a, key);
        if (!found.found_existing or !parser.isEmpty(tree.root)) found.value_ptr.* = tree;
    }
}

/// Makes `name` ready to be executed: in html mode this adds the escapers. Must not run while the
/// set is executed.
pub fn prepare(self: *Template, name: Bytes, diag: *Diagnostic) Error!void {
    const a = self.arena.allocator();
    if (!self.trees.contains(name)) return self.undefinedTemplate(name, diag);
    if (self.mode == .html) {
        const owned = try a.dupe(u8, name);
        if (try escape.escape(a, &self.trees, &self.escaped, owned)) |message| {
            diag.message = message;
            return error.TemplateExec;
        }
    }
    try self.prepared.put(a, try a.dupe(u8, name), {});
}

fn undefinedTemplate(self: *Template, name: Bytes, diag: *Diagnostic) Error {
    // The message lives as long as the set; templates are asked for by the program, not by requests.
    const a = self.arena.allocator();
    diag.message = if (self.mode == .html)
        try std.fmt.allocPrint(a, "html/template: no such template \"{s}\"", .{name})
    else
        try std.fmt.allocPrint(a, "template: no template \"{s}\"", .{name});
    return error.TemplateExec;
}

/// Runs a prepared template with `data` as the dot. Safe to call from several tasks at once.
/// `arena` takes everything computed on the way, the message of `diag` too.
pub fn execute(self: *const Template, arena: Allocator, writer: *std.Io.Writer, name: Bytes, data: Value, diag: *Diagnostic) Error!void {
    return self.executeWith(arena, writer, name, data, &self.funcs, diag);
}

/// `execute` calling the functions of `funcs`, which has the names that the set was parsed with.
pub fn executeWith(self: *const Template, arena: Allocator, writer: *std.Io.Writer, name: Bytes, data: Value, funcs: *const Funcs, diag: *Diagnostic) Error!void {
    const tree = self.trees.get(name) orelse {
        diag.message = try std.fmt.allocPrint(arena, "template: no template \"{s}\"", .{name});
        return error.TemplateExec;
    };
    // Never write a page that was not escaped.
    if (self.mode == .html and !self.prepared.contains(name)) {
        diag.message = try arena.dupe(u8, self.escaped.failed.get(name) orelse "html/template: the template was not prepared");
        return error.TemplateExec;
    }
    try exec.execute(arena, writer, &self.trees, funcs, tree, data, self.strict, diag);
}

/// `depth` lists nested in one another around `inside`.
fn nested(a: Allocator, depth: usize, inside: Bytes) !Bytes {
    var out: std.Io.Writer.Allocating = .init(a);
    for (0..depth) |_| try out.writer.writeAll("{{if 1}}");
    try out.writer.writeAll(inside);
    for (0..depth) |_| try out.writer.writeAll("{{end}}");
    return out.written();
}

/// Templates `t0`, `t1`, ... calling one another, each with `depth` nested lists, the call included.
fn chain(set: *Template, a: Allocator, calls: usize, depth: usize) !void {
    var diag: Diagnostic = .{};
    // At the very bottom: the deepest parentheses the blocks around leave room for, and data printed both ways.
    const parens = parser.nesting_limit - depth - 1;
    const last = try std.mem.concat(a, u8, &.{ "{{", try repeat(a, "(", parens), "1", try repeat(a, ")", parens), "}}<script>var x = {{.}};</script>{{.}}" });
    for (0..calls + 1) |i| {
        const call = if (i < calls) try std.fmt.allocPrint(a, "{{{{template \"t{d}\" .}}}}", .{i + 1}) else last;
        const name = try std.fmt.allocPrint(a, "t{d}", .{i});
        try set.parse(name, try nested(a, depth - 1, call), &diag);
    }
}

fn atTheLimits(io: std.Io, done: *std.atomic.Value(bool)) anyerror!void {
    defer done.store(true, .release);
    _ = io;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    errdefer std.debug.print("{s}\n", .{diag.message});

    // Data as deep as is printed, in the text of the page and in a script.
    var item: json.Value = .{ .integer = 1 };
    for (0..value.max_print_depth) |_| item = .{ .array = try a.dupe(json.Value, &.{item}) };
    const data: Value = .from(item);

    // The deepest the parser takes: blocks, else-if chains, parentheses.
    const parens = parser.nesting_limit;
    for ([_]Bytes{
        try nested(a, parser.nesting_limit - 1, "x"),
        try std.mem.concat(a, u8, &.{ "{{if 0}}", try repeat(a, "{{else if 0}}", parser.nesting_limit - 2), "{{end}}" }),
        try std.mem.concat(a, u8, &.{ "{{", try repeat(a, "(", parens), "1", try repeat(a, ")", parens), "}}" }),
    }) |text| {
        var set: Template = .init(gpa, .html);
        defer set.deinit();
        try set.parse("t", text, &diag);
        try set.prepare("t", &diag);
        var out: std.Io.Writer.Allocating = .init(a);
        try set.execute(a, &out.writer, "t", .{ .int = 1 }, &diag);
    }

    // The deepest that escapes and runs: both ways to spend the nesting.
    for ([_][2]usize{
        .{ exec.max_template_depth, exec.max_nesting / (exec.max_template_depth + 1) },
        .{ exec.max_nesting / 100 - 1, 100 },
    }) |shape| {
        for ([_]Mode{ .text, .html }) |mode| {
            var set: Template = .init(gpa, mode);
            defer set.deinit();
            try chain(&set, a, shape[0], shape[1]);
            try set.prepare("t0", &diag);
            var out: std.Io.Writer.Allocating = .init(a);
            try set.execute(a, &out.writer, "t0", data, &diag);
            try std.testing.expect(out.written().len > value.max_print_depth);
        }
    }

    // One level more is an error, not a crash.
    for ([_]Mode{ .text, .html }) |mode| {
        var set: Template = .init(gpa, mode);
        defer set.deinit();
        try chain(&set, a, exec.max_nesting / 100, 100);
        var out: std.Io.Writer.Allocating = .init(a);
        const result = if (set.prepare("t0", &diag)) set.execute(a, &out.writer, "t0", .nil, &diag) else |err| err;
        try std.testing.expectError(error.TemplateExec, result);
    }
}

fn repeat(a: Allocator, text: Bytes, count: usize) !Bytes {
    const out = try a.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

test "the deepest templates fit a fiber stack with room to spare" {
    // A quarter of the stack zio gives a fiber by default: an overflow here would be a segfault.
    const runtime = try zio.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .stack_pool = .{ .maximum_size = 2 * 1024 * 1024, .committed_size = 64 * 1024 },
    });
    defer runtime.deinit();
    const io = runtime.io();
    var done: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(atTheLimits, .{ io, &done });
    try task.await(io);
    try std.testing.expect(done.load(.acquire));
}
