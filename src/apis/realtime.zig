// Ported from: apis/realtime.go
//! The SSE connection, the subscriptions of its client, and what is broadcast to them after records change.
//! Where Go broadcasts per chunk of clients, one thread does it here: a message never waits for a client. A
//! rule is checked, a record enriched and a message written once for each topic and auth record, however many
//! clients have them.
const std = @import("std");
const ApiEvent = @import("ApiEvent.zig");
const hooks = @import("request_hooks.zig");
const middlewares = @import("middlewares.zig");
const record_enrich = @import("record_enrich.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Collections = @import("../core/collections.zig").Snapshot;
const events = @import("../core/events.zig");
const records = @import("../core/record_query.zig");
const RequestInfo = @import("../core/request_info.zig");
const RecordFieldResolver = @import("../core/record_field_resolver.zig").RecordFieldResolver;
const Client = @import("../tools/subscriptions/Client.zig");
const Message = @import("../tools/subscriptions/Message.zig");
const filters = @import("../tools/search/filter.zig");
const fexpr = @import("../tools/fexpr.zig");
const expression = @import("../db/expression.zig");
const picker = @import("../tools/picker.zig");
const json = @import("../tools/json.zig");
const validation = @import("../tools/validation/validation.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.apis);

/// The key of the client value that holds its auth state.
pub const auth_key = "auth";
/// The key of the client value that holds the IP of who opened the connection.
pub const ip_key = "pbRealtimeClientIP";

/// The routes. `bindEvents` is needed too, once for each app.
pub fn bind(api: *Router) !void {
    const group = try api.group("/realtime");
    try (try group.get("", connect)).bind(middlewares.skipSuccessActivityLog);
    _ = try group.post("", setSubscriptions);
}

// ---------------------------------------------------------------- client values

/// The auth record of a client: a copy of its own, shared by the clients that got it together.
pub const Auth = struct {
    arena: *std.heap.ArenaAllocator,
    collections: *Collections,
    record: *Record,

    pub fn deinit(auth: *Auth, gpa: Allocator) void {
        auth.arena.deinit();
        gpa.destroy(auth.arena);
        auth.collections.release();
    }

    /// The record as it is stored now.
    fn load(app: App, collection_id: Bytes, record_id: Bytes) !Client.Value {
        const gpa = app.shared.gpa;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const collections = try app.collections();
        errdefer collections.release();
        const collection = collections.find(collection_id) orelse return error.CollectionNotFound;
        const record = try records.findRecordById(app, arena.allocator(), collection, record_id);
        return Client.Value.box(gpa, Auth, .{ .arena = arena, .collections = collections, .record = record });
    }
};

/// The auth state of a client; the caller releases `value`.
pub const Held = struct { value: Client.Value, auth: *Auth };

pub fn authOf(client: *Client) ?Held {
    const value = client.get(auth_key) orelse return null;
    const auth = value.cast(Auth) orelse {
        value.release();
        return null;
    };
    return .{ .value = value, .auth = auth };
}

/// Makes `record`, as stored, the auth state of the client; null makes it a guest.
pub fn setAuth(app: App, client: *Client, record: ?*const Record) !void {
    const auth = record orelse return client.unset(auth_key);
    const value = try Auth.load(app, auth.collection.id, auth.id);
    defer value.release();
    try client.set(auth_key, value);
}

pub const Ip = struct {
    text: []u8,

    pub fn deinit(ip: *Ip, gpa: Allocator) void {
        gpa.free(ip.text);
    }
};

pub fn ipOf(client: *Client, arena: Allocator) !?Bytes {
    const value = client.get(ip_key) orelse return null;
    defer value.release();
    const ip = value.cast(Ip) orelse return null;
    return try arena.dupe(u8, ip.text);
}

// ---------------------------------------------------------------- routes

fn connect(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    try e.header("Content-Type", "text/event-stream");
    try e.header("Cache-Control", "no-store");
    // nginx would hold the messages back.
    try e.header("X-Accel-Buffering", "no");

    const gpa = a.app.shared.gpa;
    const client = Client.create(gpa, a.app.io()) catch |err| return e.internalServerError("Failed to initialize SSE connection.", .{ .cause = err });
    defer client.release();
    {
        const text = try gpa.dupe(u8, try a.realIP());
        const value = Client.Value.box(gpa, Ip, .{ .text = text }) catch |err| {
            gpa.free(text);
            return err;
        };
        defer value.release();
        try client.set(ip_key, value);
    }

    var request: hooks.RealtimeConnect = .{ .api = a, .client = client };
    try hooks.trigger("on_realtime_connect_request", &request, &.{}, serveConnection);
}

fn serveConnection(request: *hooks.RealtimeConnect) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const client = request.client;
    const io = a.app.io();
    const broker = &a.app.shared.subscriptions;

    try broker.register(client);
    defer broker.unregister(client.id());
    log.debug("realtime connection established: {s}", .{client.id()});

    // What one message needs is dropped before the next.
    var scratch: std.heap.ArenaAllocator = .init(a.app.shared.gpa);
    defer scratch.deinit();

    var watch: Event.Watch = .{};
    defer watch.stop();
    e.noContent(200);
    {
        const data = try scratch.allocator().print("{{\"clientId\":\"{s}\"}}", .{client.id()});
        const message = try Message.create(a.app.shared.gpa, "PB_CONNECT", data);
        defer message.release();
        deliver(a, scratch.allocator(), client, message, &watch) catch |err| {
            log.debug("realtime connection closed (failed to deliver PB_CONNECT): {t}", .{err});
            return;
        };
    }

    // The longest a connection lives, so that they do not add up.
    const end = std.Io.Timestamp.now(io, .awake).addDuration(request.max_timeout);
    while (true) {
        const left = std.Io.Timestamp.now(io, .awake).durationTo(end);
        if (left.nanoseconds <= 0) break;
        const wait: std.Io.Duration = if (left.nanoseconds < request.idle_timeout.nanoseconds) left else request.idle_timeout;
        // Null: the client was discarded. An error: it was idle, or the request is cancelled.
        const message = (client.receive(.{ .duration = .{ .raw = wait, .clock = .awake } }) catch break) orelse break;
        defer message.release();
        _ = scratch.reset(.retain_capacity);
        deliver(a, scratch.allocator(), client, message, &watch) catch |err| {
            log.debug("realtime connection closed (failed to deliver message): {t}", .{err});
            return;
        };
    }
    log.debug("realtime connection closed: {s}", .{client.id()});
}

fn deliver(a: *ApiEvent, arena: Allocator, client: *Client, message: *Message, watch: *Event.Watch) anyerror!void {
    var event: events.RealtimeMessageEvent = .{ .app = a.app, .arena = arena, .client = client, .message = message, .request = a.event };
    try events.trigger(&a.app.hooks().on_realtime_message_send, arena, &event, &.{}, Target{ .event = a.event, .watch = watch }, send);
}

/// `events.trigger` wants the context by value.
const Target = struct { event: *Event, watch: *Event.Watch };

fn send(target: Target, event: *events.RealtimeMessageEvent) anyerror!void {
    const e = target.event;
    // Sends the headers, the first time.
    try e.flush();
    if (target.watch.task == null) target.watch.* = try e.watchGone(event.client, Client.discard);
    if (e.sink) |sink| {
        try event.message.writeSSE(sink, event.client.id());
        return e.flush();
    }
    // Without a connection, as in tests, the messages are collected.
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try event.message.writeSSE(&out.writer, event.client.id());
    try e.write(out.written());
}

const Subscribe = struct {
    clientId: Bytes = "",
    subscriptions: []const Bytes = &.{},
};

/// Null when the form is right.
fn check(arena: Allocator, form: Subscribe) Allocator.Error!?validation.Errors {
    var errors: validation.Errors = .{};
    if (form.clientId.len == 0) {
        try errors.field(arena, "clientId", validation.err_required);
    } else try errors.field(arena, "clientId", try validation.length(arena, form.clientId.len, 1, 255));
    if (try validation.length(arena, form.subscriptions.len, 0, 1000)) |issue| {
        try errors.field(arena, "subscriptions", issue);
    } else {
        var each: validation.Errors = .{};
        for (form.subscriptions, 0..) |topic, i| {
            const issue = try validation.length(arena, topic.len, 0, 2500) orelse continue;
            try each.field(arena, try arena.print("{d}", .{i}), issue);
        }
        if (each.filter()) |failure| try errors.put(arena, "subscriptions", failure);
    }
    return if (errors.filter() == null) null else errors;
}

fn isSameAuth(a: *const Record, b: ?*const Record) bool {
    const other = b orelse return false;
    return std.mem.eql(u8, a.id, other.id) and std.mem.eql(u8, a.collection.id, other.collection.id);
}

/// After a reconnect a client has to send its subscriptions again.
fn setSubscriptions(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var form: Subscribe = .{};
    e.bindInto(&form) catch |err| return e.badRequestError("", .{ .cause = err });
    if (try check(e.arena, form)) |errors| return e.badRequestError("", .{ .fields = errors });

    const client = a.app.shared.subscriptions.clientById(form.clientId) catch |err|
        return e.notFoundError("Missing or invalid client id.", .{ .cause = err });
    defer client.release();

    // A guest may sign in; any other change of who is signed in is refused.
    if (authOf(client)) |held| {
        defer held.value.release();
        if (!isSameAuth(held.auth.record, a.auth)) return e.forbiddenError("The current and the previous request authorization don't match.", .none);
    }

    var request: hooks.RealtimeSubscribe = .{ .api = a, .client = client, .subscriptions = form.subscriptions };
    try hooks.trigger("on_realtime_subscribe_request", &request, &.{}, subscribe);
}

fn subscribe(request: *hooks.RealtimeSubscribe) Event.Error!void {
    const a = request.api;
    const e = a.event;
    setAuth(a.app, request.client, a.auth) catch |err| return e.internalServerError("", .{ .cause = err });
    request.client.unsubscribe(&.{});
    request.client.subscribe(request.subscriptions) catch return error.OutOfMemory;
    log.debug("realtime subscriptions updated: {s}", .{request.client.id()});
    e.noContent(204);
}

// ---------------------------------------------------------------- auth states of the clients

const AuthChange = union(enum) {
    /// The record was saved: the state follows it, or ends if its token key changed.
    updated: *const Record,
    /// The record is gone.
    deleted: struct { collection: Bytes, id: Bytes },
    /// Every state of the collection ends.
    collection: Bytes,
};

fn changeAuth(app: App, change: AuthChange) !void {
    const broker = &app.shared.subscriptions;
    if (broker.totalClients() == 0) return;
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    const clients = try broker.clients(arena.allocator());
    defer @TypeOf(broker.*).release(clients);

    // Loaded once, for the first client that needs it.
    var fresh: ?Client.Value = null;
    defer if (fresh) |value| value.release();

    for (clients) |client| {
        const held = authOf(client) orelse continue;
        defer held.value.release();
        const auth = held.auth.record;
        switch (change) {
            .updated => |record| {
                if (!std.mem.eql(u8, auth.id, record.id) or !std.mem.eql(u8, auth.collection.name, record.collection.name)) continue;
                if (fresh == null) fresh = try Auth.load(app, record.collection.id, record.id);
                const stored = fresh.?.cast(Auth) orelse continue; // Filled just before.
                if (std.mem.eql(u8, try auth.tokenKey(), try stored.record.tokenKey())) {
                    try client.set(auth_key, fresh.?);
                } else client.unset(auth_key);
            },
            .deleted => |gone| {
                if (std.mem.eql(u8, auth.id, gone.id) and std.mem.eql(u8, auth.collection.name, gone.collection)) client.unset(auth_key);
            },
            .collection => |name| if (std.mem.eql(u8, auth.collection.name, name)) client.unset(auth_key),
        }
    }
}

// ---------------------------------------------------------------- broadcasts

/// The messages of a delete, made while the record still exists and sent when it is gone.
const Pending = struct {
    messages: std.ArrayList(*Message) = .empty,

    pub fn deinit(pending: *Pending, gpa: Allocator) void {
        for (pending.messages.items) |message| message.release();
        pending.messages.deinit(gpa);
    }

    /// Takes its own reference. One transaction deletes a record once, so only one thread adds under `key`.
    fn add(client: *Client, key: Bytes, message: *Message) !void {
        const value = client.get(key) orelse blk: {
            const new = try Client.Value.box(client.gpa, Pending, .{});
            errdefer new.release();
            try client.set(key, new);
            break :blk new;
        };
        defer value.release();
        const pending = value.cast(Pending) orelse return error.UnexpectedValue;
        try pending.messages.append(client.gpa, message);
        message.retain();
    }
};

fn dryKey(arena: Allocator, model: events.Model) !Bytes {
    return arena.print("delete/{s}/{s}", .{ model.tableName(), model.pk() });
}

/// Sends what `key` holds, or only forgets it.
fn flushPending(app: App, key: Bytes, deliver_them: bool) !void {
    const broker = &app.shared.subscriptions;
    if (broker.totalClients() == 0) return;
    var arena: std.heap.ArenaAllocator = .init(app.shared.gpa);
    defer arena.deinit();
    const clients = try broker.clients(arena.allocator());
    defer @TypeOf(broker.*).release(clients);
    for (clients) |client| {
        const value = client.get(key) orelse continue;
        defer value.release();
        client.unset(key);
        if (!deliver_them) continue;
        const pending = value.cast(Pending) orelse continue;
        for (pending.messages.items) |message| client.send(message);
    }
}

const Broadcast = struct {
    app: App,
    /// The app the rules are checked with: for a delete the one outside its transaction, where related records
    /// that go with it still exist.
    access: App,
    collections: *const Collections,
    record: *const Record,
    action: Bytes,
};

/// Sends the change of `record` to who is subscribed to it and may see it. With `pending_key` the messages are
/// only kept, under that key.
fn broadcast(app: App, access: App, action: Bytes, record: *const Record, pending_key: ?Bytes) !void {
    const broker = &app.shared.subscriptions;
    if (broker.totalClients() == 0) return;
    const gpa = app.shared.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const clients = try broker.clients(arena);
    defer @TypeOf(broker.*).release(clients);
    const collections = try access.collections();
    defer collections.release();

    const collection = record.collection;
    const one = [_]Bytes{
        try arena.print("{s}/{s}?", .{ collection.name, record.id }),
        try arena.print("{s}/{s}?", .{ collection.id, record.id }),
    };
    // The last two, without "/*", are deprecated and the same.
    const all = [_]Bytes{
        try arena.print("{s}/*?", .{collection.name}),
        try arena.print("{s}/*?", .{collection.id}),
        try arena.print("{s}?", .{collection.name}),
        try arena.print("{s}?", .{collection.id}),
    };
    const prefixes = one ++ all;

    const job: Broadcast = .{ .app = app, .access = access, .collections = collections, .record = record, .action = action };
    // By topic and auth record; null where nothing is sent.
    var cases: std.StringHashMapUnmanaged(?*Message) = .empty;
    defer {
        var made = cases.valueIterator();
        while (made.next()) |message| if (message.*) |m| m.release();
    }
    var per_client: std.heap.ArenaAllocator = .init(gpa);
    defer per_client.deinit();
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();

    for (clients) |client| {
        _ = per_client.reset(.retain_capacity);
        const scratch = per_client.allocator();
        const subscriptions = try client.subscriptions(scratch, &prefixes);
        if (subscriptions.len == 0) continue;
        const held = authOf(client);
        defer if (held) |h| h.value.release();
        const auth: ?*const Record = if (held) |h| h.auth.record else null;

        for (subscriptions) |subscription| {
            const key = try scratch.print("{s}\x00{s}/{s}", .{
                subscription.name,
                if (auth) |r| r.collection.id else "",
                if (auth) |r| r.id else "",
            });
            var found = cases.get(key);
            if (found == null) {
                const view = for (one) |prefix| {
                    if (std.mem.startsWith(u8, subscription.name, prefix) or std.mem.eql(u8, subscription.name, prefix[0 .. prefix.len - 1])) break true;
                } else false;
                _ = work.reset(.retain_capacity);
                const message = messageOf(job, work.allocator(), subscription, auth, if (view) collection.view_rule else collection.list_rule) catch |err| blk: {
                    if (err == error.OutOfMemory) return err;
                    log.debug("failed to make the realtime message of {s}/{s} for {s}: {t}", .{ collection.name, record.id, subscription.name, err });
                    break :blk null;
                };
                errdefer if (message) |m| m.release();
                try cases.put(arena, try arena.dupe(u8, key), message);
                found = message;
            }
            const message = found.? orelse continue; // Set just above if it was not.
            if (pending_key) |name| try Pending.add(client, name, message) else client.send(message);
        }
    }
}

fn pairs(arena: Allocator, params: Client.Params) ![]const RequestInfo.Pair {
    const result = try arena.alloc(RequestInfo.Pair, params.count());
    for (result, params.keys(), params.values()) |*pair, name, value| pair.* = .{ .name = name, .value = value };
    return result;
}

/// The message of one subscription, or null when the subscriber may not see the record.
fn messageOf(job: Broadcast, arena: Allocator, subscription: Client.Subscription, auth: ?*const Record, rule: ?Bytes) !?*Message {
    const info = try arena.create(RequestInfo);
    info.* = .{
        .context = RequestInfo.context_realtime,
        .method = "GET",
        .query = try pairs(arena, subscription.options.query),
        .headers = try pairs(arena, subscription.options.headers),
    };
    if (auth) |shared| {
        // What is made from the auth record goes to this arena, not to the one that the clients share.
        const own = try arena.create(Record);
        own.* = shared.*;
        own.arena = arena;
        info.auth = own;
    }
    if (!try canSee(job.access, arena, job.collections, job.record, info, rule)) return null;

    // Without expands and custom values: what may be asked for is not known yet.
    var source = job.record.*;
    source.arena = arena;
    const clean = try source.fresh();
    try record_enrich.enrichRecords(.{ .app = job.app, .arena = arena, .collections = job.collections, .request_info = info }, &.{clean}, &.{});

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeAll("{\"record\":");
    const fields = info.queryValue("fields") orelse "";
    var picked: ?json.Value = null;
    if (fields.len > 0) {
        picked = picker.pick(arena, try clean.publicExport(), fields, false) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.debug("failed to pick the fields \"{s}\" of a realtime message: {t}", .{ fields, err });
            break :blk null;
        };
    }
    if (picked) |value| try value.write(arena, writer) else try clean.writeJson(writer);
    try writer.print(",\"action\":\"{s}\"}}", .{job.action});
    return try Message.create(job.app.shared.gpa, subscription.name, out.written());
}

