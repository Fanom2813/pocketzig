// Ported from: apis/collection.go
const hooks = @import("request_hooks.zig");
const std = @import("std");
const Router = @import("../tools/router/Router.zig");
const Event = @import("../tools/router/Event.zig");
const Collection = @import("../core/Collection.zig");
const base = @import("base.zig");
const db = @import("../core/db.zig");
const Failure = @import("../core/events.zig").Failure;
const Bytes = []const u8;

pub fn bind(api: *Router) !void {
    const group = try api.group("/collections");
    try group.bind(@import("middlewares.zig").requireSuperuserAuth);
    _ = try group.get("", list);
    _ = try group.post("", save);
    _ = try group.get("/{collection}", view);
    _ = try group.patch("/{collection}", save);
    _ = try group.delete("/{collection}", remove);
    _ = try group.delete("/{collection}/truncate", truncate);
    _ = try group.put("/import", @import("collection_import.zig").apply);
    _ = try group.get("/meta/scaffolds", scaffolds);
    _ = try group.get("/meta/oauth2-providers", providers);
    _ = try group.post("/meta/dry-run-view", dryRun);
}

const Reader = struct {
    snapshot: *const @import("../core/collections.zig").Snapshot,
    pub fn read(r: Reader, arena: std.mem.Allocator, rows: anytype) !Bytes {
        const id = try rows.read(Bytes, arena);
        const c = r.snapshot.find(id) orelse return error.MissingCollection;
        return encode(arena, c);
    }
};

fn list(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    try base.adminList(e, &.{ "id", "created", "updated", "name", "system", "type" }, .{
        // No index has "options", so the rows come in the order of the table, as with the `*` of Go.
        .columns = &.{ "id", "options" }, .from = &.{"_collections"},
    }, false, Reader{ .snapshot = a.collections });
}

fn find(e: *Event) Event.Error!*const Collection {
    const a = e.api orelse return error.Internal;
    return a.collections.find(try e.pathValue("collection")) orelse e.notFoundError("", .none);
}

fn encode(arena: std.mem.Allocator, c: *const Collection) Event.Error!Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    c.writeJson(arena, &out.writer) catch return error.WriteFailed;
    return out.written();
}

fn view(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const c = try e.arena.create(Collection);
    c.* = (try find(e)).clone(e.arena) catch return error.Internal;
    var request: hooks.Schema = .{ .api = a, .collection = c };
    try hooks.trigger("on_collection_view_request", &request, &.{ c.id, c.name }, finishView);
}

fn finishView(request: *hooks.Schema) Event.Error!void {
    const e = request.api.event;
    try base.respond(e, try encode(e.arena, request.collection));
}

fn save(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const creating = std.mem.eql(u8, e.method, "POST");
    const c = try e.arena.create(Collection);
    c.* = if (creating) .{} else (try find(e)).clone(e.arena) catch return error.Internal;
    const invalid = "Failed to load the submitted data due to invalid formatting.";
    const body = e.bindBody() catch |err| return e.badRequestError(if (creating) "Failed to load the collection type data due to invalid formatting." else invalid, .{ .cause = err });
    c.fromJson(e.arena, a.app.io(), body) catch |err| return e.badRequestError(invalid, .{ .cause = err });
    var request: hooks.Schema = .{ .api = a, .collection = c };
    if (creating) return hooks.trigger("on_collection_create_request", &request, &.{ c.id, c.name }, finishSave);
    try hooks.trigger("on_collection_update_request", &request, &.{ c.id, c.name }, finishSave);
}

fn finishSave(request: *hooks.Schema) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const c = request.collection;
    const creating = std.mem.eql(u8, e.method, "POST");
    var failure: Failure = .{};
    db.save(a.app, e.arena, .{ .collection = c }, &failure) catch |err| {
        const msg = if (creating) "Failed to create collection." else "Failed to update collection.";
        if (failure.errors.filter() != null) return e.badRequestError(msg, .{ .fields = failure.errors });
        return e.badRequestError(try e.arena.print("{s} Raw error: \n{s}", .{ msg, if (failure.message.len == 0) @errorName(err) else failure.message }), .none);
    };
    try base.respond(e, try encode(e.arena, c));
}

