// Partial port of: apis/base.go (missing: UI extensions, Go handler wrappers)
const hooks = @import("request_hooks.zig");
const std = @import("std");
const Router = @import("../tools/router/Router.zig");
const Event = @import("../tools/router/Event.zig");
const ApiEvent = @import("ApiEvent.zig");
const m = @import("middlewares.zig");
const rate = @import("middlewares/rate_limit.zig");
const Bytes = []const u8;

pub fn newRouter(arena: std.mem.Allocator) !*Router {
    return routerWithFiles(arena, true);
}

pub fn routerWithFiles(arena: std.mem.Allocator, files: bool) !*Router {
    const router = try arena.create(Router);
    router.* = .{ .arena = arena };
    for ([_]Router.Middleware{
        m.activityLogger, m.panicRecover, m.rateLimit, m.loadAuthToken,
        m.rejectUnknownToken, m.superuserIPsWhitelist, m.securityHeaders, m.bodyLimit,
    }) |middleware| try router.bind(middleware);
    const api = try router.group("/api");
    try @import("settings.zig").bind(api);
    try @import("collection.zig").bind(api);
    try @import("record_crud.zig").bind(api);
    try @import("record_auth.zig").bind(api);
    try @import("logs.zig").bind(api);
    try @import("backup.zig").bind(api);
    try @import("cron.zig").bind(api);
    if (files) try @import("file.zig").bind(api);
    try @import("health.zig").bind(api);
    try @import("realtime.zig").bind(api);
    try @import("batch.zig").bind(api);
    try @import("sql.zig").bind(api);
    return router;
}


pub const Handler = struct {
    app: @import("../core/App.zig"),
    mux: Router.Mux,
    hooks: ?*@import("request_hooks.zig").Hooks = null,
    background: ?*std.Io.Group = null,
    timing: []rate.Slot,
    enrich: ApiEvent.Enrich = @import("record_enrich.zig").enrich,
    logger: ?*@import("../core/log_printer.zig").LogWriter = null,
    limits: []rate.Slot = &.{},
    states: []rate.Slot = &.{},
    redirect_hosts: []const Bytes = &.{},
    cors_origins: []const Bytes = &.{},

    pub fn serve(h: *const Handler, e: *Event, after: ?Router.Handler) Event.Error!void {
        var a: ApiEvent = undefined;
        a.init(e, h.app) catch return e.handleError(error.Internal);
        defer a.deinit();
        a.timing = h.timing;
        a.enrich = h.enrich;
        a.background = h.background;
        a.hooks = h.hooks;
        a.logger = h.logger;
        a.limits = h.limits;
        a.states = h.states;
        a.redirect_hosts = h.redirect_hosts;
        a.cors_origins = h.cors_origins;
        try h.mux.serve(e, after);
    }
};

pub fn respond(e: *Event, bytes: Bytes) Event.Error!void {
    return send(e, bytes);
}

/// Writes a record with what `?fields=` leaves of it, when that is only names; else whole, and the answer is picked
/// afterwards. The context of `Result.write`.
pub const Picked = struct {
    only: ?[]const Bytes,

    pub fn init(e: *Event) Event.Error!Picked {
        const only = try @import("../tools/picker.zig").plainNames(e.arena, try e.queryFirst("fields"));
        e.picked = only != null;
        return .{ .only = only };
    }

    pub fn write(picked: Picked, writer: *std.Io.Writer, record: *@import("../core/Record.zig")) std.Io.Writer.Error!void {
        record.writePicked(writer, picked.only) catch return error.WriteFailed;
    }
};

pub fn noContent(e: *Event) Event.Error!void {
    try send(e, null);
}

const Pending = struct {
    event: *Event,
    bytes: ?Bytes,

    fn complete(ptr: ?*anyopaque, failure: ?anyerror) anyerror!void {
        if (failure != null) return;
        // send registers only a Pending allocated in this request's arena.
        const pending: *Pending = @ptrCast(@alignCast(ptr orelse return error.Internal));
        try pending.write();
    }

    fn write(pending: Pending) Event.Error!void {
        const e = pending.event;
        const bytes = pending.bytes orelse return e.noContent(204);
        try writeJson(e, bytes);
    }
};

fn send(e: *Event, bytes: ?Bytes) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const pending: Pending = .{ .event = e, .bytes = bytes };
    const tx = a.app.tx orelse return pending.write();
    const saved = try e.arena.create(Pending);
    saved.* = pending;
    try tx.onComplete(.{ .context = saved, .func = Pending.complete });
}