/// realtimeCanAccessRecord: the rule, and then the filter of the subscription.
fn canSee(app: App, arena: Allocator, collections: *const Collections, record: *const Record, info: *const RequestInfo, rule: ?Bytes) !bool {
    if (!try records.canAccessRecord(app, arena, record, info, rule)) return false;
    const filter = info.queryValue("filter") orelse return true;
    if (filter.len == 0) return true;
    if (!info.hasSuperuserAuth()) {
        for ([_]Bytes{ "filter", "sort" }) |name| {
            const value = info.queryValue(name) orelse continue;
            if (std.mem.find(u8, value, "@collection.") != null or std.mem.find(u8, value, "@request.") != null) return false;
        }
    }

    const collection = record.collection;
    var names: filters.Names = .{};
    var diagnostic: fexpr.Diagnostic = .{};
    const now: DateTime = .now(app.io());
    var resolver: RecordFieldResolver = .{
        .arena = arena,
        .collections = collections,
        .base_collection = collection,
        .request_info = info,
        .allow_hidden_fields = info.hasSuperuserAuth(),
        .names = &names,
        .now = now,
    };
    var select = try records.recordQuery(arena, collection);
    select.columns = &.{"(1)"};
    const id_column = try std.mem.concat(arena, u8, &.{ collection.name, ".id" });
    select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(id_column, record.id)}) };
    const built = try filters.buildExpr(filter, .{ .arena = arena, .resolver = resolver.fieldResolver(), .names = &names, .now = now, .diagnostic = &diagnostic });
    try select.andWhere(arena, built);
    try resolver.updateQuery(&select, &diagnostic);
    select.limit = 1;

    const compiled = try (try select.build(arena)).compile(arena);
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    return try statement.step();
}

