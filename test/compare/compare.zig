//! Compares PocketZig with answers of the real PocketBase, made by gen.go. See README.md.
const std = @import("std");
const tools = @import("pocketzig").tools;
const json = tools.json;

fn unhex(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.fmt.hexToBytes(try arena.alloc(u8, text.len / 2), text);
}

const Kind = enum { json, date, excerpt, columnify, sentenize, snakecase, camelize, ucfirst, singularize, bcrypt, decrypt, jwt, regex, regex_error, regex_replace, email, url, domain, host, color, is_json };

fn answer(arena: std.mem.Allocator, io: std.Io, kind: Kind, arg: []const u8, input: []const u8) ![]const u8 {
    switch (kind) {
        .json => {
            const value = try json.parse(arena, input, .{});
            return encode(arena, value);
        },
        .date => {
            var buffer: [48]u8 = undefined;
            return arena.dupe(u8, tools.DateTime.parse(input).string(&buffer));
        },
        .excerpt => {
            var object: json.Object = .empty;
            try object.put(arena, "a", .{ .string = input });
            const fields = try std.mem.concat(arena, u8, &.{ "a:excerpt(", arg, ")" });
            const picked = try tools.picker.pick(arena, .{ .object = object }, fields, false);
            return picked.get("a").?.string;
        },
        .columnify => return tools.inflector.columnify(arena, input),
        .sentenize => return tools.inflector.sentenize(arena, input),
        .snakecase => return tools.inflector.snakecase(arena, input),
        .camelize => return tools.inflector.camelize(arena, input),
        .ucfirst => return tools.inflector.ucFirst(arena, input),
        .singularize => return tools.inflector.singularize(arena, input),
        .bcrypt => return if (try tools.bcrypt.verify(io, input, arg)) "yes" else "no",
        .decrypt => return tools.encrypt.decrypt(arena, input, arg),
        .regex => {
            var re = try tools.Regexp.compile(arena, arg);
            defer re.deinit();
            const captures = try arena.alloc(usize, re.captureLen());
            var out: std.Io.Writer.Allocating = .init(arena);
            var matches = re.findAll(arena, input);
            try out.writer.writeByte('[');
            var first = true;
            while (try matches.next(captures)) {
                try out.writer.writeAll(if (first) "[" else " [");
                first = false;
                for (captures, 0..) |position, i| {
                    if (i != 0) try out.writer.writeByte(' ');
                    if (position == tools.Regexp.unset) try out.writer.writeAll("-1") else try out.writer.print("{d}", .{position});
                }
                try out.writer.writeByte(']');
            }
            try out.writer.writeByte(']');
            return out.written();
        },
        .regex_error => {
            var diagnostic: tools.regexp_syntax.Diagnostic = undefined;
            if (tools.Regexp.compileDetailed(arena, arg, &diagnostic)) |_| return "accepted" else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return diagnostic.message(arena);
            }
        },
        .regex_replace => {
            var re = try tools.Regexp.compile(arena, arg);
            defer re.deinit();
            return re.replaceAll(arena, input, "<$0|${1}|$n>");
        },
        .email => return yesNo(tools.is.emailFormat(input)),
        .url => return yesNo(tools.is.url(input)),
        .domain => return yesNo(tools.is.domain(input)),
        .host => return yesNo(tools.is.host(input)),
        .color => return yesNo(tools.is.hexColor(input)),
        .is_json => return yesNo(try tools.is.json(arena, input)),
        .jwt => return encode(arena, .{ .object = try tools.jwt.verify(arena, input, arg, std.Io.Timestamp.now(io, .real).toSeconds()) }),
    }
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn encode(arena: std.mem.Allocator, value: json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try value.writeOrdered(arena, &out.writer, true);
    return out.written();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], init.arena.allocator(), .unlimited);
    const shown = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 6;
    var total: std.EnumArray(Kind, usize) = .initFill(0);
    var wrong: std.EnumArray(Kind, usize) = .initFill(0);
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    const arena = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = arena_state.reset(.retain_capacity);
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = std.meta.stringToEnum(Kind, parts.next().?) orelse continue;
        const arg = try unhex(arena, parts.next().?);
        const input = try unhex(arena, parts.next().?);
        const want = parts.next().?;
        total.getPtr(kind).* += 1;
        const got: ?[]const u8 = answer(arena, io, kind, arg, input) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const expected: ?[]const u8 = if (std.mem.eql(u8, want, "!")) null else try unhex(arena, want);
        if (expected == null and got == null) continue;
        if (expected != null and got != null and std.mem.eql(u8, expected.?, got.?)) continue;
        wrong.getPtr(kind).* += 1;
        if (wrong.get(kind) > shown) continue;
        std.debug.print("{t} {f}\n   in   {f}\n   go   {f}\n   zig  {f}\n", .{ kind, quoted(arg), quoted(input), quoted(expected), quoted(got) });
    }
    var failed = false;
    for (std.enums.values(Kind)) |kind| {
        std.debug.print("{t}: {d} of {d} differ\n", .{ kind, wrong.get(kind), total.get(kind) });
        if (wrong.get(kind) != 0) failed = true;
    }
    if (failed) return error.Different;
}

const Quoted = struct {
    text: ?[]const u8,
    pub fn format(self: Quoted, writer: *std.Io.Writer) !void {
        const text = self.text orelse return writer.writeAll("(error)");
        try writer.print("\"{f}\"", .{std.zig.fmtString(text)});
    }
};

fn quoted(text: ?[]const u8) Quoted {
    return .{ .text = text };
}
