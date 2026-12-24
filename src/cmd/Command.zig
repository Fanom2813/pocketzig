// Partial port of: github.com/spf13/cobra command.go, args.go and github.com/spf13/pflag flag.go (missing:
// what PocketBase does not use: completion, aliases, groups, deprecation, short flags other than -h and -v)
//! Commands and flags with cobra's behaviour: the same parsing, help texts, error messages and output streams.
//! Everything of a command tree lives in the arena it was created with.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

const Command = @This();

/// A list flag. The first use replaces the default, later ones add to it.
pub const Strings = struct { items: []const Bytes = &.{}, changed: bool = false };

/// Where the value of a flag goes.
pub const Target = union(enum) { boolean: *bool, int: *i64, string: *Bytes, strings: *Strings };

pub const Flag = struct {
    name: Bytes,
    usage: Bytes,
    target: Target,
    /// The value at declaration, as the help shows it; empty when it is the zero value.
    default: Bytes = "",
    /// Seen by the commands below this one too.
    persistent: bool = true,
};

pub const Run = *const fn (command: *Command, args: []const Bytes) anyerror!void;

/// The output of a command tree, given to `execute`.
pub const Streams = struct {
    out: *Writer,
    err: *Writer,
    /// Where answers to questions come from.
    in: ?*std.Io.Reader = null,
    color: bool = false,
};

arena: Allocator,
/// The name and what follows it in the usage line.
use: Bytes,
short: Bytes = "",
long: Bytes = "",
example: Bytes = "",
version: Bytes = "",
/// Without the usage text after a failed run.
silence_usage: bool = false,
/// Unknown flags of this command are skipped.
ignore_unknown: bool = false,
run: ?Run = null,
/// What `run` works on.
context: ?*anyopaque = null,
flags: std.ArrayList(Flag) = .empty,
children: std.ArrayList(*Command) = .empty,
parent: ?*Command = null,
/// Set on the root by `execute`.
streams: ?Streams = null,
/// Set on the root: what the last failure says.
message: Bytes = "",

pub fn create(arena: Allocator, command: Command) Allocator.Error!*Command {
    const result = try arena.create(Command);
    result.* = command;
    result.arena = arena;
    return result;
}

/// Keeps the children in the order of their names, as cobra lists them.
pub fn add(c: *Command, new: *Command) Allocator.Error!void {
    new.parent = c;
    var at: usize = 0;
    while (at < c.children.items.len and std.mem.lessThan(u8, c.children.items[at].name(), new.name())) at += 1;
    try c.children.insert(c.arena, at, new);
}

/// Declares a flag; the current value of the target is its default.
pub fn flag(c: *Command, flag_name: Bytes, target: Target, usage: Bytes) Allocator.Error!void {
    const default: Bytes = switch (target) {
        .boolean => |v| if (v.*) "true" else "",
        .int => |v| if (v.* != 0) try c.arena.print("{d}", .{v.*}) else "",
        .string => |v| if (v.len != 0) try quoted(c.arena, v.*) else "",
        .strings => |v| if (v.items.len != 0) try c.arena.print("[{s}]", .{try std.mem.join(c.arena, ",", v.items)}) else "",
    };
    var at: usize = 0;
    while (at < c.flags.items.len and std.mem.lessThan(u8, c.flags.items[at].name, flag_name)) at += 1;
    try c.flags.insert(c.arena, at, .{ .name = flag_name, .usage = usage, .target = target, .default = default });
}

/// Go's %q for what a default value holds.
fn quoted(arena: Allocator, text: Bytes) Allocator.Error!Bytes {
    var result: std.ArrayList(u8) = .empty;
    try result.append(arena, '"');
    for (text) |b| {
        if (b == '"' or b == '\\') try result.append(arena, '\\');
        try result.append(arena, b);
    }
    try result.append(arena, '"');
    return result.items;
}

pub fn name(c: *const Command) Bytes {
    return c.use[0 .. std.mem.findScalar(u8, c.use, ' ') orelse c.use.len];
}

pub fn root(c: *Command) *Command {
    var current = c;
    while (current.parent) |p| current = p;
    return current;
}

fn path(c: *const Command) Allocator.Error!Bytes {
    const p = c.parent orelse return c.name();
    return c.arena.print("{s} {s}", .{ try p.path(), c.name() });
}