// ---------------------------------------------------------------- what the app does

/// The record of a model, also of a custom one of a collection.
fn recordOf(app: App, arena: Allocator, model: events.Model) !?*const Record {
    switch (model) {
        .record => |record| return record,
        .collection => return null,
        .custom => {
            const collections = try app.collections();
            defer collections.release();
            const found = collections.find(model.tableName()) orelse return null;
            // The record borrows its collection, so that one is loaded into the arena too.
            const collection = try @import("../core/collections.zig").findByNameOrId(app, arena, found.id);
            return records.findRecordById(app, arena, collection, model.pk()) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
        },
    }
}

/// The app that the system hooks were bound for.
fn rootApp(ctx: ?*anyopaque) !App {
    // Only `bindEvents` supplies this pointer; the hooks live in what it points to.
    const shared: *App.Shared = @ptrCast(@alignCast(ctx orelse return error.MissingApp));
    return .{ .shared = shared };
}

fn collectionUpdate(_: ?*anyopaque, e: *events.CollectionEvent, chain: *events.CollectionHook.Chain) anyerror!void {
    if (!e.collection.isAuth()) return chain.next();
    const secret: ?Bytes = blk: {
        const collections = try e.app.collections();
        defer collections.release();
        const cached = collections.find(e.collection.id) orelse break :blk null;
        break :blk try e.arena.dupe(u8, cached.auth.auth_token.secret);
    };
    try chain.next();
    const old = secret orelse return;
    if (std.mem.eql(u8, old, e.collection.auth.auth_token.secret)) return;
    changeAuth(e.app, .{ .collection = e.collection.name }) catch |err|
        log.warn("failed to remove the clients of the changed auth collection {s}: {t}", .{ e.collection.name, err });
}

