// Ported from: tools/router/router.go, group.go, route.go, net/http/routing_tree.go, server.go (ServeMux matching, redirects, 405)
// Copyright 2023 The Go Authors (ServeMux parts). All rights reserved. See GO-LICENSE.
const std = @import("std");
const Event = @import("Event.zig");
const Pattern = @import("Pattern.zig");
const Self = @This();
const S = []const u8;
const A = std.mem.Allocator;
const m = std.mem;
pub const Handler = *const fn (*Event) Event.Error!void;
pub const Middleware = struct { id: S = "", priority: i32 = 0, call: Handler, data: ?*const anyopaque = null };
const Chain = std.ArrayList(Middleware);
const BuildError = error{ InvalidPattern, Conflict, OutOfMemory };

arena: A,
prefix: S = "",
parent: ?*Self = null,
children: std.ArrayList(*Self) = .empty,
handlers: Chain = .empty,
excluded: std.ArrayList(S) = .empty,
method: S = "",
action: ?Handler = null,
/// For a route whose `action` is a script's; `Event.data` gives it.
data: ?*const anyopaque = null,
/// Why `buildMux` failed, set on the router that it was called on.
diagnostic: S = "",
pub const Group = Self;
pub const Route = Self;

fn eq(x: S, y: S) bool {
    return m.eql(u8, x, y);
}
/// Registration and the frozen table share the server startup arena.
pub fn group(self: *Self, prefix: S) A.Error!*Group {
    const g = try self.arena.create(Self);
    g.* = .{ .arena = self.arena, .prefix = try m.concat(self.arena, u8, &.{ self.prefix, prefix }), .parent = self };
    try self.children.append(self.arena, g);
    return g;
}
pub fn route(self: *Self, method: S, path: S, action: Handler) A.Error!*Route {
    const r = try self.group(path);
    r.method = try self.arena.dupe(u8, method);
    r.action = action;
    return r;
}
/// Accept the single string used by ServeMux and startup hooks.
pub fn register(self: *Self, spec: S, action: Handler) BuildError!*Route {
    if (m.findAny(u8, spec, " \t")) |i| {
        const path = m.trimStart(u8, spec[i..], " \t");
        if (i == 0 or path.len == 0) return error.InvalidPattern;
        return self.route(spec[0..i], path, action);
    }
    return self.route("", spec, action);
}
pub fn any(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("", path, action);
}
pub fn get(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("GET", path, action);
}
pub fn search(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("SEARCH", path, action);
}
pub fn post(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("POST", path, action);
}
pub fn delete(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("DELETE", path, action);
}
pub fn patch(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("PATCH", path, action);
}
pub fn put(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("PUT", path, action);
}
pub fn head(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("HEAD", path, action);
}
pub fn options(self: *Self, path: S, action: Handler) A.Error!*Route {
    return self.route("OPTIONS", path, action);
}
fn strip(path: S) S {
    if (m.endsWith(u8, path, "...}")) {
        const i = m.findScalarLast(u8, path, '/') orelse return path;
        if (path[i + 1] == '{') return path[0 .. i + 1];
    }
    return path;
}
pub fn hasRoute(self: *const Self, method: S, path: S) bool {
    if (self.action != null and std.ascii.eqlIgnoreCase(method, self.method) and eq(strip(path), strip(self.prefix))) return true;
    for (self.children.items) |child| if (child.hasRoute(method, path)) return true;
    return false;
}
pub fn bind(self: *Self, h: Middleware) A.Error!void {
    var copy = h;
    copy.id = try self.arena.dupe(u8, h.id);
    try self.handlers.append(self.arena, copy);
    for (self.excluded.items, 0..) |id, i| if (eq(id, h.id)) {
        _ = self.excluded.orderedRemove(i);
        break;
    };
}
pub fn bindFunc(self: *Self, call: Handler) A.Error!void {
    try self.bind(.{ .call = call });
}
fn excludes(self: *const Self, id: S) bool {
    for (self.excluded.items) |key| if (eq(key, id)) return true;
    return false;
}
pub fn unbind(self: *Self, id: S) A.Error!void {
    if (id.len == 0) return;
    var i = self.handlers.items.len;
    while (i > 0) {
        i -= 1;
        if (eq(self.handlers.items[i].id, id)) _ = self.handlers.orderedRemove(i);
    }
    if (!self.excludes(id)) try self.excluded.append(self.arena, try self.arena.dupe(u8, id));
    for (self.children.items) |child| try child.unbind(id);
}
fn collect(self: *const Self, leaf: *const Self, chain: *Chain) A.Error!void {
    if (self.parent) |p| try p.collect(leaf, chain);
    for (self.handlers.items) |h| {
        if (self.excludes(h.id) or leaf.excludes(h.id)) continue;
        if (leaf.parent) |g| if (self != leaf and g.excludes(h.id)) continue;
        if (h.id.len != 0) {
            for (chain.items) |*prev| {
                if (!eq(prev.id, h.id)) continue;
                prev.* = h;
                break;
            } else try chain.append(self.arena, h);
        } else try chain.append(self.arena, h);
    }
}
fn earlier(_: void, x: Middleware, y: Middleware) bool {
    return x.priority < y.priority;
}
pub const Entry = struct { pattern: Pattern, chain: []const Middleware };

