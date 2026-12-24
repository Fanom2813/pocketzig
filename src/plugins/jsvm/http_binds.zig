// Partial port of: plugins/jsvm/binds.go (routerBinds, BindApis, the request events of hooksBinds and Middleware,
// Cookie and RequestInfo of BindCore; missing: files in bindBody into a Record, $apis.static with an fs.FS other than
// $os.dirFS, e.request.context and setPathValue)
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
const App = @import("../../core/App.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.jsvm);

// What the plugin keeps.

/// A script handler: the data of its route or middleware.
const Script = struct { plugin: *jsvm.Plugin, handler: u32 };

const Static = struct { dir: Bytes, fallback: bool };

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
            .event = try engine.defineClass(Held, "RequestEvent"),
            .request = try engine.defineClass(Held, "Request"),
            .url = try engine.defineClass(Held, "URL"),
            .response = try engine.defineClass(Held, "Response"),
            .response_header = try engine.defineClass(Held, "Header"),
            .values = try engine.defineClass(Values, "Values"),
        };
        try bindClasses(engine, state.classes);
        const prelude = try engine.compileFunction(prelude_script, "http.js");
        defer engine.free(prelude);
        const prototype = engine.classPrototype(state.classes.event);
        defer engine.free(prototype);
        const add = try engine.function("routerAdd", register);
        defer engine.free(add);
        engine.free(try engine.call(prelude, .undef, &.{ prototype, add }));
    }
};

const Classes = struct {
    event: Engine.Class(Held),
    request: Engine.Class(Held),
    url: Engine.Class(Held),
    response: Engine.Class(Held),
    response_header: Engine.Class(Held),
    values: Engine.Class(Values),
};

fn classes(engine: *Engine) *const Classes {
    return &bindings.State.of(engine).http.classes;
}

const prelude_script =
    \\(function (proto, register) {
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
    \\            static: (dir, indexFallback) => native("static", typeof dir === "string" ? dir : String(dir?.__dir ?? ""), !!indexFallback),
    \\            recordAuthResponse: (e, record, authMethod, meta) => e.__authResponse(record, authMethod ?? "", meta ?? null),
    \\            enrichRecord: (e, record, ...expands) => e.__enrich([record], expands),
    \\            enrichRecords: (e, records, ...expands) => e.__enrich(records, expands),
    \\        },
    \\    })
    \\    globalThis.RequestInfo ??= class RequestInfo { constructor(data) { Object.assign(this, data) } }
    \\    globalThis.Cookie ??= class Cookie { constructor(data) { Object.assign(this, data) } }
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
    \\        bindBody(target) { unmarshal(this.__body(), target) },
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
        const wrapped = try std.mem.concat(arena, u8, &.{ "function(e) { $app = e.app; return (", source.string, ").call(undefined, e) }" });
        const script = try arena.create(Script);
        script.* = .{ .plugin = plugin, .handler = try plugin.pool.add(wrapped, "pb.js") };
        const priority = if (object.get("priority")) |v| v.number() orelse 0 else 0;
        return .{ .id = try arena.dupe(u8, text(object, "id")), .priority = std.math.lossyCast(i32, priority), .call = runScript, .data = script };
    }
    const kind = text(object, "__apis");
    const args = if (object.get("args")) |v| v.array else &.{};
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
    if (eq(u8, kind, "static") and args.len == 2 and args[0] == .string and args[1] == .bool) {
        const data = try arena.create(Static);
        data.* = .{ .dir = try arena.dupe(u8, args[0].string), .fallback = args[1].bool };
        return .{ .call = serveStatic, .data = data };
    }
    return error.UnsupportedMiddleware;
}

/// `routerAdd` and `routerUse`: method, path, handler, middlewares. `routerUse` has no handler.
fn register(call: *Call, spec: Bytes) !void {
    const plugin = bindings.State.of(call.engine).http.loading orelse return error.RoutesAreAddedAtTheStart;
    const arena = plugin.arena.allocator();
    const items = (try json.parse(call.arena, spec, .{})).array;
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
    base.arena = e.arena;
    base.failure = .{};
    defer base.global_app = plugin.app;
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
    break :blk types;
};