fn collectionDeleted(_: ?*anyopaque, e: *events.CollectionEvent, chain: *events.CollectionHook.Chain) anyerror!void {
    if (e.collection.isAuth()) changeAuth(e.app, .{ .collection = e.collection.name }) catch |err|
        log.warn("failed to remove the clients of the deleted auth collection {s}: {t}", .{ e.collection.name, err });
    try chain.next();
}

fn authUpdated(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    if (try recordOf(e.app, e.arena, e.model)) |record| if (record.collection.isAuth()) {
        changeAuth(e.app, .{ .updated = record }) catch |err|
            log.warn("failed to update the clients of the auth record {s}: {t}", .{ record.id, err });
    };
    try chain.next();
}

fn authDeleted(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    if (try isAuthModel(e.app, e.model)) changeAuth(e.app, .{ .deleted = .{ .collection = e.model.tableName(), .id = e.model.pk() } }) catch |err|
        log.warn("failed to remove the clients of the deleted auth record {s}: {t}", .{ e.model.pk(), err });
    try chain.next();
}

fn isAuthModel(app: App, model: events.Model) !bool {
    switch (model) {
        .record => |record| return record.collection.isAuth(),
        .collection => return false,
        .custom => {
            const collections = try app.collections();
            defer collections.release();
            const collection = collections.find(model.tableName()) orelse return false;
            return collection.isAuth();
        },
    }
}