/// The decision tree of Go: host, method, then one level for each path segment. Read only after `freeze`.
const Node = struct {
    leaf: ?*const Entry = null,
    /// The key "/" is "{$}".
    literals: std.StringHashMapUnmanaged(*Node) = .empty,
    single: ?*Node = null,
    multi: ?*const Entry = null,

    fn add(node: *Node, a: A, entry: *const Entry) A.Error!void {
        var n = node;
        for (entry.pattern.parts) |seg| {
            const slot: *?*Node = switch (seg.kind) {
                .rest => {
                    n.multi = entry;
                    return;
                },
                .one => &n.single,
                .literal, .end => {
                    const found = try n.literals.getOrPut(a, seg.text);
                    if (!found.found_existing) found.value_ptr.* = try create(a);
                    n = found.value_ptr.*;
                    continue;
                },
            };
            if (slot.* == null) slot.* = try create(a);
            n = slot.* orelse return;
        }
        n.leaf = entry;
    }

    fn create(a: A) A.Error!*Node {
        const n = try a.create(Node);
        n.* = .{};
        return n;
    }

    fn literal(node: *const Node, segment: S) ?*const Node {
        if (m.findScalar(u8, segment, '%') == null) return node.literals.get(segment);
        var it = node.literals.iterator();
        while (it.next()) |item| {
            if (Pattern.literalEql(segment, item.key_ptr.*)) return item.value_ptr.*;
        }
        return null;
    }

    /// `slash` matches as if the path had one more "/" at its end, without building that string.
    /// The recursion is no deeper than the longest pattern.
    fn find(node: *const Node, path: S, slash: bool) ?*const Entry {
        if (path.len == 0 and !slash) return node.leaf;
        // A trailing slash is its own segment, which "{$}" and "{...}" match and "{x}" does not.
        if (path.len == 0 or (path.len == 1 and !slash)) {
            if (node.literals.get("/")) |child| {
                if (child.leaf) |entry| return entry;
            }
            return node.multi;
        }
        const tail = path[1..];
        const n = m.findScalar(u8, tail, '/') orelse tail.len;
        if (node.literal(tail[0..n])) |child| {
            if (child.find(tail[n..], slash)) |entry| return entry;
        }
        if (node.single) |child| {
            if (child.find(tail[n..], slash)) |entry| return entry;
        }
        return node.multi;
    }
};

const Branch = struct { method: S, node: *Node };

/// The methods of one host. "" takes any method.
const Tree = struct {
    branches: std.ArrayList(Branch) = .empty,

    fn root(tree: Tree, method: S) ?*const Node {
        for (tree.branches.items) |b| if (eq(b.method, method)) return b.node;
        return null;
    }

    fn add(tree: *Tree, a: A, entry: *const Entry) A.Error!void {
        const method = entry.pattern.method;
        for (tree.branches.items) |b| if (eq(b.method, method)) return b.node.add(a, entry);
        const node = try Node.create(a);
        try tree.branches.append(a, .{ .method = method, .node = node });
        try node.add(a, entry);
    }

    fn find(tree: Tree, method: S, path: S, slash: bool) ?*const Entry {
        if (tree.root(method)) |node| if (node.find(path, slash)) |entry| return entry;
        if (eq(method, "HEAD")) {
            if (tree.root("GET")) |node| if (node.find(path, slash)) |entry| return entry;
        }
        if (method.len != 0) {
            if (tree.root("")) |node| return node.find(path, slash);
        }
        return null;
    }
};

fn endsWithSlash(path: S) bool {
    return path.len != 0 and path[path.len - 1] == '/';
}

/// Go's exactMatch: a "{...}" that matched something is not exact.
fn exact(found: ?*const Entry, path: S, slash: bool) bool {
    const entry = found orelse return false;
    const parts = entry.pattern.parts;
    if (parts[parts.len - 1].kind != .rest) return true;
    if (!slash and !endsWithSlash(path)) return false;
    return parts.len == m.countScalar(u8, path, '/') + @intFromBool(slash);
}

fn load(self: *const Self, root: *Self, entries: *std.ArrayList(Entry)) BuildError!void {
    if (self.action) |action| {
        var reason: S = "";
        const p = Pattern.parseReason(self.arena, self.method, self.prefix, &reason) catch |err| {
            if (err == error.InvalidPattern) root.diagnostic = try self.arena.print("parsing \"{s}{s}{s}\": {s}", .{
                self.method, if (self.method.len == 0) "" else " ", self.prefix, reason,
            });
            return err;
        };
        for (entries.items) |other| if (p.conflictsWith(other.pattern)) {
            root.diagnostic = try self.arena.print("pattern \"{s}\" conflicts with pattern \"{s}\":\n{s}", .{
                p.str, other.pattern.str, try Pattern.describeConflict(self.arena, p, other.pattern),
            });
            return error.Conflict;
        };
        var chain: Chain = .empty;
        try self.collect(self, &chain);
        m.sort(Middleware, chain.items, {}, earlier);
        try chain.append(self.arena, .{ .call = action, .data = self.data });
        try entries.append(self.arena, .{ .pattern = p, .chain = chain.items });
    }
    for (self.children.items) |child| try child.load(root, entries);
}
fn missing(e: *Event) Event.Error!void {
    return e.fail(404, "", .none);
}
pub fn buildMux(self: *Self) BuildError!Mux {
    if (!self.hasRoute("", "/")) _ = try self.route("", "/", missing);
    return self.freeze();
}
/// The route table. It and the router's strings live in the router's arena.
pub fn freeze(self: *Self) BuildError!Mux {
    const a = self.arena;
    self.diagnostic = "";
    var entries: std.ArrayList(Entry) = .empty;
    try self.load(self, &entries);
    var any_host: Tree = .{};
    var hosts: std.StringHashMapUnmanaged(Tree) = .empty;
    for (entries.items) |*entry| {
        const host = entry.pattern.host;
        const tree = if (host.len == 0) &any_host else blk: {
            const found = try hosts.getOrPut(a, host);
            if (!found.found_existing) found.value_ptr.* = .{};
            break :blk found.value_ptr;
        };
        try tree.add(a, entry);
    }
    return .{ .entries = entries.items, .any_host = any_host, .hosts = hosts };
}