/// "onRecordAuthWithOTPRequest" is "on_record_auth_with_otp_request".
fn snakeCase(comptime name: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var result: []const u8 = "";
        for (name, 0..) |char, i| {
            if (std.ascii.isUpper(char)) {
                const after_lower = i > 0 and !std.ascii.isUpper(name[i - 1]);
                const before_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
                if (after_lower or before_lower) result = result ++ "_";
                result = result ++ &[_]u8{std.ascii.toLower(char)};
            } else result = result ++ &[_]u8{char};
        }
        return result;
    }
}

/// Binds the handlers that the files registered with `onRecordsListRequest` and the other request hooks of the server.
pub fn bindRequestHooks(plugin: *jsvm.Plugin, hooks: *request_hooks.Hooks) !void {
    for (plugin.registrations.items) |registration| {
        inline for (jsvm.hook_names, 0..) |name, i| {
            const field = comptime snakeCase(name);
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
    const kind = std.meta.fieldIndex(request_hooks.Hooks, field).?;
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
    .{ "isNewRecord", "is_new_record" },    .{ "createData", "create_data" },       .{ "newEmail", "new_email" },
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

fn Property(comptime name: []const u8, comptime field: []const u8) type {
    return struct {
        fn get(held: *Held, call: *Call) !Value {
            const hook = held.hook orelse return .undef;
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

fn bytesOf(engine: *Engine, a: Allocator, value: Value) !Bytes {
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
        if (engine.arrayBuffer(buffer)) |bytes| {
            const offset = try engine.get(value, "byteOffset");
            defer engine.free(offset);
            const length = try engine.get(value, "byteLength");
            defer engine.free(length);
            const start = std.math.lossyCast(usize, try engine.toInt(offset));
            const size = std.math.lossyCast(usize, try engine.toInt(length));
            if (start <= bytes.len and size <= bytes.len - start) return a.dupe(u8, bytes[start..][0..size]);
        }
    }
    return engine.string(a, value);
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
    fn body(held: *Held, call: *Call) !Value {
        return call.engine.fromJson(try held.e.bindBody());
    }
    fn findUploadedFiles(held: *Held, call: *Call, key: Bytes) !Value {
        const files = try held.e.findUploadedFiles(key);
        const a = held.e.arena;
        const list = try a.alloc(json.Value, files.len);
        for (list, files) |*to, file| {
            var object: json.Object = .empty;
            try object.put(a, "name", .{ .string = file.name });
            try object.put(a, "originalName", .{ .string = file.original_name });
            try object.put(a, "size", .{ .integer = std.math.lossyCast(i64, file.size) });
            to.* = .{ .object = object };
        }
        return call.engine.fromJson(.{ .array = list });
    }
    fn requestInfo(held: *Held, call: *Call) !Value {
        const a = try apiOf(held);
        const info = try a.requestInfo();
        const arena = held.e.arena;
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
        const result = try call.engine.fromJson(.{ .object = object });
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
        const names = try call.engine.toJson(arena, expands);
        const defaults = try arena.alloc(Bytes, if (names == .array) names.array.len else 0);
        for (defaults, 0..) |*to, i| to.* = if (names.array[i] == .string) names.array[i].string else return error.InvalidExpand;
        try @import("../../apis/record_enrich.zig").enrichRecords(.{
            .app = a.app,
            .arena = arena,
            .collections = a.collections,
            .request_info = try a.requestInfo(),
        }, records, defaults);
    }
};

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
    fn pathValue(held: *Held, _: *Call, name: Bytes) !Bytes {
        return held.e.pathValue(name);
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
    inline for (.{ .{ "pathValue", R.pathValue }, .{ "formValue", R.formValue }, .{ "cookie", R.cookie }, .{ "cookies", R.cookies }, .{ "userAgent", R.userAgent }, .{ "referer", R.referer } }) |item|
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