fn changed(app: App, arena: Allocator, model: events.Model, action: Bytes) !void {
    if (app.shared.subscriptions.totalClients() == 0) return;
    const record = try recordOf(app, arena, model) orelse return;
    broadcast(app, app, action, record, null) catch |err|
        log.debug("failed to broadcast the {s} of record {s}: {t}", .{ action, record.id, err });
}

fn created(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    try changed(e.app, e.arena, e.model, "create");
    try chain.next();
}

fn updated(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    try changed(e.app, e.arena, e.model, "update");
    try chain.next();
}

/// Makes the messages of a delete while the record can still be read.
fn deleting(ctx: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    if (e.app.shared.subscriptions.totalClients() != 0) {
        if (try recordOf(e.app, e.arena, e.model)) |record| {
            broadcast(e.app, try rootApp(ctx), "delete", record, try dryKey(e.arena, e.model)) catch |err|
                log.debug("failed to prepare the broadcast of the delete of record {s}: {t}", .{ record.id, err });
        }
    }
    try chain.next();
}

fn deleted(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    flushPending(e.app, try dryKey(e.arena, e.model), true) catch |err|
        log.debug("failed to broadcast the delete of {s}: {t}", .{ e.model.pk(), err });
    try chain.next();
}

fn deleteFailed(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    flushPending(e.app, try dryKey(e.arena, e.model), false) catch |err|
        log.debug("failed to clean up after a delete that failed, {s}: {t}", .{ e.model.pk(), err });
    try chain.next();
}