/// Matching takes no lock and no memory.
pub const Mux = struct {
    entries: []const Entry,
    any_host: Tree,
    hosts: std.StringHashMapUnmanaged(Tree),

    pub const Match = union(enum) { found: *const Entry, redirect, missing, method };

    fn hostTree(self: *const Mux, host: S) ?Tree {
        return if (host.len == 0) null else self.hosts.get(host);
    }
    fn find(self: *const Mux, host: S, method: S, path: S, slash: bool) ?*const Entry {
        if (self.hostTree(host)) |tree| if (tree.find(method, path, slash)) |entry| return entry;
        return self.any_host.find(method, path, slash);
    }
    pub fn match(self: Mux, method: S, path: S) Match {
        return self.matchHost("", method, path);
    }
    /// `path` is escaped and already clean.
    pub fn matchHost(self: Mux, host: S, method: S, path: S) Match {
        const found = self.find(host, method, path, false);
        const open = path.len != 0 and !endsWithSlash(path);
        if (open and !exact(found, path, false) and exact(self.find(host, method, path, true), path, true)) return .redirect;
        if (found) |entry| return .{ .found = entry };
        for ([_]?Tree{ self.hostTree(host), self.any_host }) |tree| {
            for ((tree orelse continue).branches.items) |b| {
                if (b.method.len == 0) continue;
                if (b.node.find(path, false) != null or (open and b.node.find(path, true) != null)) return .method;
            }
        }
        return .missing;
    }
    fn allow(self: Mux, a: A, host: S, path: S) A.Error!S {
        var names: std.ArrayList(S) = .empty;
        for ([_]?Tree{ self.hostTree(host), self.any_host }) |tree| {
            for ((tree orelse continue).branches.items) |b| {
                if (b.method.len == 0) continue;
                if (b.node.find(path, false) == null and (endsWithSlash(path) or b.node.find(path, true) == null)) continue;
                try names.append(a, b.method);
                if (eq(b.method, "GET")) try names.append(a, "HEAD");
            }
        }
        m.sort(S, names.items, {}, struct {
            fn less(_: void, x: S, y: S) bool {
                return m.lessThan(u8, x, y);
            }
        }.less);
        var out: std.ArrayList(u8) = .empty;
        for (names.items, 0..) |name, i| {
            if (i != 0 and eq(name, names.items[i - 1])) continue;
            if (out.items.len != 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, name);
        }
        return out.items;
    }
    /// Run error serialization before the optional request cleanup hook.
    pub fn serve(self: Mux, e: *Event, after: ?Handler) Event.Error!void {
        self.dispatch(e) catch |err| e.handleError(err) catch |write_err| {
            if (after) |finish| try finish(e);
            return write_err;
        };
        if (after) |finish| try finish(e);
    }
    pub fn dispatch(self: Mux, e: *Event) Event.Error!void {
        if (eq(e.path, "*")) {
            try e.header("Connection", "close");
            return e.noContent(400);
        }
        const connect = eq(e.method, "CONNECT");
        var host: S = "";
        if (self.hosts.count() != 0) {
            host = e.requestHeader("Host");
            if (!connect) host = stripPort(host);
        }
        const path = if (connect) e.path else try cleanPath(e.arena, e.path);
        const result = self.matchHost(host, e.method, path);
        if (result == .redirect) return redirectTo(e, path, true);
        if (!eq(path, e.path)) return redirectTo(e, path, false);
        switch (result) {
            .found => |entry| {
                e.pattern = entry.pattern;
                e.chain = entry.chain;
                e.cursor = 0;
                try e.next();
            },
            .redirect => unreachable, // returned above
            .method => {
                try e.header("Allow", try self.allow(e.arena, host, path));
                try plainError(e, 405, "Method Not Allowed\n");
            },
            .missing => try plainError(e, 404, "404 page not found\n"),
        }
    }
};

/// Go's http.Error.
fn plainError(e: *Event, code: u10, text: S) Event.Error!void {
    try e.header("Content-Type", "text/plain; charset=utf-8");
    try e.header("X-Content-Type-Options", "nosniff");
    try e.string(code, text);
}

fn stripPort(host: S) S {
    const colon = m.findScalarLast(u8, host, ':') orelse return host;
    if (m.startsWith(u8, host, "[")) {
        return if (colon > 1 and host[colon - 1] == ']') host[1 .. colon - 1] else host;
    }
    return if (m.findScalar(u8, host, ':') == colon) host[0..colon] else host;
}

/// The redirect of ServeMux: 307 to the escaped path, with the body that net/http writes.
fn redirectTo(e: *Event, path: S, slash: bool) Event.Error!void {
    var url: std.Io.Writer.Allocating = .init(e.arena);
    const w = &url.writer;
    for (path) |c| {
        // What may stay in an escaped path. A backslash may not: browsers read "/\host" as "//host".
        if (std.ascii.isAlphanumeric(c) or m.findScalar(u8, "-_.~!$&'()*+,;=:@[]%/", c) != null) {
            try w.writeByte(c);
        } else try w.print("%{X:0>2}", .{c});
    }
    if (slash) try w.writeByte('/');
    if (e.query_string.len != 0) {
        try w.writeByte('?');
        for (e.query_string) |c| {
            if (c > 32 and c < 127) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
        }
    }
    const location = url.written();
    try e.header("Location", location);
    const get_request = eq(e.method, "GET");
    if ((!get_request and !eq(e.method, "HEAD")) or e.responseHeader("Content-Type").len != 0) return e.noContent(307);
    try e.header("Content-Type", "text/html; charset=utf-8");
    e.noContent(307);
    if (!get_request) return;
    var body: std.Io.Writer.Allocating = .init(e.arena);
    try body.writer.writeAll("<a href=\"");
    for (location) |c| switch (c) {
        '&' => try body.writer.writeAll("&amp;"),
        '<' => try body.writer.writeAll("&lt;"),
        '>' => try body.writer.writeAll("&gt;"),
        '"' => try body.writer.writeAll("&#34;"),
        '\'' => try body.writer.writeAll("&#39;"),
        else => try body.writer.writeByte(c),
    };
    try body.writer.writeAll("\">Temporary Redirect</a>.\n\n");
    try e.string(307, body.written());
}

