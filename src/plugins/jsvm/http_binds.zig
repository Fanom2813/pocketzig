// Partial port of: plugins/jsvm/binds.go (routerBinds, BindApis, the request events of hooksBinds and Middleware,
// Cookie and RequestInfo of BindCore; missing: mutable MIME headers, $apis.static with an fs.FS other than
// $os.dirFS, socket disconnect notification in e.request.context)
//! The HTTP side of the hooks: `routerAdd`, `routerUse`, `$apis` and the request event of scripts. A handler of a route
//! is a pool function, compiled once in each engine. Events are objects with C functions: nothing of a request becomes
//! a JavaScript value before a script reads it.
const std = @import("std");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const jsvm = @import("jsvm.zig");
const json = @import("../../tools/json.zig");
const inflector = @import("../../tools/inflector.zig");
const worker = @import("../../tools/worker.zig");
const Event = @import("../../tools/router/Event.zig");
const Router = @import("../../tools/router/Router.zig");
const Pattern = @import("../../tools/router/Pattern.zig");
const ApiError = @import("../../tools/router/ApiError.zig");
const gzip = @import("../../apis/middlewares/gzip.zig");
const body_limit = @import("../../apis/middlewares/body_limit.zig");
const middlewares = @import("../../apis/middlewares.zig");
const request_hooks = @import("../../apis/request_hooks.zig");
const ApiEvent = @import("../../apis/ApiEvent.zig");
const Record = @import("../../core/Record.zig");
const Collection = @import("../../core/Collection.zig");
const events = @import("../../core/events.zig");
const event_binds = @import("event_binds.zig");
const RequestInfo = @import("../../core/request_info.zig");
const App = @import("../../core/App.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.jsvm);

// What the plugin keeps.

/// A script handler: the data of its route or middleware.
const Script = struct { plugin: *jsvm.Plugin, handler: u32 };

const Static = struct { dir: Bytes, fallback: bool, root: ?std.Io.Dir = null };

const Names = struct { names: []const Bytes };

const Param = struct { name: Bytes };

const Route = struct {
    method: Bytes,
    path: Bytes,
    handler: Router.Middleware,
    middlewares: []const Router.Middleware,
};

/// What the files registered, in the plugin's arena.
pub const Routes = struct {
    roots: std.ArrayList(std.Io.Dir) = .empty,
    routes: std.ArrayList(Route) = .empty,
    uses: std.ArrayList(Router.Middleware) = .empty,
};

/// Adds the routes and middlewares of the scripts, as Go does in OnServe: after `apis.newRouter`.
pub fn bind(plugin: *jsvm.Plugin, router: *Router) !void {
    for (plugin.routes.uses.items) |middleware| try router.bind(middleware);
    for (plugin.routes.routes.items) |item| {
        const route = try router.route(item.method, item.path, item.handler.call);
        route.data = item.handler.data;
        for (item.middlewares) |middleware| try route.bind(middleware);
    }
}

// What an engine has.

pub const State = struct {
    classes: Classes = undefined,
    /// In the loader engine: whom `routerAdd` and `routerUse` register with.
    loading: ?*jsvm.Plugin = null,

    /// Once for each engine, after the error classes.
    pub fn init(state: *State, engine: *Engine) !void {
        state.classes = .{
            .part = try engine.defineClass(Part, "FileHeader"),
            .event = try engine.defineClass(Held, "RequestEvent"),
            .request = try engine.defineClass(Held, "Request"),
            .url = try engine.defineClass(Held, "URL"),
            .response = try engine.defineClass(Held, "Response"),
            .response_header = try engine.defineClass(Held, "Header"),
            .values = try engine.defineClass(Values, "Values"),
            .extra = undefined,
        };
        try bindClasses(engine, state.classes);
        state.classes.extra = try event_binds.bind(engine, state.classes.event);
        const prelude = try engine.compileFunction(prelude_script, "http.js");
        defer engine.free(prelude);
        const request_proto = engine.classPrototype(state.classes.request);
        defer engine.free(request_proto);
        const prototype = engine.classPrototype(state.classes.event);
        defer engine.free(prototype);
        const add = try engine.function("routerAdd", register);
        defer engine.free(add);
        const keep = try engine.function("static", keepRoot);
        defer engine.free(keep);
        engine.free(try engine.call(prelude, .undef, &.{ prototype, add, request_proto, keep }));
    }
};

const Part = @import("../../tools/router/multipart.zig").File;
const File = @import("../../tools/filesystem/file.zig");

pub fn requestEvent(call: *Call, response: Value, request: Value) !*Event {
    const all = classes(call.engine);
    const res = try call.engine.unwrap(all.response, response) orelse return error.InvalidResponse;
    const req = try call.engine.unwrap(all.request, request) orelse return error.InvalidRequest;
    if (res.e != req.e) return error.InvalidRequest;
    return req.e;
}

fn uploaded(call: *Call, part: Part) !*File {
    const base = bindings.State.of(call.engine);
    const source: File.Source = if (part.disk == null) .{ .bytes = part.memory } else .{ .multipart = part };
    return File.init(base.arena, base.io, source, part.original_name, std.math.cast(i64, part.size) orelse return error.TooLarge);
}

pub fn headerFile(call: *Call, value: Value) !?*File {
    const part = try call.engine.unwrap(classes(call.engine).part, value) orelse return null;
    return try uploaded(call, part.*);
}

const Classes = struct {
    part: Engine.Class(Part),
    event: Engine.Class(Held),
    request: Engine.Class(Held),
    url: Engine.Class(Held),
    response: Engine.Class(Held),
    response_header: Engine.Class(Held),
    values: Engine.Class(Values),
    extra: event_binds.Classes,
};

fn classes(engine: *Engine) *const Classes {
    return &bindings.State.of(engine).http.classes;
}

/// A route outlives the loader. Keep the same directory even if its name is replaced.
fn keepRoot(call: *Call, value: Value) !Bytes {
    const base = bindings.State.of(call.engine);
    const plugin = base.http.loading orelse return error.RoutesAreAddedAtTheStart;
    const root = try call.engine.unwrap(base.net.classes.root, value) orelse return error.InvalidRoot;
    const dir = root.dir orelse return error.Closed;
    const index = try call.arena.print("{d}", .{plugin.routes.roots.items.len});
    const copy = try dir.openDir(base.io, ".", .{});
    errdefer copy.close(base.io);
    try plugin.routes.roots.append(plugin.arena.allocator(), copy);
    return index;
}

const prelude_script =
    \\(function (proto, register, requestProto, keepRoot) {
    \\    "use strict"
    \\    class Middleware {
    \\        constructor(func, priority = 0, id = "") {
    \\            if (typeof func !== "function" && typeof func !== "string") throw new Error("missing or invalid Middleware function")
    \\            Object.assign(this, { func: String(func), priority, id })
    \\        }
    \\    }
    \\    const spec = (x) => {
    \\        if (typeof x === "function" || typeof x === "string") return { fn: String(x) }
    \\        if (x instanceof Middleware) return { fn: x.func, priority: x.priority, id: x.id }
    \\        if (x && x.__apis) return x
    \\        throw new Error("unsupported handler or middleware")
    \\    }
    \\    const native = (kind, ...args) => ({ __apis: kind, args })
    \\    Object.assign(globalThis, {
    \\        Middleware,
    \\        routerAdd: (method, path, handler, ...middlewares) =>
    \\            register(JSON.stringify([String(method).toUpperCase(), String(path), spec(handler), ...middlewares.map(spec)])),
    \\        routerUse: (...middlewares) => register(JSON.stringify(["", "", null, ...middlewares.map(spec)])),
    \\        $apis: {
    \\            requireGuestOnly: () => native("requireGuestOnly"),
    \\            requireAuth: (...names) => native("requireAuth", ...names),
    \\            requireSuperuserAuth: () => native("requireSuperuserAuth"),
    \\            requireSuperuserOrOwnerAuth: (param) => native("requireSuperuserOrOwnerAuth", param ?? ""),
    \\            skipSuccessActivityLog: () => native("skipSuccessActivityLog"),
    \\            gzip: () => native("gzip"),
    \\            bodyLimit: (bytes) => native("bodyLimit", bytes ?? 0),
    \\            static: (dir, indexFallback) => typeof dir?.fs === "function" ? native("rootStatic", keepRoot(dir), !!indexFallback) : native("static", typeof dir === "string" ? dir : String(dir?.__dir ?? ""), !!indexFallback),
    \\            recordAuthResponse: (e, record, authMethod, meta) => e.__authResponse(record, authMethod ?? "", meta ?? null),
    \\            enrichRecord: (e, record, ...expands) => e.__enrich([record], expands),
    \\            enrichRecords: (e, records, ...expands) => e.__enrich(records, expands),
    \\        },
    \\    })
    \\    Object.defineProperty(requestProto, "multipartForm", { get() {
    \\        const parts = this.__parts()
    \\        if (!parts) return null
    \\        const file = Object.create(null), value = Object.create(null)
    \\        for (const [key, part] of parts) {
    \\            const map = typeof part === "string" ? value : file
    \\            ;(map[key] ??= []).push(part)
    \\        }
    \\        return { file, value }
    \\    } })
    \\    requestProto.context = function () {
    \\        const request = this
    \\        const ctx = new Context()
    \\        ctx.err = () => request.__canceled() ? new Error("context canceled") : null
    \\        return ctx
    \\    }
    \\    // For an event without a request: `e.requestInfo` of onRecordEnrich.
    \\    Object.defineProperty(globalThis, "__pbRequestInfo", { value: (info) => Object.defineProperty(info, "hasSuperuserAuth", superuserCheck) })
    \\    globalThis.RequestInfo ??= class RequestInfo { constructor(data) { this.context = "default"; Object.assign(this, data) } hasSuperuserAuth() { return this.auth?.collection().name === "_superusers" } }
    \\    globalThis.Cookie ??= class Cookie { constructor(data) { Object.assign(this, data) } string() { return cookieText(this) } }
    \\    const cookieText = (c) => {
    \\        if (!c || !/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(c.name)) return ""
    \\        let value = String(c.value ?? "").replace(/[^\x20-\x7e]|[";\\]/g, "")
    \\        if (/[ ,]/.test(value)) value = '"' + value + '"'
    \\        let text = c.name + "=" + value
    \\        const clean = (part) => String(part).replace(/[^\x20-\x7e]|;/g, "")
    \\        if (c.path) text += "; Path=" + clean(c.path)
    \\        if (c.domain) text += "; Domain=" + clean(c.domain).replace(/^\./, "")
    \\        const expires = c.expires ? new Date(String(c.expires).replace(" ", "T")) : null
    \\        if (expires && !Number.isNaN(expires.getTime())) text += "; Expires=" + expires.toUTCString()
    \\        if (c.maxAge > 0) text += "; Max-Age=" + Math.trunc(c.maxAge)
    \\        else if (c.maxAge < 0) text += "; Max-Age=0"
    \\        if (c.httpOnly) text += "; HttpOnly"
    \\        if (c.secure) text += "; Secure"
    \\        const sameSite = { 2: "Lax", 3: "Strict", 4: "None" }[c.sameSite]
    \\        if (sameSite) text += "; SameSite=" + sameSite
    \\        return text
    \\    }
    \\    // Made when it is read: a function that `info` keeps and that knows `info` would leave both to the garbage collector.
    \\    const superuserCheck = { get() { return () => this.auth?.collection().name === "_superusers" } }
    \\    Object.assign(proto, {
    \\        setCookie(cookie) { const text = cookieText(cookie); if (text) this.response.header().add("Set-Cookie", text) },
    \\        bindBody(target) { const body = this.__body(target); if (body !== undefined) unmarshal(body, target) },
    \\        requestInfo() {
    \\            const info = this.__requestInfo()
    \\            Object.defineProperty(info, "hasSuperuserAuth", superuserCheck)
    \\            return info
    \\        },
    \\        error: (status, message, data) => new ApiError(status, message, data),
    \\        badRequestError: (message, data) => new BadRequestError(message, data),
    \\        unauthorizedError: (message, data) => new UnauthorizedError(message, data),
    \\        forbiddenError: (message, data) => new ForbiddenError(message, data),
    \\        notFoundError: (message, data) => new NotFoundError(message, data),
    \\        tooManyRequestsError: (message, data) => new TooManyRequestsError(message, data),
    \\        internalServerError: (message, data) => new InternalServerError(message, data),
    \\    })
    \\})
;

// Registration.

fn text(object: json.Object, name: Bytes) Bytes {
    const value = object.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

/// One handler or middleware as the prelude describes it.
fn middlewareOf(plugin: *jsvm.Plugin, item: json.Value) !Router.Middleware {
    if (item != .object) return error.UnsupportedMiddleware;
    const arena = plugin.arena.allocator();
    const object = item.object;
    if (object.get("fn")) |source| {
        if (source != .string) return error.UnsupportedMiddleware;
        const wrapped = try std.mem.concat(arena, u8, &.{ "function(e) { $app = e.app; return (", source.string, ").call(undefined, e) }" });
        const script = try arena.create(Script);
        script.* = .{ .plugin = plugin, .handler = try plugin.pool.add(wrapped, "pb.js") };
        const priority = if (object.get("priority")) |v| v.number() orelse 0 else 0;
        return .{ .id = try arena.dupe(u8, text(object, "id")), .priority = std.math.lossyCast(i32, priority), .call = runScript, .data = script };
    }
    const kind = text(object, "__apis");
    const args = if (object.get("args")) |v| switch (v) {
        .array => |args| args,
        else => return error.UnsupportedMiddleware,
    } else &.{};
    const eq = std.mem.eql;
    if (eq(u8, kind, "requireGuestOnly")) return middlewares.requireGuestOnly;
    if (eq(u8, kind, "skipSuccessActivityLog")) return middlewares.skipSuccessActivityLog;
    if (eq(u8, kind, "gzip")) return gzip.middleware;
    if (eq(u8, kind, "requireSuperuserAuth") or eq(u8, kind, "requireAuth")) {
        const super = kind.len == "requireSuperuserAuth".len;
        const names = try arena.alloc(Bytes, if (super) 1 else args.len);
        if (super) names[0] = "_superusers" else for (names, args) |*to, from| {
            to.* = try arena.dupe(u8, if (from == .string) from.string else return error.UnsupportedMiddleware);
        }
        const data = try arena.create(Names);
        data.* = .{ .names = names };
        return .{ .id = if (super) "pbRequireSuperuserAuth" else "pbRequireAuth", .call = requireAuth, .data = data };
    }
    if (eq(u8, kind, "requireSuperuserOrOwnerAuth")) {
        const data = try arena.create(Param);
        data.* = .{ .name = try arena.dupe(u8, if (args.len > 0 and args[0] == .string and args[0].string.len > 0) args[0].string else "id") };
        return .{ .id = "pbRequireSuperuserOrOwnerAuth", .call = requireOwner, .data = data };
    }
    if (eq(u8, kind, "bodyLimit")) {
        const data = try arena.create(usize);
        data.* = if (args.len > 0) std.math.lossyCast(usize, args[0].number() orelse 0) else 0;
        return .{ .id = body_limit.middleware.id, .priority = body_limit.middleware.priority, .call = limitBody, .data = data };
    }
    if ((eq(u8, kind, "static") or eq(u8, kind, "rootStatic")) and args.len == 2 and args[0] == .string and args[1] == .bool) {
        const data = try arena.create(Static);
        if (eq(u8, kind, "rootStatic")) {
            const index = try std.fmt.parseInt(usize, args[0].string, 10);
            const roots = plugin.routes.roots.items;
            if (index >= roots.len) return error.InvalidRoot;
            data.* = .{ .dir = "", .fallback = args[1].bool, .root = roots[index] };
        } else {
            data.* = .{ .dir = try arena.dupe(u8, args[0].string), .fallback = args[1].bool };
        }
        return .{ .call = serveStatic, .data = data };
    }
    return error.UnsupportedMiddleware;
}

/// `routerAdd` and `routerUse`: method, path, handler, middlewares. `routerUse` has no handler.
fn register(call: *Call, spec: Bytes) !void {
    const plugin = bindings.State.of(call.engine).http.loading orelse return error.RoutesAreAddedAtTheStart;
    const arena = plugin.arena.allocator();
    const items = switch (try json.parse(call.arena, spec, .{})) {
        .array => |items| items,
        else => return error.UnsupportedMiddleware,
    };
    if (items.len < 3) return error.UnsupportedMiddleware;
    if (items[2] != .null and (items[0] != .string or items[1] != .string)) return error.UnsupportedMiddleware;
    const chain = try arena.alloc(Router.Middleware, items.len - 3);
    for (chain, items[3..]) |*to, item| to.* = try middlewareOf(plugin, item);
    if (items[2] == .null) return plugin.routes.uses.appendSlice(arena, chain);
    try plugin.routes.routes.append(arena, .{
        .method = try arena.dupe(u8, items[0].string),
        .path = try arena.dupe(u8, items[1].string),
        .handler = try middlewareOf(plugin, items[2]),
        .middlewares = chain,
    });
}

// Native middlewares of `$apis`.

fn dataOf(comptime T: type, e: *const Event) Event.Error!*const T {
    // `middlewareOf` sets the data of the type that the function beside it reads.
    return @ptrCast(@alignCast(e.data orelse return error.Internal));
}

fn authOf(e: *Event) Event.Error!*Record {
    const a = e.api orelse return error.Internal;
    return a.auth orelse e.unauthorizedError("The request requires valid record authorization token.", .none);
}

fn requireAuth(e: *Event) Event.Error!void {
    const names = (try dataOf(Names, e)).names;
    const auth = try authOf(e);
    if (names.len == 0) return e.next();
    for (names) |name| if (std.mem.eql(u8, name, auth.collection.name)) return e.next();
    return e.forbiddenError("The authorized record is not allowed to perform this action.", .none);
}

fn requireOwner(e: *Event) Event.Error!void {
    const param = (try dataOf(Param, e)).name;
    const a = e.api orelse return error.Internal;
    const auth = a.auth orelse return e.unauthorizedError("The request requires superuser or record authorization token.", .none);
    if (!a.hasSuperuserAuth() and !std.mem.eql(u8, auth.id, try e.pathValue(param)))
        return e.forbiddenError("You are not allowed to perform this request.", .none);
    try e.next();
}

fn limitBody(e: *Event) Event.Error!void {
    try body_limit.apply(e, (try dataOf(usize, e)).*);
}

fn openDir(io: std.Io, path: Bytes) !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{});
}

/// Opens a directory that a script named, on a worker.
fn directory(e: *Event, path: Bytes) Event.Error!std.Io.Dir {
    const io = e.io orelse return error.Internal;
    const pool = worker.io(io);
    var task = pool.concurrent(openDir, .{ io, path }) catch return error.Internal;
    return task.await(pool) catch e.notFoundError("File not found", .none);
}

fn serveStatic(e: *Event) Event.Error!void {
    const static = try dataOf(Static, e);
    if (static.root) |root| return @import("../../apis/base.zig").staticWith(e, root, try e.pathValue("path"), static.fallback, @import("rooted.zig"));
    const dir = try directory(e, static.dir);
    defer dir.close(e.io.?); // `directory` had one
    try @import("../../apis/base.zig").static(e, dir, try e.pathValue("path"), static.fallback);
}

// Running a script.

/// What the objects of one event point to. It lives while the handler runs.
pub const Held = struct {
    e: *Event,
    /// Null for a route or middleware.
    hook: ?HookEvent = null,
    lent: event_binds.Lent = .{},

    fn next(held: *Held) anyerror!void {
        const hook = held.hook orelse return held.e.next();
        try hook.next(hook.chain);
    }
};

/// An event of `request_hooks.Hooks`.
const HookEvent = struct {
    /// Index in `request_types`.
    kind: usize,
    event: *anyopaque,
    chain: *anyopaque,
    next: *const fn (chain: *anyopaque) anyerror!void,
    /// What the script's values live in, if not the request's arena.
    arena: ?Allocator = null,
};

fn runScript(e: *Event) Event.Error!void {
    const script = try dataOf(Script, e);
    var held: Held = .{ .e = e };
    invoke(script.plugin, script.handler, &held) catch |err| return failed(e, err);
    // What a script caught is no failure of the request.
    e.failure = null;
}

/// The error of a handler as the router takes it.
fn failed(e: *Event, err: anyerror) Event.Error {
    switch (err) {
        error.Api, error.BadRequest, error.Internal, error.ReadFailed, error.WriteFailed => |x| return @errorCast(x),
        error.OutOfMemory, error.InvalidRedirect, error.MissingFile, error.TooLarge, error.UnsupportedContentType => |x| return @errorCast(x),
        else => {
            e.failure = ApiError.from(e.arena, .{ .cause = err }) catch return error.OutOfMemory;
            return error.Api;
        },
    }
}

/// Runs a handler in an engine of the pool. What it throws ends in `e.failure`.
fn invoke(plugin: *jsvm.Plugin, handler: u32, held: *Held) anyerror!void {
    const e = held.e;
    // Counted with the hooks of the same request, so that a hook inside this handler never waits for an engine.
    const key = @intFromPtr(e.arena.ptr);
    const depth = try plugin.goDeeper(key);
    defer plugin.goBack(key);
    const lease = try plugin.pool.acquire(depth);
    defer lease.release();
    const engine = lease.engine();
    const base = &lease.state().base;
    const app = if (e.api) |a| a.app else plugin.app;
    base.app = app;
    base.global_app = app;
    base.arena = if (held.hook) |hook| hook.arena orelse e.arena else e.arena;
    base.failure = .{};
    defer base.global_app = plugin.app;
    defer held.lent.deinit(engine);
    const object = try engine.wrap(base.http.classes.event, held);
    defer engine.free(object);
    run(engine, e, try lease.function(handler), object) catch |err| {
        if (err != error.Script) return err;
        // An ApiError goes on as one.
        const api = try bindings.apiError(engine, e.arena, engine.thrown.value);
        e.failure = if (api) |found| found.* else try ApiError.init(e.arena, 400, "", .{ .text = try e.arena.dupe(u8, engine.thrown.message) });
        if (api == null) log.debug("{s}\n{s}", .{ engine.thrown.message, engine.thrown.stack });
        return error.Api;
    };
}

fn run(engine: *Engine, e: *Event, function: Value, object: Value) !void {
    const result = try engine.call(function, .undef, &.{object});
    defer engine.free(result);
    try engine.rejection(result);
    // As Go, which takes a returned error for a thrown one.
    if (!result.isObject()) return;
    const returned = try bindings.apiError(engine, e.arena, result) orelse return;
    e.failure = returned.*;
    return error.Api;
}

// Request hooks.

const Hook = @import("../../tools/hook.zig").Hook;
const hook_fields = @typeInfo(request_hooks.Hooks).@"struct";

fn EventOf(comptime HookType: type) type {
    return std.meta.Child(@FieldType(HookType.Chain, "event"));
}

const request_types: []const type = blk: {
    var types: []const type = &.{};
    for (hook_fields.field_types) |HookType| types = types ++ &[_]type{EventOf(HookType)};
    // A hook of the app that Go gives the methods of a request.
    break :blk types ++ &[_]type{events.RealtimeMessageEvent};
};

/// The event of the hook that runs, if it is a `T`.
pub fn eventOf(held: *Held, comptime T: type) ?*T {
    const hook = held.hook orelse return null;
    inline for (request_types, 0..) |Candidate, i| {
        if (comptime Candidate == T) {
            if (hook.kind == i) return @ptrCast(@alignCast(hook.event)); // the type of its kind
        }
    }
    return null;
}

/// Go's `Tags()` of the event, or null if it has none.
pub fn tagsOf(held: *Held, arena: Allocator) !?[]const Bytes {
    const hook = held.hook orelse return null;
    inline for (request_types, 0..) |T, i| {
        if (hook.kind == i) {
            const event: *T = @ptrCast(@alignCast(hook.event)); // the type of its kind
            if (comptime @hasField(T, "collection")) return try events.collectionTags(arena, event.collection);
            if (comptime T == request_hooks.Single) return try events.collectionTags(arena, event.record.collection);
            if (comptime T == request_hooks.FileToken) return try arena.dupe(Bytes, &events.recordTags(event.record));
        }
    }
    return null;
}

/// Binds the handlers that the files registered with `onRecordsListRequest` and the other request hooks of the server.
pub fn bindRequestHooks(plugin: *jsvm.Plugin, hooks: *request_hooks.Hooks) !void {
    for (plugin.registrations.items) |registration| {
        inline for (jsvm.hook_names, 0..) |name, i| {
            const field = comptime jsvm.snakeCase(name);
            if (comptime @hasField(request_hooks.Hooks, field)) {
                if (registration.hook == i) {
                    const Runner = HookRunner(field);
                    const script = try plugin.arena.allocator().create(Script);
                    script.* = .{ .plugin = plugin, .handler = registration.handler };
                    _ = try @field(hooks, field).bind(.{ .ctx = script, .tags = registration.tags, .call = Runner.call });
                }
            }
        }
    }
}

fn HookRunner(comptime field: []const u8) type {
    const HookType = @FieldType(request_hooks.Hooks, field);
    const Chain = HookType.Chain;
    const T = EventOf(HookType);
    const kind = comptime blk: {
        @setEvalBranchQuota(100_000);
        break :blk std.meta.fieldIndex(request_hooks.Hooks, field).?;
    };
    return struct {
        fn next(chain: *anyopaque) anyerror!void {
            const typed: *Chain = @ptrCast(@alignCast(chain)); // set by `call`
            try typed.next();
        }
        fn call(ptr: ?*anyopaque, event: *T, chain: *Chain) anyerror!void {
            const script: *const Script = @ptrCast(@alignCast(ptr orelse return error.Internal)); // set by `bindRequestHooks`
            const e = event.api.event;
            var held: Held = .{ .e = e, .hook = .{ .kind = kind, .event = event, .chain = chain, .next = next } };
            try invoke(script.plugin, script.handler, &held);
        }
    };
}

/// The names that scripts have for the fields of the request events.
const properties = [_]struct { [:0]const u8, []const u8 }{
    .{ "record", "record" },                .{ "collection", "collection" },        .{ "identity", "identity" },
    .{ "identityField", "identity_field" }, .{ "password", "password" },            .{ "providerName", "provider_name" },
    .{ "isNewRecord", "is_new_record" },    .{ "newEmail", "new_email" },
    .{ "token", "token" },                  .{ "meta", "meta" },                    .{ "authMethod", "auth_method" },
    .{ "items", "items" },                  .{ "deleteMissing", "delete_missing" }, .{ "servedPath", "served_path" },
    .{ "servedName", "served_name" },       .{ "result", "result" },                .{ "records", "result" },
};

fn scriptValue(engine: *Engine, a: Allocator, comptime name: []const u8, value: anytype) anyerror!Value {
    const T = @TypeOf(value);
    if (T == *Record) return bindings.wrapRecord(engine, value);
    if (T == ?*Record) return if (value) |record| bindings.wrapRecord(engine, record) else .nil;
    if (T == *Collection or T == *const Collection) return bindings.wrapCollection(engine, a, value);
    if (T == Bytes) return engine.newString(value);
    if (T == bool) return .boolean(value);
    if (T == json.Value) return engine.fromJson(value);
    if (T == json.Object) return engine.fromJson(.{ .object = value });
    if (T == []const json.Value) return engine.fromJson(.{ .array = value });
    if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "items")) return resultValue(engine, a, comptime std.mem.eql(u8, name, "records"), value);
    return .undef;
}