/// Fails the run with a message, as `return errors.New(...)` does.
pub fn fail(c: *Command, comptime format: Bytes, args: anytype) error{ CommandFailed, OutOfMemory } {
    const top = c.root();
    top.message = try top.arena.print(format, args);
    return error.CommandFailed;
}

/// A line of output, green as PocketBase prints its successes.
pub fn success(c: *Command, comptime format: Bytes, args: anytype) Writer.Error!void {
    try c.colored("32", format, args);
}

pub fn colored(c: *Command, code: Bytes, comptime format: Bytes, args: anytype) Writer.Error!void {
    const streams = c.root().streams orelse return;
    if (streams.color) try streams.out.print("\x1b[{s}m", .{code});
    try streams.out.print(format, args);
    if (streams.color) try streams.out.writeAll("\x1b[0m");
    try streams.out.writeByte('\n');
    try streams.out.flush();
}

/// Go's osutils.YesNoPrompt, with "no" for an empty line and when there is no input.
pub fn confirm(c: *Command, question: Bytes) Writer.Error!bool {
    const streams = c.root().streams orelse return false;
    const in = streams.in orelse return false;
    while (true) {
        try streams.err.print("{s} (y/N) ", .{question});
        try streams.err.flush();
        const given = in.takeDelimiter('\n') catch return false;
        const answer = std.mem.trim(u8, given orelse return false, " \t\r");
        if (answer.len == 0) return false;
        for ([_]Bytes{ "y", "yes" }) |yes| if (std.ascii.eqlIgnoreCase(answer, yes)) return true;
        for ([_]Bytes{ "n", "no" }) |no| if (std.ascii.eqlIgnoreCase(answer, no)) return false;
    }
}

/// The flag that this command sees under that name.
fn lookup(c: *const Command, flag_name: Bytes) ?*const Flag {
    var current: ?*const Command = c;
    while (current) |command| : (current = command.parent) {
        for (command.flags.items) |*f| {
            if ((command == c or f.persistent) and std.mem.eql(u8, f.name, flag_name)) return f;
        }
    }
    return null;
}

/// Whether the argument after this one is the value of a flag, as cobra guesses while it looks for commands.
fn takesNext(c: *const Command, arg: Bytes) bool {
    if (std.mem.findScalar(u8, arg, '=') != null) return false;
    if (std.mem.startsWith(u8, arg, "--")) {
        const f = c.lookup(arg[2..]) orelse return true;
        return f.target != .boolean;
    }
    return arg.len == 2 and arg[0] == '-';
}

fn child(c: *const Command, child_name: Bytes) ?*Command {
    for (c.children.items) |it| if (std.mem.eql(u8, it.name(), child_name)) return it;
    return null;
}

pub const Found = struct {
    command: *Command,
    /// The arguments without the names of the commands.
    args: []const Bytes,
};

/// cobra's Find: the command that the arguments name. Fails on an unknown command of the root.
pub fn find(top: *Command, args: []const Bytes) (Allocator.Error || error{CommandFailed})!Found {
    var command = top;
    var rest = args;
    while (true) {
        // The first argument that is no flag and no value of one.
        var i: usize = 0;
        const next: usize = while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (std.mem.eql(u8, arg, "--")) break rest.len;
            if (arg.len == 0) continue;
            if (arg[0] == '-') {
                if (command.takesNext(arg)) i += 1;
                continue;
            }
            break i;
        } else rest.len;
        if (next >= rest.len) break;
        const found = command.child(rest[next]) orelse {
            if (command.parent == null and command.children.items.len > 0)
                return command.fail("unknown command \"{s}\" for \"{s}\"{s}", .{ rest[next], command.name(), try command.suggestions(rest[next]) });
            break;
        };
        rest = try std.mem.concat(command.arena, Bytes, &.{ rest[0..next], rest[next + 1 ..] });
        command = found;
    }
    return .{ .command = command, .args = rest };
}

fn suggestions(c: *const Command, typed: Bytes) Allocator.Error!Bytes {
    var result: std.ArrayList(u8) = .empty;
    for (c.children.items) |it| {
        const candidate = it.name();
        if (!(typed.len <= candidate.len and std.ascii.eqlIgnoreCase(typed, candidate[0..typed.len])) and distance(typed, candidate) > 2) continue;
        if (result.items.len == 0) try result.appendSlice(c.arena, "\n\nDid you mean this?\n");
        try result.print(c.arena, "\t{s}\n", .{candidate});
    }
    return result.items;
}