test "RouterGroup, Route bind, unbind, priority, wildcards and HEAD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root: Self = .{ .arena = arena.allocator() };
    try root.bind(.{ .id = "root", .call = missing });
    const g = try root.group("/a/b");
    try g.bindFunc(missing);
    const r = try g.route("GET", "/{param}", missing);
    try r.unbind("root");
    try r.bind(.{ .id = "first", .priority = -1, .call = missing });
    _ = try g.route("GET", "/1", missing);
    _ = try root.route("", "/any", missing);
    _ = try root.route("POST", "/files/{path...}", missing);
    try std.testing.expect(root.hasRoute("POST", "/files/"));
    const mux = try root.freeze();
    const entry = mux.match("HEAD", "/a/b/456").found;
    try std.testing.expect(entry.chain.len == 3 and eq(entry.chain[0].id, "first"));
    try std.testing.expectEqualStrings("456", entry.pattern.capture("/a/b/456", "param"));
    try std.testing.expect(mux.match("GET", "/a/b/1").found.pattern.parts[2].kind == .literal);
    try std.testing.expect(mux.match("POST", "/files") == .redirect);
    try std.testing.expect(mux.match("PUT", "/a/b/1") == .method);
    for ([_]S{ "GET", "OPTIONS", "PATCH", "PUT", "POST", "DELETE" }) |method| try std.testing.expect(mux.match(method, "/any") == .found);
}

/// The common path is already canonical and stays borrowed.
fn cleanPath(a: A, path: S) A.Error!S {
    if (m.startsWith(u8, path, "/") and m.find(u8, path, "//") == null and m.find(u8, path, "/.") == null) return path;
    var out: std.ArrayList(u8) = .empty;
    var it = m.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or eq(segment, ".")) continue;
        if (eq(segment, "..")) {
            out.shrinkRetainingCapacity(m.findScalarLast(u8, out.items, '/') orelse 0);
        } else {
            try out.append(a, '/');
            try out.appendSlice(a, segment);
        }
    }
    if (out.items.len == 0 or m.endsWith(u8, path, "/")) try out.append(a, '/');
    return out.items;
}

test "RouterGroupGroup, RouteAliases and HasRoute" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root: Self = .{ .arena = arena.allocator() };
    const one = try root.group("test1");
    const two = try root.group("test2");
    try std.testing.expect(root.children.items.len == 2 and eq(one.prefix, "test1") and eq(two.prefix, "test2"));
    try std.testing.expectEqualStrings("", (try root.any("/test", missing)).method);
    try std.testing.expectEqualStrings("GET", (try root.get("/test", missing)).method);
    try std.testing.expectEqualStrings("SEARCH", (try root.search("/test", missing)).method);
    try std.testing.expectEqualStrings("POST", (try root.post("/test", missing)).method);
    try std.testing.expectEqualStrings("DELETE", (try root.delete("/test", missing)).method);
    try std.testing.expectEqualStrings("PATCH", (try root.patch("/test", missing)).method);
    try std.testing.expectEqualStrings("PUT", (try root.put("/test", missing)).method);
    try std.testing.expectEqualStrings("HEAD", (try root.head("/test", missing)).method);
    try std.testing.expectEqualStrings("OPTIONS", (try root.options("/test", missing)).method);

    try std.testing.expect(one.children.items.len == 0 and two.children.items.len == 0);
    _ = try root.any("/any", missing);
    _ = try root.get("/base", missing);
    _ = try root.delete("/base", missing);
    const sub = try root.group("/sub1");
    _ = try sub.get("/a", missing);
    _ = try sub.post("/a", missing);
    const sub2 = try sub.group("/sub2");
    _ = try sub2.get("/b", missing);
    _ = try sub2.get("/b/{test}", missing);
    _ = try root.get("/c/", missing);
    _ = try root.get("/d/{test...}", missing);
    for ([_]struct { S, S, bool }{
        .{ "GET", "", false },
        .{ "", "/any", true },
        .{ "POST", "/base", false },
        .{ "GET", "/base", true },
        .{ "DELETE", "/base", true },
        .{ "GET", "/sub1", false },
        .{ "GET", "/sub1/a", true },
        .{ "POST", "/sub1/a", true },
        .{ "DELETE", "/sub1/a", false },
        .{ "GET", "/sub2/b", false },
        .{ "GET", "/sub1/sub2/b", true },
        .{ "GET", "/sub1/sub2/b/{test}", true },
        .{ "GET", "/sub1/sub2/b/{test2}", false },
        .{ "GET", "/c/{test...}", true },
        .{ "GET", "/d/", true },
    }) |tc| try std.testing.expect(root.hasRoute(tc[0], tc[1]) == tc[2]);
}

test "ServeMux CleanPath, trailing slash, method allow and conflicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { S, S }{
        .{ "//", "/" },    .{ "/x", "/x" },             .{ "//x", "/x" },
        .{ "x//", "/x/" }, .{ "a//b/////c", "/a/b/c" }, .{ "/foo/../bar/./..//baz", "/baz" },
    }) |tc| try std.testing.expectEqualStrings(tc[1], try cleanPath(a, tc[0]));
    var root: Self = .{ .arena = a };
    _ = try root.post("/a/", missing);
    _ = try root.get("/a/", missing);
    const mux = try root.freeze();
    var e: Event = .{ .arena = a, .path = "/a", .query_string = "x=1" };
    try mux.dispatch(&e);
    try std.testing.expectEqualStrings("/a/?x=1", e.responseHeader("Location"));
    try std.testing.expect(e.status() == 307);
    var other: Event = .{ .arena = a, .method = "PUT", .path = "/a/" };
    try mux.dispatch(&other);
    try std.testing.expect(other.status() == 405);
    try std.testing.expectEqualStrings("GET, HEAD, POST", other.responseHeader("Allow"));
    _ = try root.get("/{a}/b", missing);
    try std.testing.expectError(error.Conflict, root.freeze());
}