/// `e.records` or `e.result`. The records are the ones that are answered; the list itself is a copy.
fn resultValue(engine: *Engine, a: Allocator, items_only: bool, result: anytype) anyerror!Value {
    const Item = std.meta.Elem(@TypeOf(result.items));
    const items = try engine.newArray();
    errdefer engine.free(items);
    for (result.items, 0..) |item, i| {
        const element = if (Item == *Record) try bindings.wrapRecord(engine, item) else try engine.fromJson(try json.parse(a, item, .{}));
        try engine.setIndex(items, std.math.cast(u32, i) orelse return error.TooLarge, element);
    }
    if (items_only) return items;
    const object = try engine.newObject();
    errdefer engine.free(object);
    try engine.set(object, "items", items);
    inline for (.{ .{ "page", "page" }, .{ "perPage", "per_page" }, .{ "totalItems", "total_items" }, .{ "totalPages", "total_pages" } }) |pair| {
        if (@hasField(@TypeOf(result), pair[1])) try engine.set(object, pair[0], .integer(std.math.lossyCast(i64, @field(result, pair[1]))));
    }
    return object;
}

/// `onRealtimeMessageSend`, a hook of the app, run as the request hooks are. The id of the bound handler.
pub fn bindRealtimeMessage(plugin: *jsvm.Plugin, handler: u32, tags: []const Bytes) ![]const u8 {
    const script = try plugin.arena.allocator().create(Script);
    script.* = .{ .plugin = plugin, .handler = handler };
    return plugin.app.hooks().on_realtime_message_send.bind(.{ .ctx = script, .tags = tags, .call = MessageRunner.call });
}

