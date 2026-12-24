// Ported from: tools/template/registry.go
//! Loads templates once and keeps them.
const Registry = @This();
const std = @import("std");
const Template = @import("Template.zig");
const Renderer = @import("Renderer.zig");
const store = @import("../store.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const max_file_size = 10 << 20;
/// Templates beyond this many are parsed again on every load; the key can be any string of a script.
const max_cached = 1000;

gpa: Allocator,
io: Io,
cache: store.Store(*Renderer),
lock: Io.Mutex = .init,
names: std.heap.ArenaAllocator,
funcs: std.StringArrayHashMapUnmanaged(Template.Function) = .empty,

/// A registry with the function "raw", which marks a string as safe HTML.
pub fn init(gpa: Allocator, io: Io) !Registry {
    var self: Registry = .{ .gpa = gpa, .io = io, .cache = .init(gpa, io), .names = .init(gpa) };
    errdefer self.deinit();
    try self.addFunc("raw", .{ .call = raw });
    return self;
}

pub fn deinit(self: *Registry) void {
    self.cache.deinit();
    self.funcs.deinit(self.gpa);
    self.names.deinit();
    self.* = undefined;
}

fn raw(_: ?*anyopaque, _: Allocator, args: []const Template.Value) anyerror!Template.Value {
    if (args.len != 1) return error.WrongNumberOfArguments;
    const text = if (args[0] == .string) args[0].string else return error.ExpectedString;
    return .html(text);
}

/// Adds or replaces a function for the templates loaded from now on.
pub fn addFunc(self: *Registry, name: Bytes, function: Template.Function) !void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    if (self.funcs.getPtr(name)) |found| {
        found.* = function;
        return;
    }
    try self.funcs.put(self.gpa, try self.names.allocator().dupe(u8, name), function);
}

/// A renderer with an empty set that knows the functions. The caller has its reference.
fn create(self: *Registry) !*Renderer {
    const renderer = try self.gpa.create(Renderer);
    errdefer self.gpa.destroy(renderer);
    const template = try self.gpa.create(Template);
    template.* = .init(self.gpa, .html);
    renderer.* = .{ .gpa = self.gpa, .owned = template };
    errdefer {
        template.deinit();
        self.gpa.destroy(template);
    }
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    for (self.funcs.keys(), self.funcs.values()) |name, function| try template.addFunc(name, function);
    return renderer;
}

/// Escapes the loaded template and caches it, unless the cache is full. Takes over the caller's reference
/// and gives it back with the result.
fn keep(self: *Registry, key: Bytes, renderer: *Renderer, name: Bytes) !*Renderer {
    errdefer renderer.release();
    if (renderer.parse_error == null) {
        // `create` gives every renderer its set.
        const template = renderer.owned.?;
        renderer.template = template;
        renderer.name = try template.arena.allocator().dupe(u8, name);
        var diag: Template.Diagnostic = .{};
        template.prepare(renderer.name, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => renderer.escape_error = diag.message,
        };
    }
    _ = try self.cache.setIfLessThanLimit(key, renderer, max_cached);
    return renderer;
}

/// Parses `text` into the set, or records why that fails.
// `create` gave the renderer its set, so `owned.?` here and in `failLoad` holds.
fn add(renderer: *Renderer, name: Bytes, text: Bytes) !void {
    var diag: Template.Diagnostic = .{};
    renderer.owned.?.parse(name, text, &diag) catch |err| switch (err) {
        error.TemplateParse => renderer.parse_error = diag.message,
        else => return err,
    };
}

fn failLoad(renderer: *Renderer, comptime format: []const u8, args: anytype) !void {
    renderer.parse_error = try std.fmt.allocPrint(renderer.owned.?.arena.allocator(), format, args);
}

fn addFile(self: *Registry, renderer: *Renderer, dir: Io.Dir, path: Bytes) !void {
    const text = dir.readFileAlloc(self.io, path, self.gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |other| return other,
        error.FileNotFound => return failLoad(renderer, "open {s}: no such file or directory", .{path}),
        else => return failLoad(renderer, "open {s}: {s}", .{ path, @errorName(err) }),
    };
    defer self.gpa.free(text);
    try add(renderer, std.fs.path.basename(path), text);
}