fn remove(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const c = try e.arena.create(Collection);
    c.* = (try find(e)).clone(e.arena) catch return error.Internal;
    var request: hooks.Schema = .{ .api = a, .collection = c };
    try hooks.trigger("on_collection_delete_request", &request, &.{ c.id, c.name }, finishRemove);
}

fn finishRemove(request: *hooks.Schema) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const c = request.collection;
    var failure: Failure = .{};
    db.delete(a.app, e.arena, .{ .collection = c }, &failure) catch |err|
        return e.badRequestError(deleteMessage(a, c), .{ .cause = err });
    try @import("base.zig").noContent(e);
}

/// Go names the collections that still refer to the one that could not be deleted.
fn deleteMessage(a: *@import("ApiEvent.zig"), c: *const Collection) Bytes {
    const message = "Failed to delete collection";
    const arena = a.event.arena;
    const references = @import("../core/collections.zig").findReferences(arena, a.collections.all, c.id, &.{c.id}) catch return message;
    if (references.len == 0) return message;
    const names = arena.alloc(Bytes, references.len) catch return message;
    for (names, references) |*name, reference| name.* = reference.collection.name;
    const joined = std.mem.join(arena, ", ", names) catch return message;
    return arena.print("{s} probably due to existing reference in {s}", .{ message, joined }) catch message;
}

fn truncate(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const c = try find(e);
    if (c.isView()) return e.badRequestError("View collections cannot be truncated since they don't store their own records.", .none);
    var failure: Failure = .{};
    @import("../core/collection_model.zig").truncate(a.app, e.arena, c, &failure) catch |err|
        return e.badRequestError("Failed to truncate collection (most likely due to required cascade delete record references).", .{ .cause = err });
    try @import("base.zig").noContent(e);
}

fn scaffolds(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const id = try e.arena.alloc(u8, 10);
    @import("../tools/security/random.zig").randomString(a.app.io(), id, db.default_id_alphabet) catch return error.Internal;
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try out.writer.writeByte('{');
    for ([_]Bytes{ "auth", "base", "view" }, 0..) |kind, i| {
        var c = Collection.init(e.arena, a.app.io(), kind, "", id) catch return error.Internal;
        c.id = "";
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.print("\"{s}\":", .{kind});
        try out.writer.writeAll(try encode(e.arena, &c));
    }
    try out.writer.writeByte('}');
    try base.respond(e, out.written());
}

fn dryRun(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    if (!a.hasSuperuserAuth()) return e.forbiddenError("", .none);
    const sql = try @import("sql.zig").queryText(e);
    var failure: Failure = .{};
    const result = @import("../core/view.zig").dryRunView(a.app, e.arena, sql, 10, &failure) catch |err|
        return e.badRequestError(try e.arena.print("Invalid view query. Raw error: \n{s}", .{if (failure.message.len == 0) @errorName(err) else failure.message}), .none);
    var out: std.Io.Writer.Allocating = .init(e.arena);
    const w = &out.writer;
    try w.writeAll("{\"fields\":");
    result.fields.write(e.arena, w) catch return error.WriteFailed;
    try w.writeAll(",\"sample\":[");
    for (result.sample, 0..) |record, i| {
        if (i != 0) try w.writeByte(',');
        record.writeJson(w) catch return error.WriteFailed;
    }
    try w.writeAll("]}");
    try base.respond(e, out.written());
}

fn providers(e: *Event) Event.Error!void {
    const json = @import("../tools/json.zig");
    const catalog = @import("../tools/auth/providers.zig");
    const items = try e.arena.alloc(json.Value, catalog.all.len);
    for (items, &catalog.all) |*item, *provider| {
        var obj: json.Object = .empty;
        try obj.put(e.arena, "name", .{ .string = provider.name });
        try obj.put(e.arena, "displayName", .{ .string = provider.display_name });
        try obj.put(e.arena, "logo", .{ .string = provider.logo });
        item.* = .{ .object = obj };
    }
    try e.json(200, .{ .array = items });
}