const MessageRunner = struct {
    const Chain = events.RealtimeMessageHook.Chain;

    fn next(chain: *anyopaque) anyerror!void {
        const typed: *Chain = @ptrCast(@alignCast(chain)); // set by `call`
        try typed.next();
    }

    fn call(ptr: ?*anyopaque, event: *events.RealtimeMessageEvent, chain: *Chain) anyerror!void {
        const script: *const Script = @ptrCast(@alignCast(ptr orelse return error.Internal)); // set by `bindRealtimeMessage`
        // Every message of the server is sent over a connection, which has its request.
        const e = event.request orelse return chain.next();
        const kind = request_types.len - 1;
        var held: Held = .{ .e = e, .hook = .{ .kind = kind, .event = event, .chain = chain, .next = next, .arena = event.arena } };
        try invoke(script.plugin, script.handler, &held);
    }
};

fn Property(comptime name: []const u8, comptime field: []const u8) type {
    return struct {
        fn get(held: *Held, call: *Call) !Value {
            const hook = held.hook orelse return .undef;
            // A record request has the collection of its record.
            if (comptime std.mem.eql(u8, field, "collection")) {
                if (eventOf(held, request_hooks.Single)) |event|
                    return bindings.wrapCollection(call.engine, held.e.arena, event.record.collection);
            }
            inline for (request_types, 0..) |T, i| {
                if (comptime @hasField(T, field)) {
                    if (hook.kind == i) {
                        const event: *T = @ptrCast(@alignCast(hook.event)); // the type of its kind
                        return scriptValue(call.engine, held.e.arena, name, @field(event, field));
                    }
                }
            }
            return .undef;
        }
        fn set(held: *Held, call: *Call, value: Value) !void {
            const hook = held.hook orelse return;
            inline for (request_types, 0..) |T, i| {
                if (comptime @hasField(T, field)) {
                    if (hook.kind == i) {
                        const event: *T = @ptrCast(@alignCast(hook.event)); // the type of its kind
                        const F = @FieldType(T, field);
                        const a = held.e.arena;
                        if (F == *Record or F == ?*Record) {
                            const record = try call.engine.unwrap(bindings.State.of(call.engine).classes.record, value);
                            @field(event, field) = record orelse if (F == ?*Record and value.isNil()) null else return error.NotARecord;
                        } else if (F == Bytes) {
                            @field(event, field) = try call.engine.string(a, value);
                        } else if (F == bool) {
                            @field(event, field) = try call.engine.toBool(value);
                        } else if (F == json.Value) {
                            @field(event, field) = try call.engine.toJson(a, value);
                        } else return error.ReadOnlyProperty;
                        return;
                    }
                }
            }
        }
    };
}

