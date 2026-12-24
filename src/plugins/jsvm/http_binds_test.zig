// Partial port of: plugins/jsvm/binds_test.go (only TestRouterBindsCount, TestRouterBinds, TestBindApisCount,
// TestBindCoreRequestInfo, TestBindCoreMiddleware)
const std = @import("std");
const jsvm = @import("jsvm.zig");
const http_binds = @import("http_binds.zig");
const TestApp = @import("../../core/test_app.zig").TestApp;
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
const ApiEvent = @import("../../apis/ApiEvent.zig");
const base = @import("../../apis/base.zig");
const request_hooks = @import("../../apis/request_hooks.zig");
const testing = std.testing;
const Bytes = []const u8;

const Fixture = struct {
    t: TestApp,
    plugin: jsvm.Plugin,
    timing: [64]@import("../../apis/middlewares/rate_limit.zig").Slot,
    router: *Router,
    mux: Router.Mux,
    hooks: request_hooks.Hooks,

    fn init(f: *Fixture, script: Bytes) !void {
        f.timing = @splat(.{});
        f.t = try .init();
        errdefer f.t.deinit();
        try f.t.tmp.dir.createDirPath(testing.io, "pb_hooks");
        try f.t.tmp.dir.writeFile(testing.io, .{ .sub_path = "pb_hooks/main.pb.js", .data = script });
        const arena = f.t.arena.allocator();
        const dir = try arena.print(".zig-cache/tmp/{s}/pb_hooks", .{f.t.tmp.sub_path});
        var diagnostic: Bytes = "";
        defer testing.allocator.free(diagnostic);
        f.plugin.init(testing.allocator, f.t.app, .{ .hooks_dir = dir, .diagnostic = &diagnostic }) catch |err| {
            std.debug.print("{s}\n", .{diagnostic});
            return err;
        };
        errdefer f.plugin.deinit();
        f.router = try base.newRouter(arena);
        try http_binds.bind(&f.plugin, f.router);
        f.mux = try f.router.buildMux();
        f.hooks = .init(testing.allocator, testing.io);
        errdefer f.hooks.deinit();
        try http_binds.bindRequestHooks(&f.plugin, &f.hooks);
    }

    fn deinit(f: *Fixture) void {
        f.hooks.deinit();
        f.plugin.deinit();
        f.t.deinit();
    }

    const Request = struct {
        method: Bytes = "GET",
        path: Bytes,
        query: Bytes = "",
        headers: []const Event.Pair = &.{},
        body: Bytes = "",
        /// "collection/email" of who asks.
        auth: ?[2]Bytes = null,
    };

    fn send(f: *Fixture, arena: std.mem.Allocator, request: Request) !Event {
        var e: Event = .{ .arena = arena, .io = testing.io, .method = request.method, .path = request.path, .query_string = request.query, .incoming = request.headers, .body = request.body, .length = request.body.len };
        const handler: base.Handler = .{ .app = f.t.app, .mux = f.mux, .hooks = &f.hooks, .timing = &f.timing };
        try handler.serve(&e, null);
        return e;
    }
};

fn expectStatus(path: Bytes, response: Event) !void {
    const code: u10 = if (std.mem.eql(u8, path, "/throws")) 400 else 200;
    testing.expectEqual(code, response.status()) catch |err| {
        std.debug.print("{s}: {s}\n", .{ path, response.output });
        return err;
    };
}

fn expect(response: Event, code: u10, body: Bytes) !void {
    testing.expectEqual(code, response.status()) catch |err| {
        std.debug.print("{s}\n", .{response.output});
        // What only the log shows, such as the error of the script.
        if (response.failure) |failure| if (failure.raw == .text) std.debug.print("{s}\n", .{failure.raw.text});
        return err;
    };
    if (std.mem.indexOf(u8, response.output, body) == null) try testing.expectEqualStrings(body, response.output);
}

test "TestRouterBindsCount, TestRouterBinds" {
    var f: Fixture = undefined;
    // The counters of the Go test are response headers, one value for each call.
    try f.init(
        \\routerAdd("GET", "/test", (e) => {
        \\    e.response.header().add("X-Route", "1")
        \\}, (e) => {
        \\    e.response.header().add("X-Route", "1")
        \\    return e.next()
        \\})
        \\// Promise is not technically supported as return result
        \\// but we try to resolve it at least for thrown errors
        \\routerAdd("GET", "/error", async (e) => {
        \\    throw new ApiError(456, 'test', null)
        \\})
        \\routerUse((e) => {
        \\    e.response.header().add("X-Global", "1")
        \\    return e.next()
        \\})
    );
    defer f.deinit();
    try testing.expectEqual(1, f.plugin.routes.uses.items.len);
    try testing.expectEqual(2, f.plugin.routes.routes.items.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { Bytes, usize, usize, u10 }{ .{ "/test", 2, 1, 200 }, .{ "/error", 0, 1, 456 } }) |s| {
        const response = try f.send(arena.allocator(), .{ .path = s[0] });
        try testing.expectEqual(s[1], count(response, "X-Route"));
        try testing.expectEqual(s[2], count(response, "X-Global"));
        // 0 when nothing was written: the server sends 200.
        try testing.expectEqual(s[3], if (response.status() == 0) 200 else response.status());
    }
}