fn writeJson(e: *Event, bytes: Bytes) Event.Error!void {
    if (e.picked or (try e.queryFirst("fields")).len == 0) return e.blob(200, "application/json", bytes);
    const value = @import("../tools/json.zig").parse(e.arena, bytes, .{}) catch return error.Internal;
    try e.json(200, value);
}

fn writeRow(_: void, w: *std.Io.Writer, row: Bytes) std.Io.Writer.Error!void {
    try w.writeAll(row);
}

pub fn adminList(e: *Event, fields: []const Bytes, select: @import("../db/query.zig").Select, auxiliary: bool, reader: anytype) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var resolver: @import("../tools/search/simple_field_resolver.zig").SimpleFieldResolver = .{ .allowed_fields = fields };
    var provider = @import("../tools/search/provider.zig").Provider.init(e.arena, resolver.fieldResolver());
    provider.select = select;
    var diagnostic: @import("../tools/fexpr.zig").Diagnostic = .{};
    var names: @import("../tools/search/filter.zig").Names = .{};
    provider.parse(e.query_string, &diagnostic) catch |err| return e.badRequestError("", .{ .cause = err });
    const result = blk: {
        var lease = (if (auxiliary) a.app.auxReader() else a.app.reader()) catch return error.Internal;
        defer lease.release();
        break :blk provider.exec(Bytes, lease.connection, reader, .{
            .diagnostic = &diagnostic, .names = &names, .now = .now(a.app.io()),
        }) catch |err| return e.badRequestError("", .{ .cause = err });
    };
    var request: hooks.Collections = .{ .api = a, .result = result };
    if (auxiliary) return finishPage(&request);
    try hooks.trigger("on_collections_list_request", &request, &.{}, finishPage);
}

fn finishPage(request: *hooks.Collections) Event.Error!void {
    const e = request.api.event;
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try request.result.write(&out.writer, {}, writeRow);
    e.search_result = true;
    try respond(e, out.written());
}

fn directory(io: std.Io, root: std.Io.Dir, path: Bytes) ?bool {
    const stat = root.statFile(io, path, .{}) catch return null;
    return stat.kind == .directory;
}

fn missing(e: *Event, root: std.Io.Dir, fallback: bool, comptime resolver: ?type) Event.Error!void {
    if (fallback) return @import("../tools/router/static.zig").serveWith(e, root, "index.html", resolver);
    return e.notFoundError("File not found", .none);
}

pub fn redirectPath(e: *Event, path: Bytes) Event.Error!void {
    const safe = try e.arena.print("/{s}", .{std.mem.trimStart(u8, path, "/\\")});
    try e.redirect(301, safe);
}

pub fn static(e: *Event, root: std.Io.Dir, wildcard: Bytes, fallback: bool) Event.Error!void {
    return staticWith(e, root, wildcard, fallback, null);
}

pub fn staticWith(e: *Event, root: std.Io.Dir, wildcard: Bytes, fallback: bool, comptime resolver: ?type) Event.Error!void {
    try e.set("__skipSuccessActivityLogger", .{ .bool = true });
    const io = e.io orelse return error.Internal;
    const path = std.mem.trim(u8, wildcard, "/");
    if (std.mem.findAny(u8, path, "\x00\\") != null) return missing(e, root, fallback, resolver);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return missing(e, root, fallback, resolver);
    }
    const name = if (path.len == 0) "." else path;
    const pool = @import("../tools/worker.zig").io(io);
    const dir = if (resolver) |r| blk: {
        var task = pool.concurrent(r.directory, .{ e.arena, io, root, name }) catch return error.Internal;
        break :blk task.await(pool) orelse return missing(e, root, fallback, resolver);
    } else blk: {
        var task = pool.concurrent(directory, .{ io, root, name }) catch return error.Internal;
        break :blk task.await(pool) orelse return missing(e, root, fallback, resolver);
    };
    const slash = std.mem.endsWith(u8, e.path, "/");
    if (dir and !slash) return redirectPath(e, try e.arena.print("{s}/", .{e.path}));
    if (!dir and slash) return redirectPath(e, std.mem.trimEnd(u8, e.path, "/"));
    if (!dir and std.mem.endsWith(u8, e.path, "index.html")) return redirectPath(e, e.path[0 .. e.path.len - "index.html".len]);
    @import("../tools/router/static.zig").serveWith(e, root, name, resolver) catch |err| {
        if (!fallback or err != error.Api or e.written()) return err;
        const failure = e.failure orelse return err;
        if (failure.status != 404) return err;
        e.failure = null;
        return missing(e, root, true, resolver);
    };
}