// The request event.

/// What Go takes as []byte: a text, an array of numbers or a buffer.
pub fn bytesOf(engine: *Engine, a: Allocator, value: Value) !Bytes {
    if (value.isNil()) return "";
    if (value.isString()) return engine.string(a, value);
    if (engine.arrayBuffer(value)) |bytes| return a.dupe(u8, bytes);
    if (value.isArray()) {
        const out = try a.alloc(u8, try engine.length(value));
        for (out, 0..) |*to, i| {
            const item = try engine.getIndex(value, @intCast(i)); // below the length, which is a u32
            defer engine.free(item);
            to.* = @truncate(@as(u64, @bitCast(try engine.toInt(item)))); // Go's byte(x)
        }
        return out;
    }
    if (value.isObject()) {
        const buffer = try engine.get(value, "buffer");
        defer engine.free(buffer);
        if (engine.arrayBuffer(buffer) != null) {
            const offset = try engine.get(value, "byteOffset");
            defer engine.free(offset);
            const length = try engine.get(value, "byteLength");
            defer engine.free(length);
            const start = std.math.cast(usize, try engine.toInt(offset)) orelse return error.InvalidArgument;
            const size = std.math.cast(usize, try engine.toInt(length)) orelse return error.InvalidArgument;
            // Getters and coercion can resize or detach the backing buffer.
            const bytes = engine.arrayBuffer(buffer) orelse return error.InvalidArgument;
            if (start <= bytes.len and size <= bytes.len - start) return a.dupe(u8, bytes[start..][0..size]);
        }
    }
    return error.NotBytes;
}