/// The template of one string, which is also its key. The caller releases the result.
pub fn loadString(self: *Registry, text: Bytes) !*Renderer {
    if (self.cache.get(text)) |found| return found;
    const renderer = try self.create();
    {
        errdefer renderer.release();
        try add(renderer, "", text);
    }
    return self.keep(text, renderer, "");
}

/// One template of several files; the first one is rendered. Paths are relative to the working directory.
/// The caller releases the result.
pub fn loadFiles(self: *Registry, paths: []const Bytes) !*Renderer {
    const key = try std.mem.join(self.gpa, ",", paths);
    defer self.gpa.free(key);
    if (self.cache.get(key)) |found| return found;
    const renderer = try self.create();
    const name = if (paths.len > 0) std.fs.path.basename(paths[0]) else "";
    {
        errdefer renderer.release();
        if (paths.len == 0) try failLoad(renderer, "template: no files named in call to ParseFiles", .{});
        for (paths) |path| {
            if (renderer.parse_error != null) break;
            try self.addFile(renderer, .cwd(), path);
        }
    }
    return self.keep(key, renderer, name);
}

/// The files under the directory `root` that match the patterns of path.Match, as one template.
/// The caller releases the result.
pub fn loadFs(self: *Registry, root: Bytes, patterns: []const Bytes) !*Renderer {
    const joined = try std.mem.join(self.gpa, " ", patterns);
    defer self.gpa.free(joined);
    const key = try std.fmt.allocPrint(self.gpa, "{s}[{s}]", .{ root, joined });
    defer self.gpa.free(key);
    if (self.cache.get(key)) |found| return found;
    const renderer = try self.create();
    var name: Bytes = "";
    {
        errdefer renderer.release();
        const arena = renderer.owned.?.arena.allocator();
        var files: std.ArrayList(Bytes) = .empty;
        var dir: ?Io.Dir = Io.Dir.cwd().openDir(self.io, root, .{}) catch |err| switch (err) {
            error.Canceled => return err,
            else => null,
        };
        defer if (dir) |*d| d.close(self.io);
        if (patterns.len == 0) try failLoad(renderer, "template: no files named in call to ParseFS", .{});
        for (patterns) |pattern| {
            const before = files.items.len;
            if (dir) |d| try glob(self.io, arena, d, "", pattern, &files);
            if (files.items.len == before) {
                try failLoad(renderer, "template: pattern matches no files: `{s}`", .{pattern});
                break;
            }
        }
        // Without an open directory nothing matched, so there is a parse error.
        if (dir) |d| if (renderer.parse_error == null) {
            name = std.fs.path.basename(files.items[0]);
            for (files.items) |path| {
                if (renderer.parse_error != null) break;
                try self.addFile(renderer, d, path);
            }
        };
    }
    return self.keep(key, renderer, name);
}

