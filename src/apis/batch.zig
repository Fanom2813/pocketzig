// Partial port of: apis/batch.go (missing: a request runs inside the request hooks of the one before it only
// up to `max_nesting` deep, as a stack does not grow without end; a hook can not swallow the failure of a later
// request; a time limit that passes while a request runs is seen when it ends; a closed connection does not
// interrupt)
//! Many record writes in one transaction.
const std = @import("std");
const ApiEvent = @import("ApiEvent.zig");
const hooks = @import("request_hooks.zig");
const record_crud = @import("record_crud.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const App = @import("../core/App.zig");
const records = @import("../core/record_query.zig");
const events = @import("../core/events.zig");
const json = @import("../tools/json.zig");
const validation = @import("../tools/validation/validation.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const default_timeout = 3;
/// Requests that run inside the hooks of others, one in another.
const max_nesting = 32;
const default_max_body = 128 << 20;
const info_context = @import("../core/request_info.zig").context_batch;

pub fn bind(api: *Router) !void {
    const group = try api.group("/batch");
    // The limit of the body is that of the settings.
    try (try group.post("", batch)).unbind("pbBodyLimit");
}

/// One of the requests of a batch.
pub const Request = struct {
    method: Bytes = "",
    url: Bytes = "",
    headers: []const Event.Pair = &.{},
    body: json.Object = .empty,
    /// The files of the request, under the names of their fields.
    files: []const @import("../tools/router/multipart.zig").File = &.{},
};

fn readFailed(e: *Event, cause: anyerror) Event.Error {
    return e.badRequestError("Failed to read the submitted batch data.", .{ .cause = cause });
}

fn batch(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const settings = a.settings.value.batch;
    if (!settings.enabled or settings.max_requests <= 0) return e.forbiddenError("Batch requests are not allowed.", .none);

    const max_body = if (settings.max_body_size > 0) settings.max_body_size else default_max_body;
    e.limit = std.math.cast(usize, max_body) orelse std.math.maxInt(usize);
    if ((e.length orelse 0) > e.limit) return error.TooLarge;

    const body = e.bindBody() catch |err| switch (err) {
        error.OutOfMemory, error.TooLarge => return err,
        else => return readFailed(e, err),
    };
    const requests = parseRequests(e.arena, body.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return readFailed(e, err),
    };
    if (e.uploads.items.len != 0) {
        for (requests, 0..) |*request, i| request.files = try filesOf(e, i);
    }

    var errors: validation.Errors = .{};
    if (requests.len == 0) {
        try errors.field(e.arena, "requests", validation.err_required);
    } else if (try validation.length(e.arena, requests.len, 0, std.math.cast(usize, settings.max_requests) orelse 0)) |issue| {
        try errors.field(e.arena, "requests", issue);
    } else {
        var list: validation.Errors = .{};
        for (requests, 0..) |request, i| {
            const failure = try check(e.arena, request) orelse continue;
            try list.put(e.arena, try e.arena.print("{d}", .{i}), failure);
        }
        if (list.filter()) |failure| try errors.put(e.arena, "requests", failure);
    }
    if (errors.filter() != null) return e.badRequestError("Invalid batch request data.", .{ .fields = errors });

    var event: hooks.Batch = .{
        .api = a,
        .requests = requests,
        .timeout = .fromSeconds(if (settings.timeout > 0) settings.timeout else default_timeout),
    };
    try hooks.trigger("on_batch_request", &event, &.{}, process);
}

fn check(arena: Allocator, request: Request) Allocator.Error!?validation.Failure {
    var errors: validation.Errors = .{};
    if (request.method.len == 0) {
        try errors.field(arena, "method", validation.err_required);
    } else for ([_]Bytes{ "GET", "POST", "PUT", "PATCH", "DELETE" }) |method| {
        if (std.mem.eql(u8, method, request.method)) break;
    } else try errors.field(arena, "method", validation.newError("validation_in_invalid", "must be a valid value"));
    if (request.url.len == 0) {
        try errors.field(arena, "url", validation.err_required);
    } else try errors.field(arena, "url", try validation.length(arena, request.url.len, 0, 2000));
    return errors.filter();
}

fn text(value: ?json.Value) !Bytes {
    return switch (value orelse return "") {
        .string => |s| s,
        .null => "",
        else => error.InvalidType,
    };
}

fn object(value: ?json.Value) !json.Object {
    return switch (value orelse return .empty) {
        .object => |o| o,
        .null => .empty,
        else => error.InvalidType,
    };
}

/// What Go unmarshals into its list of InternalRequest.
fn parseRequests(arena: Allocator, body: json.Object) ![]Request {
    const items = switch (body.get("requests") orelse return &.{}) {
        .array => |items| items,
        .null => return &.{},
        else => return error.InvalidType,
    };
    const result = try arena.alloc(Request, items.len);
    for (result, items) |*request, item| {
        const source = try object(item);
        var headers: std.ArrayList(Event.Pair) = .empty;
        const given = try object(source.get("headers"));
        for (given.keys(), given.values()) |key, value| try headers.append(arena, .{ .key = key, .value = try text(value) });
        request.* = .{
            .method = try text(source.get("method")),
            .url = try text(source.get("url")),
            .headers = headers.items,
            .body = try object(source.get("body")),
        };
    }
    return result;
}

/// The files that were sent as "requests.N.field" or "requests[N].field".
fn filesOf(e: *Event, index: usize) Allocator.Error![]const @import("../tools/router/multipart.zig").File {
    const prefixes = [_]Bytes{
        try e.arena.print("requests.{d}.", .{index}),
        try e.arena.print("requests[{d}].", .{index}),
    };
    var result: std.ArrayList(@import("../tools/router/multipart.zig").File) = .empty;
    for (e.uploads.items) |upload| {
        for (prefixes) |prefix| {
            if (!std.mem.startsWith(u8, upload.key, prefix)) continue;
            var file = upload;
            file.key = upload.key[prefix.len..];
            try result.append(e.arena, file);
        }
    }
    return result.items;
}

/// The route a request of a batch may have, taken apart.
const Action = struct {
    collection: Bytes,
    id: ?Bytes,
    /// With its "?", or empty.
    query: Bytes,
};

fn action(url: Bytes) ?Action {
    const mark = std.mem.findScalar(u8, url, '?') orelse url.len;
    var rest = std.mem.cutPrefix(u8, url[0..mark], "/api/collections/") orelse return null;
    const end = std.mem.findScalar(u8, rest, '/') orelse return null;
    const collection = rest[0..end];
    rest = std.mem.cutPrefix(u8, rest[end..], "/records") orelse return null;
    if (collection.len == 0) return null;
    const query = url[mark..];
    if (rest.len == 0) return .{ .collection = collection, .id = null, .query = query };
    const id = std.mem.cutPrefix(u8, rest, "/") orelse return null;
    if (id.len == 0 or std.mem.findScalar(u8, id, '/') != null) return null;
    return .{ .collection = collection, .id = id, .query = query };
}

const Run = struct {
    parent: *ApiEvent,
    mux: Router.Mux,
    event: *hooks.Batch,
    /// The answered requests, whose answers are written when the transaction commits.
    answered: []*Event,
    /// The answer of the request that failed, and its place.
    failed: ?struct { index: usize, response: Bytes } = null,
    /// The transaction, which every request runs in.
    app: App = undefined,
    deadline: std.Io.Timestamp = .{ .nanoseconds = 0 },
    /// The next request to run.
    at: usize = 0,
    nesting: usize = 0,
    /// Why requests that ran inside others stopped, when none of them failed.
    stopped: ?anyerror = null,

    fn expired(run: *const Run) bool {
        const clock = run.event.clock;
        return clock.read(clock.context, run.app.io()).nanoseconds >= run.deadline.nanoseconds;
    }

    /// The rest of the requests, inside the hooks of the one that ran.
    fn rest(context: *anyopaque) Event.Error!void {
        // `steps` gives a `Run`.
        const run: *Run = @ptrCast(@alignCast(context));
        run.nesting += 1;
        defer run.nesting -= 1;
        run.steps() catch |err| {
            if (run.failed == null and run.stopped == null) run.stopped = err;
            return error.Internal;
        };
    }

    fn steps(run: *Run) anyerror!void {
        while (run.at < run.event.requests.len) {
            const i = run.at;
            run.at += 1;
            if (run.expired()) return error.BatchTransactionTimeout;
            const sub = try run.parent.event.arena.create(Event);
            const result = dispatch(run, run.app, run.event.requests[i], sub);
            if (run.stopped) |err| return err;
            result catch |err| {
                // A later request that failed has its own answer.
                if (run.failed == null) {
                    // What the router would answer.
                    try sub.handleError(err);
                    run.failed = .{ .index = i, .response = sub.output };
                }
            };
            if (run.failed != null) return error.BatchRequestFailed;
            run.answered[i] = sub;
        }
    }
};

fn process(event: *hooks.Batch) Event.Error!void {
    const a = event.api;
    const e = a.event;
    // The handlers of the records, without the middlewares of the server.
    var router: Router = .{ .arena = e.arena };
    record_crud.bind(router.group("/api") catch return error.OutOfMemory) catch return error.OutOfMemory;
    var run: Run = .{
        .parent = a,
        .mux = router.buildMux() catch return error.Internal,
        .event = event,
        .answered = try e.arena.alloc(*Event, event.requests.len),
    };
    var failure: events.Failure = .{};
    var app = a.app;
    app.report = &failure;
    app.runInTransaction(&run, transact) catch |err| {
        if (run.failed) |failed| return batchError(e, failed.index, failed.response);
        if (failure.api) |api| {
            e.failure = api.*;
            return error.Api;
        }
        return e.badRequestError("Batch transaction failed.", .{ .cause = err });
    };

    var out: std.Io.Writer.Allocating = .init(e.arena);
    write(run.answered, &out.writer) catch return error.OutOfMemory;
    try e.blob(200, "application/json", out.written());
}

fn write(answered: []const *Event, writer: *std.Io.Writer) !void {
    try writer.writeByte('[');
    for (answered, 0..) |sub, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"body\":");
        const body = std.mem.trim(u8, sub.output, " \r\n");
        try writer.writeAll(if (body.len == 0) "null" else body);
        try writer.print(",\"status\":{d}}}", .{sub.code});
    }
    try writer.writeByte(']');
}