/// What a script answers with, as Go would marshal it. Records are read in Zig, without a round through the engine.
fn dataOfValue(engine: *Engine, a: Allocator, value: Value) !json.Value {
    const record_class = bindings.State.of(engine).classes.record;
    if (try engine.unwrap(record_class, value)) |record| return record.publicExport();
    if (!value.isArray()) return engine.toJson(a, value);
    const items = try a.alloc(json.Value, try engine.length(value));
    for (items, 0..) |*to, i| {
        const item = try engine.getIndex(value, @intCast(i)); // below the length, which is a u32
        defer engine.free(item);
        to.* = if (try engine.unwrap(record_class, item)) |record| try record.publicExport() else try engine.toJson(a, item);
    }
    return .{ .array = items };
}

/// As in Go a record writes itself, so its JSON fields stay as they are stored.
fn writeRecord(engine: *Engine, writer: *std.Io.Writer, value: Value) anyerror!bool {
    const record = try engine.unwrap(bindings.State.of(engine).classes.record, value) orelse return false;
    try record.writeJson(writer);
    return true;
}

fn statusCode(status: i64) !u10 {
    if (status < 100 or status > 999) return error.InvalidStatusCode;
    return @intCast(status); // below 1000
}

fn apiOf(held: *Held) !*ApiEvent {
    return held.e.api orelse error.NoApp;
}