/// The Levenshtein distance without regard to case; 3 stands for anything more than 2.
fn distance(a: Bytes, b: Bytes) usize {
    var row: [64]usize = undefined;
    if (b.len >= row.len or @max(a.len, b.len) - @min(a.len, b.len) > 2) return 3;
    for (row[0 .. b.len + 1], 0..) |*cell, i| cell.* = i;
    for (a, 1..) |x, i| {
        var diagonal = row[0];
        row[0] = i;
        for (b, 1..) |y, j| {
            const above = row[j];
            row[j] = if (std.ascii.toLower(x) == std.ascii.toLower(y)) diagonal else @min(diagonal, above, row[j - 1]) + 1;
            diagonal = above;
        }
    }
    return row[b.len];
}

const ParseError = Allocator.Error || error{ CommandFailed, Help, Version };

/// Sets the flags and returns the other arguments.
pub fn parse(c: *Command, args: []const Bytes) ParseError![]const Bytes {
    var rest: std.ArrayList(Bytes) = .empty;
    var i: usize = 0;
    var help = false;
    var version = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') {
            try rest.append(c.arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            try rest.appendSlice(c.arena, args[i + 1 ..]);
            break;
        }
        if (arg[1] != '-') {
            for (arg[1..], 1..) |letter, at| {
                if (letter == 'h') {
                    help = true;
                } else if (letter == 'v' and c.version.len != 0) {
                    version = true;
                } else if (c.ignore_unknown) {
                    if (arg.len > at + 1 and arg[at + 1] == '=') break;
                    if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) i += 1;
                } else return c.fail("unknown shorthand flag: '{c}' in -{s}", .{ letter, arg[at..] });
            }
            continue;
        }
        if (arg[2] == '-' or arg[2] == '=') return c.fail("bad flag syntax: {s}", .{arg});
        const equals = std.mem.findScalar(u8, arg, '=');
        const flag_name = arg[2 .. equals orelse arg.len];
        const inline_value: ?Bytes = if (equals) |at| arg[at + 1 ..] else null;
        const f = c.lookup(flag_name) orelse {
            if (std.mem.eql(u8, flag_name, "help")) {
                help = !std.mem.eql(u8, inline_value orelse "true", "false");
            } else if (c.version.len != 0 and std.mem.eql(u8, flag_name, "version")) {
                version = !std.mem.eql(u8, inline_value orelse "true", "false");
            } else if (c.ignore_unknown) {
                if (inline_value == null and i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) i += 1;
            } else return c.fail("unknown flag: --{s}", .{flag_name});
            continue;
        };
        const value = inline_value orelse if (f.target == .boolean) "true" else blk: {
            if (i + 1 >= args.len) return c.fail("flag needs an argument: --{s}", .{flag_name});
            i += 1;
            break :blk args[i];
        };
        switch (f.target) {
            .boolean => |to| to.* = boolean(value) orelse return c.invalid(value, flag_name, "must be true or false"),
            .int => |to| to.* = std.fmt.parseInt(i64, value, 0) catch return c.invalid(value, flag_name, "must be an integer"),
            .string => |to| to.* = value,
            .strings => |to| {
                const items = try csv(c.arena, value) orelse return c.invalid(value, flag_name, "invalid list");
                to.items = if (to.changed) try std.mem.concat(c.arena, Bytes, &.{ to.items, items }) else items;
                to.changed = true;
            },
        }
    }
    if (help) return error.Help;
    if (version) return error.Version;
    return rest.items;
}

fn invalid(c: *Command, value: Bytes, flag_name: Bytes, reason: Bytes) error{ CommandFailed, OutOfMemory } {
    return c.fail("invalid argument \"{s}\" for \"--{s}\" flag: {s}", .{ value, flag_name, reason });
}

/// Go's strconv.ParseBool.
fn boolean(text: Bytes) ?bool {
    for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |yes| if (std.mem.eql(u8, text, yes)) return true;
    for ([_]Bytes{ "0", "f", "F", "FALSE", "false", "False" }) |no| if (std.mem.eql(u8, text, no)) return false;
    return null;
}