/// Ends every connection, so that the server can stop.
fn terminate(_: ?*anyopaque, e: *events.TerminateEvent, chain: *events.TerminateHook.Chain) anyerror!void {
    const broker = &e.app.shared.subscriptions;
    const clients = try broker.clients(e.arena);
    defer @TypeOf(broker.*).release(clients);
    for (clients) |client| client.discard();
    try chain.next();
}

/// bindRealtimeEvents: the broadcasts and the changes of auth states. Binding again replaces.
pub fn bindEvents(app: App) !void {
    const all = app.hooks();
    const ctx: ?*anyopaque = app.shared;
    _ = try all.on_collection_update.bind(.{ .id = "pbRealtime", .priority = -99, .call = collectionUpdate });
    _ = try all.on_collection_after_delete_success.bind(.{ .id = "pbRealtime", .priority = -99, .call = collectionDeleted });
    _ = try all.on_model_after_update_success.bind(.{ .id = "pbRealtimeAuth", .priority = -99, .call = authUpdated });
    _ = try all.on_model_after_delete_success.bind(.{ .id = "pbRealtimeAuth", .priority = -99, .call = authDeleted });
    _ = try all.on_model_after_create_success.bind(.{ .id = "pbRealtime", .priority = -99, .call = created });
    _ = try all.on_model_after_update_success.bind(.{ .id = "pbRealtime", .priority = -99, .call = updated });
    // As late as possible.
    _ = try all.on_model_delete.bind(.{ .id = "pbRealtime", .priority = 99, .ctx = ctx, .call = deleting });
    _ = try all.on_model_after_delete_success.bind(.{ .id = "pbRealtime", .priority = -99, .call = deleted });
    _ = try all.on_model_after_delete_error.bind(.{ .id = "pbRealtime", .priority = -99, .call = deleteFailed });
    _ = try all.on_terminate.bind(.{ .id = "pbRealtime", .call = terminate });
}

fn keep(gpa: Allocator) !void {
    const client = try Client.create(gpa, std.testing.io);
    defer client.release();
    const message = try Message.create(gpa, "topic", "data");
    defer message.release();
    try Pending.add(client, "delete/a/b", message);
    try Pending.add(client, "delete/a/b", message);
}

test "the messages kept for a delete survive every failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, keep, .{});
}

test {
    _ = @import("realtime_test.zig");
}