/// fs.Glob: every part of the pattern matches one part of a path.
fn glob(io: Io, arena: Allocator, dir: Io.Dir, prefix: Bytes, pattern: Bytes, files: *std.ArrayList(Bytes)) !void {
    const slash = std.mem.findScalar(u8, pattern, '/');
    const part = if (slash) |i| pattern[0..i] else pattern;
    var names: std.ArrayList(Bytes) = .empty;
    if (std.mem.findAny(u8, part, "*?[\\") == null) {
        if (dir.statFile(io, part, .{})) |_| try names.append(arena, part) else |err| switch (err) {
            error.Canceled => return err,
            else => {},
        }
    } else {
        var listing = dir.openDir(io, ".", .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return err,
            else => return,
        };
        defer listing.close(io);
        var entries = listing.iterate();
        while (try entries.next(io)) |item| {
            if (match(part, item.name)) try names.append(arena, try arena.dupe(u8, item.name));
        }
        std.mem.sort(Bytes, names.items, {}, struct {
            fn less(_: void, a: Bytes, b: Bytes) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
    }
    for (names.items) |name| {
        const path = if (prefix.len == 0) name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
        if (slash) |i| {
            var child = dir.openDir(io, name, .{}) catch |err| switch (err) {
                error.Canceled => return err,
                else => continue,
            };
            defer child.close(io);
            try glob(io, arena, child, path, pattern[i + 1 ..], files);
        } else try files.append(arena, path);
    }
}

/// path.Match for one part of a path, over bytes. A broken pattern matches nothing.
fn match(pattern: Bytes, name: Bytes) bool {
    if (pattern.len == 0) return name.len == 0;
    if (pattern[0] == '*') return match(pattern[1..], name) or (name.len > 0 and match(pattern, name[1..]));
    if (name.len == 0) return false;
    var p = pattern;
    switch (p[0]) {
        '?' => p = p[1..],
        '[' => {
            var i: usize = 1;
            const negated = i < p.len and p[i] == '^';
            if (negated) i += 1;
            var found = false;
            var ranges: usize = 0;
            while (true) : (ranges += 1) {
                if (i >= p.len) return false;
                if (p[i] == ']' and ranges > 0) break;
                if (p[i] == '\\') i += 1;
                if (i >= p.len) return false;
                const low = p[i];
                var high = low;
                i += 1;
                if (i + 1 < p.len and p[i] == '-') {
                    i += 1;
                    if (p[i] == '\\') i += 1;
                    if (i >= p.len) return false;
                    high = p[i];
                    i += 1;
                }
                if (name[0] >= low and name[0] <= high) found = true;
            }
            if (found == negated) return false;
            p = p[i + 1 ..];
        },
        else => {
            if (p[0] == '\\') p = p[1..];
            if (p.len == 0 or p[0] != name[0]) return false;
            p = p[1..];
        },
    }
    return match(p, name[1..]);
}

const testing = std.testing;

/// The cached renderer. The cache keeps it alive, so the test needs no reference of its own.
fn peek(registry: *Registry, key: Bytes) ?*Renderer {
    const renderer = registry.cache.get(key) orelse return null;
    renderer.release();
    return renderer;
}

fn loaded(renderer: *Renderer) *Renderer {
    renderer.release();
    return renderer;
}

fn render(renderer: *const Renderer, arena: Allocator, data: Template.Value) !Bytes {
    var diag: Template.Diagnostic = .{};
    return renderer.render(arena, data, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message});
        return err;
    };
}

fn suffix(_: ?*anyopaque, arena: Allocator, args: []const Template.Value) anyerror!Template.Value {
    return .{ .string = try std.mem.concat(arena, u8, &.{ args[0].string, "-TEST" }) };
}

test "NewRegistry" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    try testing.expectEqual(0, registry.cache.length());
    try testing.expectEqual(1, registry.funcs.count());
    try testing.expect(registry.funcs.contains("raw"));
}

test "Registry.AddFuncs" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    try registry.addFunc("test", .{ .call = suffix });
    try testing.expectEqual(2, registry.funcs.count());
    try testing.expect(registry.funcs.contains("raw") and registry.funcs.contains("test"));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const renderer = try registry.loadString("{{.|test}}");
    defer renderer.release();
    try testing.expectEqualStrings("example-TEST", try render(renderer, arena.allocator(), .{ .string = "example" }));
}

test "Registry.LoadFiles" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = loaded(try registry.loadFiles(&.{ "file1.missing", "file2.missing" }));
    const invalid = peek(&registry, "file1.missing,file2.missing").?;
    try testing.expect(invalid.template == null);
    try testing.expectEqualStrings("open file1.missing: no such file or directory", invalid.parse_error.?);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "base.html", .data = "Base:{{template \"content\" .}}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "content.html", .data = "{{define \"content\"}}Content:{{.|raw}}{{end}}" });
    const paths: []const Bytes = &.{
        try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/base.html", .{tmp.sub_path}),
        try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/content.html", .{tmp.sub_path}),
    };
    _ = loaded(try registry.loadFiles(paths));
    const renderer = peek(&registry, try std.mem.join(a, ",", paths)).?;
    try testing.expect(renderer.template != null);
    try testing.expect(renderer.parse_error == null);
    try testing.expectEqualStrings("Base:Content:<h1>123</h1>", try render(renderer, a, .{ .string = "<h1>123</h1>" }));
}