const E = struct {
    fn next(held: *Held, call: *Call) !void {
        try event_binds.apply(held, call);
        // The handlers after this one may change the values: they are read again when asked for.
        defer held.lent.deinit(call.engine);
        held.next() catch |err| {
            const failure: ?*const ApiError = if (held.e.failure) |*found| found else null;
            return bindings.raise(call.engine, err, if (failure) |f| f.message else null, failure);
        };
    }
    fn app(held: *Held, call: *Call) !Value {
        const state = bindings.State.of(call.engine);
        // The global `$app` is the request's app. Another object would end with the request and stay in the global.
        if (std.meta.eql(state.app, state.global_app)) return call.engine.dup(jsvm.HookState.of(call.engine).app_object);
        const copy = try held.e.arena.create(App);
        copy.* = state.app;
        return call.engine.wrap(state.classes.app, copy);
    }
    fn auth(held: *Held, call: *Call) !Value {
        const a = held.e.api orelse return .nil;
        return if (a.auth) |record| bindings.wrapRecord(call.engine, record) else .nil;
    }
    fn setAuth(held: *Held, call: *Call, value: Value) !void {
        const a = try apiOf(held);
        const record = try call.engine.unwrap(bindings.State.of(call.engine).classes.record, value);
        a.auth = record orelse if (value.isNil()) null else return error.NotARecord;
    }
    fn hasSuperuserAuth(held: *Held, _: *Call) bool {
        return if (held.e.api) |a| a.hasSuperuserAuth() else false;
    }
    fn request(held: *Held, call: *Call) !Value {
        return call.engine.wrap(classes(call.engine).request, held);
    }
    fn response(held: *Held, call: *Call) !Value {
        return call.engine.wrap(classes(call.engine).response, held);
    }
    fn written(held: *Held, _: *Call) bool {
        return held.e.written();
    }
    fn status(held: *Held, _: *Call) i64 {
        return held.e.status();
    }
    fn flush(held: *Held, _: *Call) !void {
        try held.e.flush();
    }
    fn isTLS(held: *Held, _: *Call) bool {
        return held.e.isTLS();
    }
    fn remoteIP(held: *Held, _: *Call) Bytes {
        return held.e.remoteIP();
    }
    fn realIP(held: *Held, _: *Call) !Bytes {
        return if (held.e.api) |a| a.realIP() else held.e.remoteIP();
    }
    fn get(held: *Held, call: *Call, key: Bytes) !Value {
        return call.engine.fromJson(held.e.get(key) orelse return .nil);
    }
    fn set(held: *Held, call: *Call, key: Bytes, value: Value) !void {
        const a = held.e.arena;
        try held.e.set(try a.dupe(u8, key), try call.engine.toJson(a, value));
    }
    fn getAll(held: *Held, call: *Call) !Value {
        return call.engine.fromJson(.{ .object = held.e.values });
    }
    fn setAll(held: *Held, call: *Call, value: Value) !void {
        const object = try call.engine.toJson(held.e.arena, value);
        if (object == .object) try held.e.setAll(object.object);
    }
    fn jsonAnswer(held: *Held, call: *Call, code: i64, value: Value) !void {
        const e = held.e;
        const status_code = try statusCode(code);
        if (try e.picksFields(status_code)) return e.json(status_code, try dataOfValue(call.engine, e.arena, value));
        var out: std.Io.Writer.Allocating = try .initCapacity(e.arena, 512);
        try call.engine.writeJson(e.arena, &out.writer, value, writeRecord);
        try e.blob(status_code, "application/json", out.written());
    }
    fn string(held: *Held, _: *Call, code: i64, content: Bytes) !void {
        try held.e.string(try statusCode(code), try held.e.arena.dupe(u8, content));
    }
    fn html(held: *Held, _: *Call, code: i64, content: Bytes) !void {
        try held.e.html(try statusCode(code), try held.e.arena.dupe(u8, content));
    }
    fn xml(held: *Held, call: *Call, code: i64, value: Value) !void {
        const a = held.e.arena;
        if (value.isString()) return held.e.xml(try statusCode(code), try call.engine.string(a, value));
        const tag: Bytes = if (value.isBool()) "bool" else if (value.isNumber()) "float64" else return error.UnsupportedXmlValue;
        try held.e.xmlEncoded(try statusCode(code), try a.print("<{s}>{s}</{s}>", .{ tag, try call.engine.string(a, value), tag }));
    }
    fn blob(held: *Held, call: *Call, code: i64, mime: Bytes, content: Value) !void {
        const a = held.e.arena;
        try held.e.blob(try statusCode(code), try a.dupe(u8, mime), try bytesOf(call.engine, a, content));
    }
    fn stream(held: *Held, call: *Call, code: i64, mime: Bytes, content: Value) !void {
        const a = held.e.arena;
        if (try @import("net_binds.zig").readerOf(call, content)) |reader|
            return held.e.stream(try statusCode(code), try a.dupe(u8, mime), reader);
        var source: std.Io.Reader = .fixed(try bytesOf(call.engine, a, content));
        try held.e.stream(try statusCode(code), try a.dupe(u8, mime), &source);
    }
    fn noContent(held: *Held, _: *Call, code: i64) !void {
        held.e.noContent(try statusCode(code));
    }
    fn redirect(held: *Held, _: *Call, code: i64, url: Bytes) !void {
        try held.e.redirect(try statusCode(code), try held.e.arena.dupe(u8, url));
    }
    fn fileFS(held: *Held, call: *Call, root: Value, path: Bytes) !void {
        const e = held.e;
        if (try call.engine.unwrap(bindings.State.of(call.engine).net.classes.root, root)) |handle| {
            const dir = handle.dir orelse return error.Closed;
            return @import("../../tools/router/static.zig").serveWith(e, dir, try e.arena.dupe(u8, path), @import("rooted.zig"));
        }
        var source = call.engine.dup(root);
        defer call.engine.free(source);
        if (root.isObject()) {
            call.engine.free(source);
            source = .undef;
            source = try call.engine.get(root, "__dir");
        }
        const dir = try directory(e, try call.engine.string(e.arena, source));
        defer dir.close(e.io.?); // `directory` had one
        try e.fileFS(dir, try e.arena.dupe(u8, path));
    }
    fn body(held: *Held, call: *Call, target: Value) !Value {
        const e = held.e;
        const data = try @import("../../tools/router/binding.zig").object(e);
        if (data.keys().len == 0 and e.uploads.items.len == 0) return .undef;
        const record = try call.engine.unwrap(bindings.State.of(call.engine).classes.record, target) orelse
            return call.engine.fromJson(.{ .object = data });
        const fields = try record.replaceModifiers(data);
        for (fields.keys(), fields.values()) |name, value| _ = try record.setIfFieldExists(name, .fromJson(value));
        if (e.uploads.items.len == 0) return .undef;
        for (record.collection.fields.items()) |*field| {
            if (field.* != .file) continue;
            const name = field.name();
            _ = try @import("../../apis/record_crud.zig").bindUploads(e, record, name, data.get(name) != null);
        }
        return .undef;
    }
    fn findUploadedFiles(held: *Held, call: *Call, key: Bytes) !Value {
        const files = try held.e.findUploadedFiles(key);
        const result = try call.engine.newArray();
        errdefer call.engine.free(result);
        for (files, 0..) |part, i| {
            const file = try uploaded(call, part);
            file.name = part.name;
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            try call.engine.setIndex(result, index, try call.engine.wrap(bindings.State.of(call.engine).net.classes.file, file));
        }
        return result;
    }
    fn requestInfo(held: *Held, call: *Call) !Value {
        const a = try apiOf(held);
        const result = try requestInfoValue(call.engine, held.e.arena, try a.requestInfo());
        errdefer call.engine.free(result);
        try call.engine.set(result, "auth", try auth(held, call));
        return result;
    }
    fn authResponse(held: *Held, call: *Call, record: Value, method: Bytes, meta: Value) !void {
        const a = try apiOf(held);
        const found = try call.engine.unwrap(bindings.State.of(call.engine).classes.record, record) orelse return error.NotARecord;
        const arena = held.e.arena;
        try @import("../../apis/record_auth.zig").respond(a, found, try arena.dupe(u8, method), try call.engine.toJson(arena, meta));
    }
    fn enrich(held: *Held, call: *Call, list: Value, expands: Value) !void {
        const a = try apiOf(held);
        const arena = held.e.arena;
        const class = bindings.State.of(call.engine).classes.record;
        const records = try arena.alloc(*Record, try call.engine.length(list));
        for (records, 0..) |*to, i| {
            const item = try call.engine.getIndex(list, @intCast(i)); // below the length, which is a u32
            defer call.engine.free(item);
            to.* = try call.engine.unwrap(class, item) orelse return error.NotARecord;
        }
        const names: []const json.Value = switch (try call.engine.toJson(arena, expands)) {
            .array => |values| values,
            else => &.{},
        };
        const defaults = try arena.alloc(Bytes, names.len);
        for (defaults, names) |*to, name| to.* = if (name == .string) name.string else return error.InvalidExpand;
        try @import("../../apis/record_enrich.zig").enrichRecords(.{
            .app = a.app,
            .arena = arena,
            .collections = a.collections,
            .request_info = try a.requestInfo(),
        }, records, defaults);
    }
};