fn count(response: Event, name: Bytes) usize {
    var n: usize = 0;
    for (response.headers.items) |pair| n += @intFromBool(std.mem.eql(u8, pair.key, name));
    return n;
}

test "routes, middlewares and returned errors" {
    var f: Fixture = undefined;
    try f.init(
        \\routerUse((e) => { e.response.header().add("X-Global", "1"); return e.next() })
        \\routerAdd("GET", "/test", (e) => {
        \\    return e.json(200, { global: e.response.header().get("X-Global"), route: e.get("route") })
        \\}, (e) => { e.set("route", (e.get("route") || 0) + 1); return e.next() })
        \\routerAdd("GET", "/error", async (e) => { throw new ApiError(456, "test", null) })
        \\routerAdd("GET", "/returned", (e) => e.badRequestError("returned", null))
        \\routerAdd("get", "/hello/{name}", (e) => e.json(200, { hello: e.request.pathValue("name") }))
        \\routerAdd("GET", "/caught", (e) => e.next(), new Middleware((e) => {
        \\    try { e.next() } catch (err) {}
        \\    return e.string(200, "caught")
        \\}, -1, "outer"))
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(try f.send(a, .{ .path = "/test" }), 200, "{\"global\":\"1\",\"route\":1}");
    try expect(try f.send(a, .{ .path = "/error" }), 456, "\"message\":\"Test.\"");
    try expect(try f.send(a, .{ .path = "/returned" }), 400, "\"message\":\"Returned.\"");
    try expect(try f.send(a, .{ .path = "/hello/a%20b" }), 200, "{\"hello\":\"a b\"}");
    try expect(try f.send(a, .{ .path = "/caught" }), 200, "caught");
    try expect(try f.send(a, .{ .path = "/nothing" }), 404, "");
}

test "the request and the response of a script" {
    var f: Fixture = undefined;
    try f.init(
        \\routerAdd("POST", "/echo", (e) => {
        \\    const r = e.request
        \\    e.response.header().set("X-Method", r.method)
        \\    e.setCookie(new Cookie({ name: "a", value: "b c", path: "/", httpOnly: true, sameSite: 2 }))
        \\    const data = new DynamicModel({ name: "", age: 0 })
        \\    e.bindBody(data)
        \\    const info = e.requestInfo()
        \\    return e.json(201, {
        \\        url: r.url.string(), path: r.url.path, q: r.url.query().get("q"), all: r.url.query().values("q"),
        \\        header: r.header.get("x-custom"), raw: toString(r.body), name: data.name, age: data.age,
        \\        cookie: r.cookie("session").value, cookies: r.cookies().length, ip: e.remoteIP(), real: e.realIP(),
        \\        su: e.hasSuperuserAuth(), auth: e.auth, info: [info.method, info.query.q, info.headers.x_custom, info.body.name, info.hasSuperuserAuth()],
        \\    })
        \\})
        \\routerAdd("GET", "/text", (e) => e.string(200, "a"))
        \\routerAdd("GET", "/html", (e) => e.html(200, "<p>"))
        \\routerAdd("GET", "/xml", (e) => e.xml(200, "a<b"))
        \\routerAdd("GET", "/blob", (e) => e.blob(200, "a/b", [104, 105]))
        \\routerAdd("GET", "/stream", (e) => e.stream(200, "a/b", "streamed"))
        \\routerAdd("GET", "/none", (e) => e.noContent(204))
        \\routerAdd("GET", "/redirect", (e) => e.redirect(307, "/text"))
        \\routerAdd("GET", "/write", (e) => { e.response.writeHeader(202); e.response.write("w") })
        \\routerAdd("GET", "/find", (e) => e.json(200, e.app.findAuthRecordByEmail("users", "test@example.com")))
        \\routerAdd("GET", "/missing", (e) => e.app.findCollectionByNameOrId("missing"))
        \\routerAdd("GET", "/files/{path...}", $apis.static(".", false))
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const response = try f.send(a, .{ .method = "POST", .path = "/echo", .query = "q=1&q=2", .body = "{\"name\":\"n\",\"age\":3}", .headers = &.{
        .{ .key = "Content-Type", .value = "application/json" },
        .{ .key = "X-Custom", .value = "c" },
        .{ .key = "Cookie", .value = "session=s; other=\"o\"" },
    } });
    try expect(response, 201, "\"url\":\"/echo?q=1&q=2\"");
    for ([_]Bytes{ "\"path\":\"/echo\"", "\"q\":\"1\",\"all\":[\"1\",\"2\"],\"header\":\"c\"", "\"raw\":\"{\\\"name\\\":\\\"n\\\",\\\"age\\\":3}\",\"name\":\"n\",\"age\":3", "\"cookie\":\"s\",\"cookies\":2", "\"su\":false,\"auth\":null,\"info\":[\"POST\",\"1\",\"c\",\"n\",false]" }) |part| try expect(response, 201, part);
    try testing.expectEqualStrings("POST", response.responseHeader("X-Method"));
    try testing.expectEqualStrings("a=\"b c\"; Path=/; HttpOnly; SameSite=Lax", response.responseHeader("Set-Cookie"));
    try expect(try f.send(a, .{ .path = "/text" }), 200, "a");
    try expect(try f.send(a, .{ .path = "/html" }), 200, "<p>");
    try expect(try f.send(a, .{ .path = "/xml" }), 200, "a&lt;b");
    try expect(try f.send(a, .{ .path = "/blob" }), 200, "hi");
    try expect(try f.send(a, .{ .path = "/stream" }), 200, "streamed");
    try expect(try f.send(a, .{ .path = "/none" }), 204, "");
    const redirect = try f.send(a, .{ .path = "/redirect" });
    try expect(redirect, 307, "");
    try testing.expectEqualStrings("/text", redirect.responseHeader("Location"));
    try expect(try f.send(a, .{ .path = "/write" }), 202, "w");
    const found = try f.send(a, .{ .path = "/find" });
    try expect(found, 200, "\"collectionName\":\"users\"");
    // The email of a record is hidden from others.
    try testing.expect(std.mem.indexOf(u8, found.output, "test@example.com") == null);
    try expect(try f.send(a, .{ .path = "/missing" }), 404, "");
    try expect(try f.send(a, .{ .path = "/files/nothing" }), 404, "");
}

test "the middlewares of $apis" {
    var f: Fixture = undefined;
    try f.init(
        \\const ok = (e) => e.string(200, "ok")
        \\routerAdd("GET", "/guest", ok, $apis.requireGuestOnly())
        \\routerAdd("GET", "/auth", ok, $apis.requireAuth())
        \\routerAdd("GET", "/clients", ok, $apis.requireAuth("clients"))
        \\routerAdd("GET", "/superuser", ok, $apis.requireSuperuserAuth())
        \\routerAdd("GET", "/owner/{id}", ok, $apis.requireSuperuserOrOwnerAuth())
        \\routerAdd("POST", "/limit", ok, $apis.bodyLimit(3))
        \\routerAdd("GET", "/quiet", ok, $apis.skipSuccessActivityLog(), $apis.gzip())
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(try f.send(a, .{ .path = "/guest" }), 200, "ok");
    try expect(try f.send(a, .{ .path = "/auth" }), 401, "The request requires valid record authorization token.");
    try expect(try f.send(a, .{ .path = "/clients" }), 401, "");
    try expect(try f.send(a, .{ .path = "/superuser" }), 401, "");
    try expect(try f.send(a, .{ .path = "/owner/x" }), 401, "The request requires superuser or record authorization token.");
    try expect(try f.send(a, .{ .method = "POST", .path = "/limit", .body = "abcd" }), 413, "");
    try expect(try f.send(a, .{ .method = "POST", .path = "/limit", .body = "abc" }), 200, "ok");
    try expect(try f.send(a, .{ .path = "/quiet" }), 200, "");
}

test "request hooks" {
    var f: Fixture = undefined;
    try f.init(
        \\onRecordsListRequest((e) => {
        \\    e.response.header().set("X-Total", String(e.result.totalItems))
        \\    e.response.header().set("X-Collection", e.collection.name)
        \\    for (const record of e.records) { record.withCustomData(true); record.set("seen", true) }
        \\    e.next()
        \\}, "demo2")
        \\onRecordViewRequest((e) => { throw new ForbiddenError("not you " + e.record.id) })
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try f.send(a, .{ .path = "/api/collections/demo2/records" });
    try expect(list, 200, "\"seen\":true");
    try testing.expectEqualStrings("demo2", list.responseHeader("X-Collection"));
    try expect(try f.send(a, .{ .path = "/api/collections/demo2/records/0yxhwia2amd8gec" }), 403, "Not you 0yxhwia2amd8gec.");
}

test "TestBindCoreRequestInfo, TestBindCoreMiddleware, TestBindApisCount" {
    var f: Fixture = undefined;
    try f.init(
        \\routerAdd("GET", "/test", (e) => {
        \\    const info = new RequestInfo({ body: { name: "test2" } })
        \\    const middleware = new Middleware((e) => {}, 10, "test")
        \\    return e.json(200, [info.body.name, middleware.priority, middleware.id, Object.keys($apis).length])
        \\})
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try expect(try f.send(arena.allocator(), .{ .path = "/test" }), 200, "[\"test2\",10,\"test\",11]");
}

test "$apis.recordAuthResponse, enrichRecord, enrichRecords, hasSuperuserAuth and e.auth" {
    var f: Fixture = undefined;
    try f.init(
        \\routerAdd("GET", "/login", (e) => $apis.recordAuthResponse(e, e.app.findAuthRecordByEmail("users", "test@example.com"), "test", { a: 1 }))
        \\routerAdd("GET", "/done", (e) => $apis.recordAuthResponse(e, e.app.findAuthRecordByEmail("users", "test@example.com"), "", { a: 1 }))
        \\routerAdd("GET", "/one", (e) => { const r = e.app.findAuthRecordByEmail("users", "test@example.com"); $apis.enrichRecord(e, r); return e.json(200, r) })
        \\routerAdd("GET", "/many", (e) => { const r = e.app.findAuthRecordByEmail("users", "test@example.com"); $apis.enrichRecords(e, [r]); return e.json(200, { items: [r] }) })
        \\routerAdd("GET", "/as", (e) => { e.auth = e.app.findAuthRecordByEmail("users", "test@example.com"); return e.json(200, [e.auth.id, e.hasSuperuserAuth()]) })
    );
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The collection has MFA on: a named method is only the first step.
    try expect(try f.send(a, .{ .path = "/login" }), 401, "\"mfaId\":\"");
    const login = try f.send(a, .{ .path = "/done" });
    try expect(login, 200, "\"token\":\"");
    try expect(login, 200, "\"meta\":{\"a\":1}");
    try expect(try f.send(a, .{ .path = "/one" }), 200, "\"collectionName\":\"users\"");
    try expect(try f.send(a, .{ .path = "/many" }), 200, "\"items\":[{");
    // A record is the same alone, in a list, inside an object and when it was picked from.
    const one = (try f.send(a, .{ .path = "/one" })).output;
    try expect(try f.send(a, .{ .path = "/many" }), 200, try a.print("{{\"items\":[{s}]}}", .{one}));
    try expect(try f.send(a, .{ .path = "/one", .query = "fields=*" }), 200, one);
    try expect(try f.send(a, .{ .path = "/as" }), 200, "\",false]");
}

fn usedByAll(f: *Fixture) i64 {
    var sum: i64 = 0;
    var next = f.plugin.pool.first_idle;
    while (next) |slot| : (next = slot.next) sum += slot.engine.used();
    return sum;
}

test "requests leave nothing behind in an engine" {
    var f: Fixture = undefined;
    try f.init(
        \\routerAdd("GET", "/plain", (e) => e.json(200, {"a": 1}))
        \\routerAdd("POST", "/body", (e) => { const b = e.requestInfo().body; return e.json(200, {"n": b.text.length, "copy": b.text}) })
        \\routerAdd("GET", "/find", (e) => { const r = $app.findFirstRecordByData("demo1", "text", "test"); return e.json(200, {"id": r.id}) })
        \\routerAdd("GET", "/throws", (e) => { throw new BadRequestError("no") })
        \\routerUse((e) => e.next())
    );
    defer f.deinit();
    const text = comptime @as([15_000]u8, @splat('x'));
    for ([_]Fixture.Request{
        .{ .path = "/plain" },
        .{ .path = "/body", .method = "POST", .headers = &.{.{ .key = "Content-Type", .value = "application/json" }}, .body = "{\"text\":\"" ++ text ++ "\"}" },
        .{ .path = "/find" },
        .{ .path = "/throws" },
    }) |request| {
        var before: i64 = 0;
        for (0..30) |i| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const response = try f.send(arena.allocator(), request);
            try expectStatus(request.path, response);
            // The first ones compile the handlers and fill what is kept.
            if (i == 9) before = usedByAll(&f);
        }
        const after = usedByAll(&f);
        testing.expectEqual(before, after) catch |err| {
            std.debug.print("{s}: {d} bytes more for each request\n", .{ request.path, @divTrunc(after - before, 20) });
            return err;
        };
    }
}