test "Registry.LoadString" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const invalid_text = "test {{define \"content\"}}";
    _ = loaded(try registry.loadString(invalid_text));
    const invalid = peek(&registry, invalid_text).?;
    try testing.expect(invalid.template == null);
    try testing.expect(invalid.parse_error != null);

    const valid_text = "test {{.|raw}}";
    _ = loaded(try registry.loadString(valid_text));
    const renderer = peek(&registry, valid_text).?;
    try testing.expect(renderer.template != null);
    try testing.expect(renderer.parse_error == null);
    try testing.expectEqualStrings("test <h1>123</h1>", try render(renderer, arena.allocator(), .{ .string = "<h1>123</h1>" }));
    // Parsed once.
    try testing.expectEqual(renderer, loaded(try registry.loadString(valid_text)));
}

test "Registry.LoadFS" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const invalid = loaded(try registry.loadFs("__missing__", &.{ "missing1", "missing2" }));
    try testing.expectEqual(invalid, peek(&registry, "__missing__[missing1 missing2]").?);
    try testing.expect(invalid.template == null);
    try testing.expect(invalid.parse_error != null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "base.html", .data = "Base:{{template \"content\" .}}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "content.html", .data = "{{define \"content\"}}Content:{{.|raw}}{{end}}" });
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const renderer = loaded(try registry.loadFs(root, &.{ "base.html", "content.html" }));
    try testing.expectEqual(renderer, peek(&registry, try std.fmt.allocPrint(a, "{s}[base.html content.html]", .{root})).?);
    try testing.expect(renderer.parse_error == null);
    try testing.expectEqualStrings("Base:Content:<h1>123</h1>", try render(renderer, a, .{ .string = "<h1>123</h1>" }));
    const globbed = loaded(try registry.loadFs(root, &.{"[a-b]*.htm?"}));
    try testing.expect(globbed.parse_error == null);
}

test "Renderer.Render" {
    var diag: Template.Diagnostic = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var template: Template = .init(testing.allocator, .html);
    defer template.deinit();
    try template.parse("", "Hello {{.Name}}!", &diag);
    template.strict = true;
    try template.prepare("", &diag);

    try testing.expectError(error.InvalidTemplate, (Renderer{}).render(a, .nil, &diag));
    try testing.expectError(error.TemplateParse, (Renderer{ .template = &template, .parse_error = "test" }).render(a, .nil, &diag));
    const renderer: Renderer = .{ .template = &template };
    try testing.expectError(error.TemplateExec, renderer.render(a, .nil, &diag));
    try testing.expectEqualStrings("Hello world!", try renderer.render(a, .{ .map = &.{.{ .name = "Name", .value = .{ .string = "world" } }} }, &diag));
}

test "Registry over the limit parses again and keeps nothing" {
    var registry: Registry = try .init(testing.allocator, testing.io);
    defer registry.deinit();
    var buf: [16]u8 = undefined;
    for (0..max_cached + 2) |i| (try registry.loadString(try std.fmt.bufPrint(&buf, "{d}", .{i}))).release();
    try testing.expectEqual(max_cached, registry.cache.length());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const renderer = try registry.loadString("over");
    defer renderer.release();
    try testing.expectEqualStrings("over", try render(renderer, arena.allocator(), .nil));
}

fn loadAndRender(gpa: Allocator) !void {
    var registry: Registry = try .init(gpa, testing.io);
    defer registry.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const renderer = try registry.loadString("{{define \"a\"}}<b>{{.}}</b>{{end}}<p title='{{.}}'>{{template \"a\" .}}</p>");
    defer renderer.release();
    var diag: Template.Diagnostic = .{};
    _ = try renderer.render(arena.allocator(), .{ .string = "<x>" }, &diag);
    (try registry.loadString("{{")).release();
    (try registry.loadString("<a")).release();
}

test "Registry survives every failed allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, loadAndRender, .{});
}