/// One record of Go's encoding/csv, or null when its quotes are wrong.
fn csv(arena: Allocator, text: Bytes) Allocator.Error!?[]const Bytes {
    var items: std.ArrayList(Bytes) = .empty;
    if (text.len == 0) return items.items;
    var field: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (true) {
        if (i < text.len and text[i] == '"') {
            i += 1;
            while (true) : (i += 1) {
                if (i >= text.len) return null;
                if (text[i] == '"') {
                    i += 1;
                    if (i >= text.len or text[i] != '"') break;
                }
                try field.append(arena, text[i]);
            }
            if (i < text.len and text[i] != ',') return null;
        } else while (i < text.len and text[i] != ',') : (i += 1) {
            if (text[i] == '"') return null;
            try field.append(arena, text[i]);
        }
        try items.append(arena, try field.toOwnedSlice(arena));
        if (i >= text.len) return items.items;
        i += 1;
    }
}

/// Runs the command that the arguments name. `error.CommandFailed` leaves what failed in `message` of the
/// root; any other error is the one of the command.
pub fn execute(top: *Command, args: []const Bytes, streams: Streams) anyerror!void {
    top.streams = streams;
    top.message = "";
    const found = try top.find(args);
    const command = found.command;
    command.invoke(found.args) catch |err| switch (err) {
        error.Help => {
            try command.writeHelp(streams.out);
            try streams.out.flush();
        },
        error.Version => {
            try streams.out.print("{s} version {s}\n", .{ command.name(), command.version });
            try streams.out.flush();
        },
        else => {
            if (!command.silence_usage) {
                try command.writeUsage(streams.err);
                try streams.err.writeByte('\n');
                try streams.err.flush();
            }
            return err;
        },
    };
}

fn invoke(c: *Command, args: []const Bytes) anyerror!void {
    const rest = try c.parse(args);
    const run = c.run orelse return error.Help;
    return run(c, rest);
}

pub fn writeHelp(c: *Command, w: *Writer) !void {
    const text = std.mem.trimEnd(u8, if (c.long.len != 0) c.long else c.short, " \n");
    if (text.len != 0) try w.print("{s}\n\n", .{text});
    if (c.run != null or c.children.items.len != 0) try c.writeUsage(w);
}

const boolean_hint = "[=true|false]";

/// A flag as the help lists it.
const Line = struct { name: Bytes, kind: Bytes = "", usage: Bytes, default: Bytes = "", short: u8 = 0 };

pub fn writeUsage(c: *Command, w: *Writer) !void {
    const full = try c.path();
    var local: std.ArrayList(Line) = .empty;
    for (c.flags.items) |f| try local.append(c.arena, line(f));
    try insert(c.arena, &local, .{ .name = "help", .short = 'h', .kind = boolean_hint, .usage = try c.arena.print("help for {s}", .{c.name()}) });
    if (c.version.len != 0) try insert(c.arena, &local, .{ .name = "version", .short = 'v', .kind = boolean_hint, .usage = try c.arena.print("version for {s}", .{c.name()}) });
    var inherited: std.ArrayList(Line) = .empty;
    var above = c.parent;
    while (above) |p| : (above = p.parent) {
        for (p.flags.items) |f| if (f.persistent) try insert(c.arena, &inherited, line(f));
    }

    try w.writeAll("Usage:");
    if (c.run != null) {
        const rest = c.use[c.name().len..];
        try w.print("\n  {s}{s}", .{ full, rest });
        if (std.mem.find(u8, rest, "[flags]") == null) try w.writeAll(" [flags]");
    }
    if (c.children.items.len != 0) try w.print("\n  {s} [command]", .{full});
    if (c.example.len != 0) try w.print("\n\nExamples:\n{s}", .{c.example});
    if (c.children.items.len != 0) {
        try w.writeAll("\n\nAvailable Commands:");
        var width: usize = 11;
        for (c.children.items) |it| width = @max(width, it.name().len);
        for (c.children.items) |it| {
            try w.print("\n  {s}", .{it.name()});
            try w.splatByteAll(' ', width - it.name().len);
            try w.print(" {s}", .{it.short});
        }
    }
    try w.writeAll("\n\nFlags:");
    try writeFlags(w, local.items);
    if (inherited.items.len != 0) {
        try w.writeAll("\n\nGlobal Flags:");
        try writeFlags(w, inherited.items);
    }
    if (c.children.items.len != 0) try w.print("\n\nUse \"{s} [command] --help\" for more information about a command.", .{full});
    try w.writeByte('\n');
}