fn trace(e: *Event, label: S) Event.Error!void {
    const prev = if (e.get("trace")) |v| v.string else "";
    try e.set("trace", .{ .string = try m.concat(e.arena, u8, &.{ prev, label }) });
}
fn calls(e: *Event) S {
    return if (e.get("trace")) |v| v.string else "";
}
fn record(comptime label: S) Handler {
    return struct {
        fn run(e: *Event) Event.Error!void {
            try trace(e, label);
            try e.next();
        }
    }.run;
}
test "RouterGroup and Route BindFunc, Bind and Unbind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parent: Self = .{ .arena = a };
    const g = try parent.group("/group");
    const r = try g.get("/test", missing);
    for ([_]*Self{ g, r }) |node| {
        var anonymous: Self = .{ .arena = a };
        try anonymous.bindFunc(record("a"));
        try anonymous.bindFunc(record("b"));
        try anonymous.bindFunc(record("c"));
        var e: Event = .{ .arena = a, .chain = anonymous.handlers.items };
        try e.next();
        try std.testing.expectEqualStrings("abc", calls(&e));
        try node.unbind("test2");
        try node.bindFunc(record("a"));
        try node.bind(.{ .id = "test1", .call = record("b") });
        try node.bind(.{ .id = "test2", .call = record("c") });
        try std.testing.expect(!node.excludes("test2"));
        e = .{ .arena = a, .chain = node.handlers.items };
        try e.next();
        try std.testing.expectEqualStrings("abc", calls(&e));
        try node.bind(.{ .id = "test3", .call = record("d") });
        try node.unbind("");
        try node.unbind("test1");
        try node.unbind("test3");
        try std.testing.expect(node.excludes("test1") and node.excludes("test3"));
        e = .{ .arena = a, .chain = node.handlers.items };
        try e.next();
        try std.testing.expectEqualStrings("ac", calls(&e));
    }
}
fn traceRoot(e: *Event) Event.Error!void {
    try trace(e, "root_m:");
    e.next() catch |err| {
        try trace(e, "/error");
        return err;
    };
}
fn traceParam(e: *Event) Event.Error!void {
    try trace(e, "/");
    try trace(e, try e.pathValue("param"));
    return error.BadRequest;
}
fn cleanup(e: *Event) Event.Error!void {
    try trace(e, ":cleanup");
}
fn checkTrace(mux: Mux, a: A, method: S, path: S, expected: S) !void {
    var e: Event = .{ .arena = a, .path = path, .method = method };
    try mux.serve(&e, cleanup);
    try std.testing.expectEqualStrings(expected, calls(&e));
}
test "Router" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root: Self = .{ .arena = a };
    try root.bindFunc(traceRoot);
    _ = try root.any("/any", record("/any"));
    _ = try root.get("/a", record("/a"));
    const g = try root.group("/a/b");
    try g.bindFunc(record("a_b_group_m:"));
    const r = try g.get("/1", record("/1_get"));
    try r.bindFunc(record("1_get_m:"));
    _ = try g.post("/1", record("/1_post"));
    _ = try g.get("/{param}", traceParam);
    const mux = try root.buildMux();
    try checkTrace(mux, a, "GET", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "OPTIONS", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "PATCH", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "PUT", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "POST", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "DELETE", "/any", "root_m:/any:cleanup");
    try checkTrace(mux, a, "POST", "/a", "root_m:/error:cleanup");
    try checkTrace(mux, a, "GET", "/a", "root_m:/a:cleanup");
    try checkTrace(mux, a, "HEAD", "/a", "root_m:/a:cleanup");
    try checkTrace(mux, a, "GET", "/a/b/1", "root_m:a_b_group_m:1_get_m:/1_get:cleanup");
    try checkTrace(mux, a, "HEAD", "/a/b/1", "root_m:a_b_group_m:1_get_m:/1_get:cleanup");
    try checkTrace(mux, a, "POST", "/a/b/1", "root_m:a_b_group_m:/1_post:cleanup");
    try checkTrace(mux, a, "GET", "/a/b/456", "root_m:a_b_group_m:/456/error:cleanup");
}

test "RouterUnbind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root: Self = .{ .arena = a };
    const ga = try root.group("/group_a");
    const gb = try root.group("/group_b");
    inline for (.{ "root", "group_a", "group_b" }, 0..) |name, i| {
        const node = ([_]*Self{ &root, ga, gb })[i];
        inline for (.{ "_1", "_2", "_3" }) |suffix| {
            try node.bind(.{ .id = name ++ suffix, .call = record(name ++ suffix ++ ":") });
        }
    }
    try ga.unbind("root_1");
    try gb.unbind("root_2");
    const main = try root.get("/action", record("root_action"));
    try main.unbind("root_1");
    const ra = try ga.get("/action", record("group_a_action"));
    for ([_]S{ "root_2", "group_b_1", "group_a_1" }) |id| try ra.unbind(id);
    const rb = try gb.get("/action", record("group_b_action"));
    for ([_]S{ "group_b_3", "group_a_3", "root_3" }) |id| try rb.unbind(id);
    const mux = try root.buildMux();
    try checkTrace(mux, a, "GET", "/action", "root_2:root_3:root_action:cleanup");
    try checkTrace(mux, a, "GET", "/group_a/action", "root_3:group_a_2:group_a_3:group_a_action:cleanup");
    try checkTrace(mux, a, "GET", "/group_b/action", "root_1:group_b_1:group_b_2:group_b_action:cleanup");
}