/// core.RequestInfo as a plain object, without `auth`.
pub fn requestInfoValue(engine: *Engine, arena: Allocator, info: *const RequestInfo) !Value {
    var query: json.Object = .empty;
    for (info.query) |pair| {
        const slot = try query.getOrPut(arena, pair.name);
        if (!slot.found_existing) slot.value_ptr.* = .{ .string = pair.value };
    }
    var headers: json.Object = .empty;
    for (info.headers) |pair| {
        const slot = try headers.getOrPut(arena, try inflector.snakecase(arena, pair.name));
        if (!slot.found_existing) slot.value_ptr.* = .{ .string = pair.value };
    }
    var object: json.Object = .empty;
    try object.put(arena, "context", .{ .string = info.context });
    try object.put(arena, "method", .{ .string = info.method });
    try object.put(arena, "query", .{ .object = query });
    try object.put(arena, "headers", .{ .object = headers });
    try object.put(arena, "body", .{ .object = info.body });
    return engine.fromJson(.{ .object = object });
}

// e.request, e.response and their parts.

/// url.Values or a request header.
const Values = struct {
    pairs: []const Event.Pair,
    /// Header names.
    fold: bool,

    fn named(values: *const Values, pair: Event.Pair, name: Bytes) bool {
        return if (values.fold) std.ascii.eqlIgnoreCase(pair.key, name) else std.mem.eql(u8, pair.key, name);
    }
    fn get(values: *Values, _: *Call, name: Bytes) Bytes {
        for (values.pairs) |pair| if (values.named(pair, name)) return pair.value;
        return "";
    }
    fn has(values: *Values, _: *Call, name: Bytes) bool {
        for (values.pairs) |pair| if (values.named(pair, name)) return true;
        return false;
    }
    fn all(values: *Values, call: *Call, name: Bytes) ![]const Bytes {
        var list: std.ArrayList(Bytes) = .empty;
        for (values.pairs) |pair| if (values.named(pair, name)) try list.append(call.arena, pair.value);
        return list.items;
    }
};

fn wrapValues(engine: *Engine, a: Allocator, pairs: []const Event.Pair, fold: bool) !Value {
    const values = try a.create(Values);
    values.* = .{ .pairs = pairs, .fold = fold };
    return engine.wrap(classes(engine).values, values);
}

const R = struct {
    fn method(held: *Held, _: *Call) Bytes {
        return held.e.method;
    }
    fn url(held: *Held, call: *Call) !Value {
        return call.engine.wrap(classes(call.engine).url, held);
    }
    fn header(held: *Held, call: *Call) !Value {
        return wrapValues(call.engine, held.e.arena, held.e.incoming, true);
    }
    fn body(held: *Held, _: *Call) !Bytes {
        return held.e.readBody();
    }
    fn remoteAddr(held: *Held, _: *Call) Bytes {
        return held.e.remoteIP();
    }
    fn host(held: *Held, _: *Call) Bytes {
        return held.e.requestHeader("Host");
    }
    fn userAgent(held: *Held, _: *Call) Bytes {
        return held.e.requestHeader("User-Agent");
    }
    fn referer(held: *Held, _: *Call) Bytes {
        return held.e.requestHeader("Referer");
    }
    fn contentLength(held: *Held, _: *Call) i64 {
        return if (held.e.length) |n| std.math.lossyCast(i64, n) else -1;
    }
    fn canceled(held: *Held, _: *Call) bool {
        const io = held.e.io orelse return false;
        io.checkCancel() catch {
            io.recancel();
            return true;
        };
        return false;
    }
    fn setPathValue(held: *Held, _: *Call, name: Bytes, value: Bytes) !void {
        try held.e.setPathValue(name, value);
    }
    fn pathValue(held: *Held, _: *Call, name: Bytes) !Bytes {
        return held.e.pathValue(name);
    }
    fn partHeaders(e: *Event, engine: *Engine, part: Part) !Value {
        var pairs: Event.Pairs = .empty;
        if (part.header_start > e.envelope.items.len) return error.BadRequest;
        for (e.envelope.items[part.header_start..]) |piece| {
            const line = switch (piece) {
                .bytes => |raw| std.mem.trimEnd(u8, raw, "\r\n"),
                .upload => break,
            };
            const colon = std.mem.findScalar(u8, line, ':') orelse break;
            try pairs.append(e.arena, .{ .key = line[0..colon], .value = std.mem.trim(u8, line[colon + 1 ..], " \t") });
        }
        return wrapValues(engine, e.arena, pairs.items, true);
    }
    fn parseMultipartForm(held: *Held, _: *Call) !void {
        const e = held.e;
        if (!std.mem.startsWith(u8, e.requestHeader("Content-Type"), "multipart/form-data")) return error.NotMultipart;
        _ = try @import("../../tools/router/binding.zig").form(e);
    }
    fn parts(held: *Held, call: *Call) !Value {
        const e = held.e;
        if (!std.mem.startsWith(u8, e.requestHeader("Content-Type"), "multipart/form-data")) return .nil;
        const all = try @import("../../tools/router/binding.zig").form(e);
        const fields = all[@min(all.len, (try e.query()).len)..];
        const engine = call.engine;
        const list = try engine.newArray();
        errdefer engine.free(list);
        for (fields, 0..) |field, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            const pair = try engine.newArray();
            defer engine.free(pair);
            try engine.setIndex(pair, 0, try engine.newString(field.key));
            try engine.setIndex(pair, 1, try engine.newString(field.value));
            try engine.setIndex(list, index, engine.dup(pair));
        }
        for (e.uploads.items, fields.len..) |*part, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            const pair = try engine.newArray();
            defer engine.free(pair);
            const file_header = try engine.wrap(classes(engine).part, part);
            defer engine.free(file_header);
            try engine.set(file_header, "header", try partHeaders(e, engine, part.*));
            try engine.set(file_header, "filename", try engine.newString(part.original_name));
            try engine.set(file_header, "size", .integer(std.math.cast(i64, part.size) orelse return error.TooLarge));
            try engine.setIndex(pair, 0, try engine.newString(part.key));
            try engine.setIndex(pair, 1, engine.dup(file_header));
            try engine.setIndex(list, index, engine.dup(pair));
        }
        return list;
    }
    fn formValue(held: *Held, _: *Call, name: Bytes) !Bytes {
        const e = held.e;
        const mime = e.requestHeader("Content-Type");
        if (std.mem.startsWith(u8, mime, "multipart/form-data") or std.mem.startsWith(u8, mime, "application/x-www-form-urlencoded")) {
            for (try @import("../../tools/router/binding.zig").form(e)) |pair| if (std.mem.eql(u8, pair.key, name)) return pair.value;
            return "";
        }
        return e.queryFirst(name);
    }
    fn cookieObject(engine: *Engine, name: Bytes, value: Bytes) !Value {
        const object = try engine.newObject();
        errdefer engine.free(object);
        try engine.set(object, "name", try engine.newString(name));
        try engine.set(object, "value", try engine.newString(value));
        return object;
    }
    fn cookie(held: *Held, call: *Call, name: Bytes) !Value {
        return cookieObject(call.engine, name, held.e.cookie(name) orelse return error.NoCookie);
    }
    fn cookies(held: *Held, call: *Call) !Value {
        const list = try call.engine.newArray();
        errdefer call.engine.free(list);
        var it = std.mem.splitScalar(u8, held.e.requestHeader("Cookie"), ';');
        var i: u32 = 0;
        while (it.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t");
            const equals = std.mem.findScalar(u8, item, '=') orelse continue;
            const value = std.mem.trim(u8, item[equals + 1 ..], "\"");
            try call.engine.setIndex(list, i, try cookieObject(call.engine, item[0..equals], value));
            i += 1;
        }
        return list;
    }
};