fn line(f: Flag) Line {
    return .{ .name = f.name, .usage = f.usage, .default = f.default, .kind = switch (f.target) {
        // pflag 1.1 says how a switch is written.
        .boolean => boolean_hint,
        .int => " int",
        .string => " string",
        .strings => " strings",
    } };
}

fn insert(arena: Allocator, lines: *std.ArrayList(Line), new: Line) Allocator.Error!void {
    var at: usize = 0;
    while (at < lines.items.len and std.mem.lessThan(u8, lines.items[at].name, new.name)) at += 1;
    try lines.insert(arena, at, new);
}

/// The length of what stands before the usage of a flag.
fn head(l: Line) usize {
    return "  -x, --".len + l.name.len + l.kind.len;
}

fn writeFlags(w: *Writer, lines: []const Line) Writer.Error!void {
    var width: usize = 0;
    for (lines) |l| width = @max(width, head(l));
    for (lines) |l| {
        if (l.short != 0) {
            try w.print("\n  -{c}, --{s}", .{ l.short, l.name });
        } else {
            try w.print("\n      --{s}", .{l.name});
        }
        try w.writeAll(l.kind);
        try w.splatByteAll(' ', width - head(l) + 3);
        var parts = std.mem.splitScalar(u8, l.usage, '\n');
        try w.writeAll(parts.first());
        while (parts.next()) |part| {
            try w.writeByte('\n');
            try w.splatByteAll(' ', width + 3);
            try w.writeAll(part);
        }
        if (l.default.len != 0) try w.print(" (default {s})", .{l.default});
    }
}

const testing = std.testing;

const Sample = struct {
    arena: std.heap.ArenaAllocator,
    root: *Command,
    out: Writer.Allocating,
    err: Writer.Allocating,
    dir: Bytes = "pb_data",
    dev: bool = false,
    watch: bool = true,
    timeout: i64 = 30,
    ran: []const Bytes = &.{},

    fn init(s: *Sample) !void {
        s.* = .{ .arena = .init(testing.allocator), .root = undefined, .out = undefined, .err = undefined };
        const a = s.arena.allocator();
        s.out = .init(a);
        s.err = .init(a);
        s.root = try create(a, .{ .arena = a, .use = "pb", .short = "pb CLI", .version = "1.2.3", .ignore_unknown = true });
        try s.root.flag("dir", .{ .string = &s.dir }, "the data directory");
        try s.root.flag("dev", .{ .boolean = &s.dev }, "enable dev mode");
        try s.root.flag("hooksWatch", .{ .boolean = &s.watch }, "watch");
        try s.root.flag("queryTimeout", .{ .int = &s.timeout }, "the timeout\nin seconds");
        const group = try create(a, .{ .arena = a, .use = "superuser", .short = "Manage superusers" });
        try group.add(try create(a, .{ .arena = a, .use = "create", .short = "Creates", .example = "superuser create a b", .run = note, .context = s, .silence_usage = true }));
        try s.root.add(group);
        try s.root.add(try create(a, .{ .arena = a, .use = "migrate", .short = "Migrates", .run = note, .context = s }));
    }

    fn note(c: *Command, args: []const Bytes) anyerror!void {
        // `init` sets the context to this type.
        const s: *Sample = @ptrCast(@alignCast(c.context.?));
        s.ran = args;
        if (args.len > 0 and std.mem.eql(u8, args[0], "bad")) return c.fail("bad {s}", .{"argument"});
    }

    fn execute(s: *Sample, args: []const Bytes) !void {
        s.out.clearRetainingCapacity();
        s.err.clearRetainingCapacity();
        s.ran = &.{};
        try s.root.execute(args, .{ .out = &s.out.writer, .err = &s.err.writer });
    }
};