test "ServeMux routing tree method, literal, single, end and remainder precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root: Self = .{ .arena = arena.allocator() };
    for ([_]S{
        "/item/",            "POST /item/{user}", "GET /item/{user}", "/item/{user}",
        "/item/{user}/{id}", "/item/{user}/new",  "/item/{$}",        "GET /headwins",
        "HEAD /headwins",    "/path/{p...}",      "/a/b/{$}",         "/a/b/{w}",
        "/a/b/{w...}",
    }) |spec| _ = try root.register(spec, missing);
    const mux = try root.freeze();
    for ([_]struct { S, S, S, S, S }{
        .{ "GET", "/item/jba", "GET", "user", "jba" },
        .{ "POST", "/item/jba", "POST", "user", "jba" },
        .{ "HEAD", "/item/jba", "GET", "user", "jba" },
        .{ "get", "/item/jba", "", "user", "jba" },
        .{ "POST", "/item/jba/17", "", "id", "17" },
        .{ "GET", "/item/jba/new", "", "id", "" },
        .{ "GET", "/item/", "", "user", "" },
        .{ "GET", "/item/jba/17/line2", "", "user", "" },
        .{ "GET", "/headwins", "GET", "", "" },
        .{ "HEAD", "/headwins", "HEAD", "", "" },
        .{ "GET", "/path/to/file", "", "p", "to/file" },
        .{ "GET", "/path/*", "", "p", "*" },
        .{ "GET", "/a/b/", "", "w", "" },
        .{ "GET", "/a/b/c", "", "w", "c" },
        .{ "GET", "/a/b/c/d", "", "w", "c/d" },
    }) |tc| {
        const entry = mux.match(tc[0], tc[1]).found;
        try std.testing.expectEqualStrings(tc[2], entry.pattern.method);
        try std.testing.expectEqualStrings(tc[4], entry.pattern.capture(tc[1], tc[3]));
    }
    try std.testing.expect(mux.match("GET", "/item") == .redirect);
}

fn testMux(a: A, specs: []const S) !Mux {
    const root = try a.create(Self);
    root.* = .{ .arena = a };
    for (specs) |spec| _ = try root.register(spec, noop);
    return root.freeze();
}
fn noop(e: *Event) Event.Error!void {
    e.noContent(200);
}
fn matched(mux: Mux, host: S, method: S, path: S) S {
    const result = mux.matchHost(host, method, path);
    return if (result == .found) result.found.pattern.str else "";
}

test "ServeMux RoutingNodeMatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { S, S, S, S, []const [2]S };
    const check = struct {
        fn run(al: A, specs: []const S, cases: []const Case) !void {
            const mux = try testMux(al, specs);
            for (cases) |tc| {
                const found = mux.find(tc[1], tc[0], tc[2], false);
                try std.testing.expectEqualStrings(tc[3], if (found) |f| f.pattern.str else "");
                for (tc[4]) |value| try std.testing.expectEqualStrings(value[1], found.?.pattern.capture(tc[2], value[0]));
            }
        }
    }.run;
    try check(a, &.{ "/a", "/a/b", "/a/{x}", "/g/h/i", "/g/{x}/j", "/a/b/{x...}", "/a/b/{y}", "/a/b/{$}" }, &.{
        .{ "GET", "", "/a", "/a", &.{} },
        .{ "Get", "", "/b", "", &.{} },
        .{ "Get", "", "/a/b", "/a/b", &.{} },
        .{ "Get", "", "/a/c", "/a/{x}", &.{.{ "x", "c" }} },
        .{ "Get", "", "/a/b/", "/a/b/{$}", &.{} },
        .{ "Get", "", "/a/b/c", "/a/b/{y}", &.{.{ "y", "c" }} },
        .{ "Get", "", "/a/b/c/d", "/a/b/{x...}", &.{.{ "x", "c/d" }} },
        .{ "Get", "", "/g/h/i", "/g/h/i", &.{} },
        .{ "Get", "", "/g/h/j", "/g/{x}/j", &.{.{ "x", "h" }} },
    });
    try check(a, &.{
        "/item/",           "POST /item/{user}", "GET /item/{user}",         "/item/{user}",  "/item/{user}/{id}",
        "/item/{user}/new", "/item/{$}",         "POST alt.com/item/{user}", "GET /headwins", "HEAD /headwins",
        "/path/{p...}",
    }, &.{
        .{ "GET", "", "/item/jba", "GET /item/{user}", &.{.{ "user", "jba" }} },
        .{ "POST", "", "/item/jba", "POST /item/{user}", &.{.{ "user", "jba" }} },
        .{ "HEAD", "", "/item/jba", "GET /item/{user}", &.{.{ "user", "jba" }} },
        .{ "get", "", "/item/jba", "/item/{user}", &.{.{ "user", "jba" }} },
        .{ "POST", "", "/item/jba/17", "/item/{user}/{id}", &.{ .{ "user", "jba" }, .{ "id", "17" } } },
        .{ "GET", "", "/item/jba/new", "/item/{user}/new", &.{.{ "user", "jba" }} },
        .{ "GET", "", "/item/", "/item/{$}", &.{} },
        .{ "GET", "", "/item/jba/17/line2", "/item/", &.{} },
        .{ "POST", "alt.com", "/item/jba", "POST alt.com/item/{user}", &.{.{ "user", "jba" }} },
        .{ "GET", "alt.com", "/item/jba", "GET /item/{user}", &.{.{ "user", "jba" }} },
        .{ "GET", "", "/item", "", &.{} },
        .{ "GET", "", "/headwins", "GET /headwins", &.{} },
        .{ "HEAD", "", "/headwins", "HEAD /headwins", &.{} },
        .{ "GET", "", "/path/to/file", "/path/{p...}", &.{.{ "p", "to/file" }} },
        .{ "GET", "", "/path/*", "/path/{p...}", &.{.{ "p", "*" }} },
    });
    try check(a, &.{"/a/b/{$}"}, &.{
        .{ "GET", "", "/a/b", "", &.{} },   .{ "GET", "", "/a/b/", "/a/b/{$}", &.{} },
        .{ "GET", "", "/a/b/c", "", &.{} }, .{ "GET", "", "/a/b/c/d", "", &.{} },
    });
    try check(a, &.{"/a/b/{w}"}, &.{
        .{ "GET", "", "/a/b", "", &.{} },                        .{ "GET", "", "/a/b/", "", &.{} },
        .{ "GET", "", "/a/b/c", "/a/b/{w}", &.{.{ "w", "c" }} }, .{ "GET", "", "/a/b/c/d", "", &.{} },
    });
    try check(a, &.{"/a/b/{w...}"}, &.{
        .{ "GET", "", "/a/b", "", &.{} },
        .{ "GET", "", "/a/b/", "/a/b/{w...}", &.{.{ "w", "" }} },
        .{ "GET", "", "/a/b/c", "/a/b/{w...}", &.{.{ "w", "c" }} },
        .{ "GET", "", "/a/b/c/d", "/a/b/{w...}", &.{.{ "w", "c/d" }} },
    });
    try check(a, &.{ "/a/b/{$}", "/a/b/{w}", "/a/b/{w...}" }, &.{
        .{ "GET", "", "/a/b", "", &.{} },
        .{ "GET", "", "/a/b/", "/a/b/{$}", &.{} },
        .{ "GET", "", "/a/b/c", "/a/b/{w}", &.{.{ "w", "c" }} },
        .{ "GET", "", "/a/b/c/d", "/a/b/{w...}", &.{.{ "w", "c/d" }} },
    });
}