fn batchError(e: *Event, index: usize, response: Bytes) Event.Error {
    var item: json.Object = .empty;
    try item.put(e.arena, "code", .{ .string = "batch_request_failed" });
    try item.put(e.arena, "message", .{ .string = "Batch request failed." });
    try item.put(e.arena, "response", json.parse(e.arena, response, .{}) catch return error.Internal);
    var list: json.Object = .empty;
    try list.put(e.arena, try e.arena.print("{d}", .{index}), .{ .object = item });
    var data: json.Object = .empty;
    try data.put(e.arena, "requests", .{ .object = list });
    return e.badRequestError("Batch transaction failed.", .{ .safe = data });
}

fn transact(run: *Run, app: App) anyerror!void {
    const clock = run.event.clock;
    run.app = app;
    run.deadline = clock.read(clock.context, app.io()).addDuration(run.event.timeout);
    try run.steps();
    if (run.expired()) return error.BatchTransactionTimeout;
}

/// Runs one request through the handler of its route, as the caller of the batch and in its transaction.
/// `sub` is filled in first, so that the caller can write the answer of an error to it.
fn dispatch(run: *Run, app: App, request: Request, sub: *Event) Event.Error!void {
    const parent = run.parent;
    const e = parent.event;
    const arena = e.arena;
    sub.* = .{ .arena = arena, .io = e.io, .remote = e.remote, .tls = e.tls, .method = request.method, .path = "" };

    var method = request.method;
    var url = request.url;
    var found = action(url) orelse return unknown(sub);
    if (std.mem.eql(u8, method, "PUT")) {
        if (found.id != null) return unknown(sub);
        // An upsert: a change of the record if there is one with the id of the body.
        const id = @import("../core/value.zig").Value.fromJson(request.body.get("id") orelse .null).toString(arena) catch return error.OutOfMemory;
        const existing = id.len != 0 and blk: {
            const collection = parent.collections.find(found.collection) orelse break :blk false;
            _ = records.findRecordById(app, arena, collection, id) catch break :blk false;
            break :blk true;
        };
        method = if (existing) "PATCH" else "POST";
        url = if (existing)
            try arena.print("/api/collections/{s}/records/{s}{s}", .{ found.collection, id, found.query })
        else
            try arena.print("/api/collections/{s}/records{s}", .{ found.collection, found.query });
        found = action(url) orelse return unknown(sub);
    } else {
        const has_id = found.id != null;
        const wanted = if (std.mem.eql(u8, method, "POST")) false else if (std.mem.eql(u8, method, "PATCH") or std.mem.eql(u8, method, "DELETE")) true else return unknown(sub);
        if (has_id != wanted) return unknown(sub);
    }
    const mark = std.mem.findScalar(u8, url, '?') orelse url.len;
    sub.method = method;
    sub.path = url[0..mark];
    sub.query_string = if (mark < url.len) url[mark + 1 ..] else "";

    var headers: Event.Pairs = .empty;
    next: for (e.incoming) |pair| {
        if (std.ascii.eqlIgnoreCase(pair.key, "Content-Type") or std.ascii.eqlIgnoreCase(pair.key, "Content-Length")) continue;
        for (request.headers) |own| if (!std.ascii.eqlIgnoreCase(own.key, "Authorization") and std.ascii.eqlIgnoreCase(own.key, pair.key)) continue :next;
        try headers.append(arena, pair);
    }
    for (request.headers) |own| {
        if (std.ascii.eqlIgnoreCase(own.key, "Authorization") or std.ascii.eqlIgnoreCase(own.key, "Content-Type")) continue;
        try headers.append(arena, own);
    }

    var body = request.body;
    var payload: std.Io.Writer.Allocating = .init(arena);
    if (request.files.len != 0) {
        // A file takes the place of a value of its name.
        body = try request.body.clone(arena);
        for (request.files) |upload| _ = body.orderedRemove(upload.key);
    }
    (json.Value{ .object = body }).write(arena, &payload.writer) catch return error.OutOfMemory;
    if (request.files.len == 0) {
        try headers.append(arena, .{ .key = "Content-Type", .value = "application/json" });
        sub.body = payload.written();
        sub.length = payload.written().len;
    } else {
        try headers.append(arena, .{ .key = "Content-Type", .value = "multipart/form-data; boundary=batch" });
        sub.form = try arena.dupe(Event.Pair, &.{.{ .key = "@jsonPayload", .value = payload.written() }});
        // Already parsed: only that there is a body is looked at.
        sub.length = payload.written().len;
        // The files stay those of the batch, which closes them.
        try sub.uploads.appendSlice(arena, request.files);
    }
    sub.incoming = headers.items;
    try sub.values.put(arena, "infoContext", .{ .string = info_context });

    const api = try arena.create(ApiEvent);
    api.* = parent.*;
    api.event = sub;
    api.app = app;
    api.cached = null;
    sub.api = api;
    if (run.nesting < max_nesting and hooked(parent, method)) {
        const finalizer = try arena.create(ApiEvent.Finalizer);
        finalizer.* = .{ .context = run, .call = Run.rest };
        api.finalizer = finalizer;
    }
    // A path that the router would rewrite names no record.
    for ([_]Bytes{ found.collection, found.id orelse "-" }) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return sub.notFoundError("", .none);
    }
    try run.mux.dispatch(sub);
}

/// Without a handler nothing sees whether the next request runs inside this one or after it.
fn hooked(a: *const ApiEvent, method: Bytes) bool {
    const all = a.hooks orelse return false;
    if (std.mem.eql(u8, method, "POST")) return all.on_record_create_request.length() != 0;
    if (std.mem.eql(u8, method, "PATCH")) return all.on_record_update_request.length() != 0;
    return all.on_record_delete_request.length() != 0;
}

fn unknown(sub: *Event) Event.Error {
    return sub.badRequestError("", .{ .cause = error.UnknownBatchRequestAction });
}

test {
    _ = @import("batch_test.zig");
}