test "flags and the arguments of a command" {
    var s: Sample = undefined;
    try s.init();
    defer s.arena.deinit();
    try s.execute(&.{ "--dir", "x", "superuser", "--dev", "create", "a", "--queryTimeout=5", "--hooksWatch=false", "--", "--b" });
    try testing.expectEqualStrings("x", s.dir);
    try testing.expect(s.dev and !s.watch);
    try testing.expectEqual(5, s.timeout);
    try testing.expectEqual(2, s.ran.len);
    try testing.expectEqualStrings("--b", s.ran[1]);
    // A switch takes no separate value.
    try s.execute(&.{ "migrate", "--hooksWatch", "false" });
    try testing.expect(s.watch);
    try testing.expectEqualStrings("false", s.ran[0]);
    // The root skips what it does not know.
    try s.execute(&.{ "--bogus", "value" });
    try testing.expect(std.mem.startsWith(u8, s.out.written(), "pb CLI\n\nUsage:"));
}

test "errors are cobra's" {
    var s: Sample = undefined;
    try s.init();
    defer s.arena.deinit();
    for ([_]struct { []const Bytes, Bytes }{
        .{ &.{"bogus"}, "unknown command \"bogus\" for \"pb\"" },
        .{ &.{"migrat"}, "unknown command \"migrat\" for \"pb\"\n\nDid you mean this?\n\tmigrate\n" },
        .{ &.{ "migrate", "--bogus" }, "unknown flag: --bogus" },
        .{ &.{ "migrate", "-x" }, "unknown shorthand flag: 'x' in -x" },
        .{ &.{ "migrate", "--dir" }, "flag needs an argument: --dir" },
        .{ &.{ "migrate", "--dev=2" }, "invalid argument \"2\" for \"--dev\" flag: must be true or false" },
        .{ &.{ "migrate", "--queryTimeout", "a" }, "invalid argument \"a\" for \"--queryTimeout\" flag: must be an integer" },
        .{ &.{ "migrate", "bad" }, "bad argument" },
    }) |case| {
        try testing.expectError(error.CommandFailed, s.execute(case[0]));
        try testing.expectEqualStrings(case[1], s.root.message);
    }
}

test "version and help" {
    var s: Sample = undefined;
    try s.init();
    defer s.arena.deinit();
    for ([_]Bytes{ "--version", "-v" }) |arg| {
        try s.execute(&.{arg});
        try testing.expectEqualStrings("pb version 1.2.3\n", s.out.written());
    }
    const root_help =
        \\pb CLI
        \\
        \\Usage:
        \\  pb [command]
        \\
        \\Available Commands:
        \\  migrate     Migrates
        \\  superuser   Manage superusers
        \\
        \\Flags:
        \\      --dev[=true|false]          enable dev mode
        \\      --dir string                the data directory (default "pb_data")
        \\  -h, --help[=true|false]         help for pb
        \\      --hooksWatch[=true|false]   watch (default true)
        \\      --queryTimeout int          the timeout
        \\                                  in seconds (default 30)
        \\  -v, --version[=true|false]      version for pb
        \\
        \\Use "pb [command] --help" for more information about a command.
        \\
    ;
    for ([_][]const Bytes{ &.{}, &.{"--help"}, &.{"-h"} }) |args| {
        try s.execute(args);
        try testing.expectEqualStrings(root_help, s.out.written());
    }
    try s.execute(&.{ "superuser", "create", "--help" });
    try testing.expectEqualStrings(
        \\Creates
        \\
        \\Usage:
        \\  pb superuser create [flags]
        \\
        \\Examples:
        \\superuser create a b
        \\
        \\Flags:
        \\  -h, --help[=true|false]   help for create
        \\
        \\Global Flags:
        \\      --dev[=true|false]          enable dev mode
        \\      --dir string                the data directory (default "pb_data")
        \\      --hooksWatch[=true|false]   watch (default true)
        \\      --queryTimeout int          the timeout
        \\                                  in seconds (default 30)
        \\
    , s.out.written());
    // A group only shows its help, also for a name it does not have.
    try s.execute(&.{ "superuser", "bogus" });
    try testing.expect(std.mem.startsWith(u8, s.out.written(), "Manage superusers\n\nUsage:\n  pb superuser [command]\n"));
    // The usage follows a failure, unless the command silences it.
    try testing.expectError(error.CommandFailed, s.execute(&.{ "migrate", "bad" }));
    try testing.expect(std.mem.startsWith(u8, s.err.written(), "Usage:\n  pb migrate [flags]\n"));
    try testing.expectError(error.CommandFailed, s.execute(&.{ "superuser", "create", "bad" }));
    try testing.expectEqualStrings("", s.err.written());
}