test "ServeMux MatchingMethods, ExactMatch and EscapedPathsAndPatterns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hosts: []const S = &.{ "GET a.com/", "PUT b.com/", "POST /foo/{x}" };
    for ([_]struct { []const S, S, S, S }{
        .{ &.{"POST /"}, "", "/foo", "POST" },
        .{ &.{"GET /"}, "", "/foo", "GET, HEAD" },
        .{ hosts, "", "/foo", "" },
        .{ hosts, "", "/foo/bar", "POST" },
        .{ hosts, "a.com", "/foo/bar", "GET, HEAD, POST" },
        .{ hosts, "b.com", "/bar", "PUT" },
        .{ &.{"/"}, "", "/", "" },
    }) |tc| try std.testing.expectEqualStrings(tc[3], try (try testMux(a, tc[0])).allow(a, tc[1], tc[2]));
    for ([_]struct { S, S, bool }{
        .{ "/", "/a", false },
        .{ "/a", "/a", true },
        .{ "/a/{x...}", "/a/b", false },
        .{ "/a/{x}", "/a/b", true },
        .{ "/a/b/", "/a/b/", true },
        .{ "/a/b/{$}", "/a/b/", true },
        .{ "/a/", "/a/b/", false },
    }) |tc| {
        const mux = try testMux(a, &.{tc[0]});
        try std.testing.expectEqual(tc[2], exact(&mux.entries[0], tc[1], false));
    }
    const escaped = try testMux(a, &.{ "/a", "/%62", "/%7B/%7D", "/%x" });
    for ([_]struct { S, []const S }{
        .{ "/a", &.{ "/a", "/%61" } },
        .{ "/%62", &.{ "/b", "/%62" } },
        .{ "/%7B/%7D", &.{ "/{/}", "/%7b/}", "/{/%7d", "/%7B/%7D" } },
        .{ "/%x", &.{"/%25x"} },
    }) |tc| for (tc[1]) |path| try std.testing.expectEqualStrings(tc[0], matched(escaped, "", "GET", path));
}

const Answer = struct { S, S, S, u10, S };
/// Method, host, path, status and the matched pattern, or the Location of a redirect.
fn answers(a: A, mux: Mux, cases: []const Answer) !void {
    for (cases) |tc| {
        var e: Event = .{ .arena = a, .method = tc[0], .path = tc[2], .incoming = try a.dupe(Event.Pair, &.{.{ .key = "Host", .value = tc[1] }}) };
        try mux.serve(&e, null);
        errdefer std.debug.print("{s} {s}{s}: {d}\n", .{ tc[0], tc[1], tc[2], e.status() });
        try std.testing.expectEqual(tc[3], e.status());
        const got = if (e.status() == 307) e.responseHeader("Location") else if (e.pattern) |p| p.str else "";
        try std.testing.expectEqualStrings(tc[4], got);
    }
}