const U = struct {
    fn path(held: *Held, _: *Call) !Bytes {
        return Pattern.decode(held.e.arena, held.e.path);
    }
    fn rawPath(held: *Held, _: *Call) Bytes {
        return held.e.path;
    }
    fn rawQuery(held: *Held, _: *Call) Bytes {
        return held.e.query_string;
    }
    fn query(held: *Held, call: *Call) !Value {
        return wrapValues(call.engine, held.e.arena, try held.e.query(), false);
    }
    fn string(held: *Held, call: *Call) !Bytes {
        if (held.e.query_string.len == 0) return held.e.path;
        return call.arena.print("{s}?{s}", .{ held.e.path, held.e.query_string });
    }
};

/// e.response, the http.ResponseWriter.
const W = struct {
    fn header(held: *Held, call: *Call) !Value {
        return call.engine.wrap(classes(call.engine).response_header, held);
    }
    fn write(held: *Held, call: *Call, value: Value) !i64 {
        const bytes = try bytesOf(call.engine, held.e.arena, value);
        held.e.noContent(200);
        try held.e.write(bytes);
        return std.math.lossyCast(i64, bytes.len);
    }
    fn writeHeader(held: *Held, _: *Call, code: i64) !void {
        held.e.noContent(try statusCode(code));
    }
};

const H = struct {
    fn get(held: *Held, _: *Call, name: Bytes) Bytes {
        return held.e.responseHeader(name);
    }
    fn set(held: *Held, _: *Call, name: Bytes, value: Bytes) !void {
        const a = held.e.arena;
        try held.e.header(try a.dupe(u8, name), try a.dupe(u8, value));
    }
    fn add(held: *Held, _: *Call, name: Bytes, value: Bytes) !void {
        const a = held.e.arena;
        try held.e.addHeader(try a.dupe(u8, name), try a.dupe(u8, value));
    }
    fn del(held: *Held, _: *Call, name: Bytes) void {
        held.e.removeHeader(name);
    }
    fn values(held: *Held, call: *Call, name: Bytes) ![]const Bytes {
        var list: std.ArrayList(Bytes) = .empty;
        for (held.e.headers.items) |pair| if (std.ascii.eqlIgnoreCase(pair.key, name)) try list.append(call.arena, pair.value);
        return list.items;
    }
};

fn bindClasses(engine: *Engine, all: Classes) !void {
    @setEvalBranchQuota(20_000);
    const event = all.event;
    inline for (.{
        .{ "next", E.next },                   .{ "written", E.written },
        .{ "status", E.status },               .{ "flush", E.flush },
        .{ "isTLS", E.isTLS },                 .{ "remoteIP", E.remoteIP },
        .{ "realIP", E.realIP },               .{ "hasSuperuserAuth", E.hasSuperuserAuth },
        .{ "get", E.get },                     .{ "set", E.set },
        .{ "getAll", E.getAll },               .{ "setAll", E.setAll },
        .{ "json", E.jsonAnswer },             .{ "string", E.string },
        .{ "html", E.html },                   .{ "xml", E.xml },
        .{ "blob", E.blob },                   .{ "stream", E.stream },
        .{ "noContent", E.noContent },         .{ "redirect", E.redirect },
        .{ "fileFS", E.fileFS },               .{ "findUploadedFiles", E.findUploadedFiles },
        .{ "__body", E.body },                 .{ "__requestInfo", E.requestInfo },
        .{ "__authResponse", E.authResponse }, .{ "__enrich", E.enrich },
    }) |item| try engine.method(event, item[0], item[1]);
    try engine.property(event, "app", E.app, null);
    try engine.property(event, "auth", E.auth, E.setAuth);
    try engine.property(event, "request", E.request, null);
    try engine.property(event, "response", E.response, null);
    inline for (properties) |item| {
        const P = Property(item[0], item[1]);
        try engine.property(event, item[0], P.get, P.set);
    }

    inline for (.{ .{ "method", R.method }, .{ "url", R.url }, .{ "header", R.header }, .{ "body", R.body }, .{ "remoteAddr", R.remoteAddr }, .{ "host", R.host }, .{ "contentLength", R.contentLength } }) |item|
        try engine.property(all.request, item[0], item[1], null);
    inline for (.{ .{ "__canceled", R.canceled }, .{ "__parts", R.parts }, .{ "parseMultipartForm", R.parseMultipartForm }, .{ "setPathValue", R.setPathValue }, .{ "pathValue", R.pathValue }, .{ "formValue", R.formValue }, .{ "cookie", R.cookie }, .{ "cookies", R.cookies }, .{ "userAgent", R.userAgent }, .{ "referer", R.referer } }) |item|
        try engine.method(all.request, item[0], item[1]);

    inline for (.{ .{ "path", U.path }, .{ "rawPath", U.rawPath }, .{ "rawQuery", U.rawQuery } }) |item|
        try engine.property(all.url, item[0], item[1], null);
    try engine.method(all.url, "query", U.query);
    try engine.method(all.url, "string", U.string);

    try engine.method(all.values, "get", Values.get);
    try engine.method(all.values, "has", Values.has);
    try engine.method(all.values, "values", Values.all);

    try engine.method(all.response, "header", W.header);
    try engine.method(all.response, "write", W.write);
    try engine.method(all.response, "writeHeader", W.writeHeader);

    inline for (.{ .{ "get", H.get }, .{ "set", H.set }, .{ "add", H.add }, .{ "del", H.del }, .{ "values", H.values } }) |item|
        try engine.method(all.response_header, item[0], item[1]);
}

test {
    _ = @import("http_binds_test.zig");
}