test "ServeMux Handler, FindHandler and slash redirects of host patterns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try answers(a, try testMux(a, &.{ "/dir/", "/search", "codesearch.google.com/search", "codesearch.google.com/", "example.com/" }), &.{
        .{ "GET", "google.com", "/", 404, "" },
        .{ "GET", "google.com", "/dir", 307, "/dir/" },
        .{ "GET", "google.com", "/dir/", 200, "/dir/" },
        .{ "GET", "google.com", "/dir/file", 200, "/dir/" },
        .{ "GET", "google.com", "/search", 200, "/search" },
        .{ "GET", "google.com", "/search/", 404, "" },
        .{ "GET", "google.com", "/search/foo", 404, "" },
        .{ "GET", "codesearch.google.com", "/search", 200, "codesearch.google.com/search" },
        .{ "GET", "codesearch.google.com", "/search/", 200, "codesearch.google.com/" },
        .{ "GET", "codesearch.google.com", "/search/foo", 200, "codesearch.google.com/" },
        .{ "GET", "codesearch.google.com", "/", 200, "codesearch.google.com/" },
        .{ "GET", "codesearch.google.com:443", "/", 200, "codesearch.google.com/" },
        .{ "GET", "images.google.com", "/search", 200, "/search" },
        .{ "GET", "images.google.com", "/search/", 404, "" },
        .{ "GET", "images.google.com", "/search/foo", 404, "" },
        .{ "GET", "google.com", "/../search", 307, "/search" },
        .{ "GET", "google.com", "/dir/..", 307, "/" },
        .{ "GET", "google.com", "/dir/./file", 307, "/dir/file" },
        .{ "CONNECT", "google.com", "/dir", 307, "/dir/" },
        .{ "CONNECT", "google.com", "/../search", 404, "" },
        .{ "CONNECT", "google.com", "/dir/..", 200, "/dir/" },
        .{ "CONNECT", "google.com", "/dir/./file", 200, "/dir/" },
    });
    try answers(a, try testMux(a, &.{ "/", "/foo/", "/foo", "/bar/", "//foo" }), &.{
        .{ "GET", "", "/", 200, "/" },
        .{ "GET", "", "//", 307, "/" },
        .{ "GET", "", "/foo/../bar/./..//baz", 307, "/baz" },
        .{ "GET", "", "/foo", 200, "/foo" },
        .{ "GET", "", "/foo/x", 200, "/foo/" },
        .{ "GET", "", "/bar/x", 200, "/bar/" },
        .{ "GET", "", "/bar", 307, "/bar/" },
        .{ "CONNECT", "", "/", 200, "/" },
        .{ "CONNECT", "", "//", 200, "/" },
        .{ "CONNECT", "", "//foo", 200, "//foo" },
        .{ "CONNECT", "", "/foo/../bar/./..//baz", 200, "/foo/" },
        .{ "CONNECT", "", "/foo", 200, "/foo" },
        .{ "CONNECT", "", "/foo/x", 200, "/foo/" },
        .{ "CONNECT", "", "/bar/x", 200, "/bar/" },
        .{ "CONNECT", "", "/bar", 307, "/bar/" },
        .{ "GET", "", "*", 400, "" },
    });
    try answers(a, try testMux(a, &.{
        "example.com/pkg/foo/", "example.com/pkg/bar", "example.com/pkg/bar/", "example.com:3000/pkg/connect/",
        "example.com:9000/",    "/pkg/baz/",           "example.com/a%2fb/",
    }), &.{
        .{ "GET", "example.com", "/", 404, "" },
        .{ "GET", "example.com", "/pkg/foo", 307, "/pkg/foo/" },
        .{ "GET", "example.com", "/pkg/bar", 200, "example.com/pkg/bar" },
        .{ "GET", "example.com", "/pkg/bar/", 200, "example.com/pkg/bar/" },
        .{ "GET", "example.com", "/pkg/baz", 307, "/pkg/baz/" },
        .{ "GET", "example.com:3000", "/pkg/foo", 307, "/pkg/foo/" },
        .{ "CONNECT", "example.com", "/", 404, "" },
        .{ "CONNECT", "example.com:3000", "/", 404, "" },
        .{ "CONNECT", "example.com:9000", "/", 200, "example.com:9000/" },
        .{ "CONNECT", "example.com", "/pkg/foo", 307, "/pkg/foo/" },
        .{ "CONNECT", "example.com:3000", "/pkg/foo", 404, "" },
        .{ "CONNECT", "example.com:3000", "/pkg/baz", 307, "/pkg/baz/" },
        .{ "CONNECT", "example.com:3000", "/pkg/connect", 307, "/pkg/connect/" },
        .{ "GET", "example.com", "/a%2fb", 307, "/a%2fb/" },
    });
    // Go issues 65624, 67657 and 73688.
    try answers(a, try testMux(a, &.{"/{x}/"}), &.{ .{ "GET", "", "/", 404, "" }, .{ "POST", "", "/foo", 307, "/foo/" } });
    try answers(a, try testMux(a, &.{"GET /{x}/"}), &.{.{ "GET", "", "/", 404, "" }});
    try answers(a, try testMux(a, &.{"POST /test/"}), &.{ .{ "POST", "", "/test", 307, "/test/" }, .{ "POST", "", "/test/", 200, "POST /test/" } });
    for ([_]S{ "//foo.txt", "///foo.txt", "/../../foo.txt" }) |path| {
        try answers(a, try testMux(a, &.{}), &.{.{ "GET", "test", path, 307, "/foo.txt" }});
    }
}

test "ServeMux redirect query and body, RegisterErr and RegisterConflict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mux = try testMux(a, &.{ "/testOne", "/testTwo/", "/testThree", "/testThree/" });
    var e: Event = .{ .arena = a, .path = "/testTwo", .query_string = "a=1&b=2&a=3" };
    try mux.serve(&e, null);
    try std.testing.expectEqualStrings("/testTwo/?a=1&b=2&a=3", e.responseHeader("Location"));
    try std.testing.expectEqualStrings("text/html; charset=utf-8", e.responseHeader("Content-Type"));
    try std.testing.expectEqualStrings("<a href=\"/testTwo/?a=1&amp;b=2&amp;a=3\">Temporary Redirect</a>.\n\n", e.output);
    for ([_]S{ "HEAD", "POST" }) |method| {
        var other: Event = .{ .arena = a, .method = method, .path = "/testTwo" };
        try mux.serve(&other, null);
        try std.testing.expectEqualStrings("", other.output);
        try std.testing.expectEqualStrings(if (method[0] == 'H') "text/html; charset=utf-8" else "", other.responseHeader("Content-Type"));
    }
    // A backslash must not survive into Location.
    var sly: Event = .{ .arena = a, .path = "/\\evil.com/.." };
    try mux.serve(&sly, null);
    try std.testing.expectEqualStrings("/", sly.responseHeader("Location"));
    var none: Event = .{ .arena = a, .path = "/nothing" };
    try mux.serve(&none, null);
    try std.testing.expectEqualStrings("404 page not found\n", none.output);

    var root: Self = .{ .arena = a };
    _ = try root.register("/{x", noop);
    try std.testing.expectError(error.InvalidPattern, root.freeze());
    try std.testing.expectEqualStrings("parsing \"/{x\": at offset 1: bad wildcard segment (must end with '}')", root.diagnostic);
    var twice: Self = .{ .arena = a };
    _ = try twice.register("/a/{x}/", noop);
    _ = try twice.register("/a/{y}/{z...}", noop);
    try std.testing.expectError(error.Conflict, twice.freeze());
    try std.testing.expect(m.find(u8, twice.diagnostic, "matches the same requests as") != null);
    try std.testing.expectError(error.InvalidPattern, twice.register(" /a", noop));
}
