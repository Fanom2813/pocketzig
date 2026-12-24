// Partial port of: apis/logs.go (missing: vacuum warning)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const base = @import("base.zig");
const middleware = @import("middlewares.zig");
const logs = @import("../core/log_query.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;
const fields = [_]Bytes{ "id", "created", "level", "message", "data", "^data\\.[\\w\\.\\:]*\\w+$" };

pub fn bind(api: *Router) !void {
    const group = try api.group("/logs");
    try group.bind(middleware.requireSuperuserAuth);
    try group.bind(middleware.skipSuccessActivityLog);
    _ = try group.get("", list);
    _ = try group.delete("", truncate);
    _ = try group.get("/stats", stats);
    _ = try group.get("/{id}", view);
}

fn encode(arena: std.mem.Allocator, log: *const @import("../core/log_model.zig").Log) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    // The order of Go's struct; the keys of the map are sorted.
    try w.writeAll("{\"id\":");
    try json.writeString(w, log.id);
    try w.writeAll(",\"created\":");
    try log.created.write(w);
    try w.writeAll(",\"data\":");
    try log.data.writeOrdered(arena, w, true);
    try w.writeAll(",\"message\":");
    try json.writeString(w, log.message);
    try w.print(",\"level\":{d}}}", .{log.level});
    return out.written();
}

const Reader = struct {
    pub fn read(_: Reader, arena: std.mem.Allocator, rows: anytype) !Bytes {
        const row = try rows.read(struct { id: Bytes, created: Bytes, level: i64, message: Bytes, data: ?Bytes }, arena);
        const raw = row.data orelse "";
        return encode(arena, &.{
            .id = row.id, .created = .parse(row.created), .message = row.message, .level = row.level,
            .data = if (raw.len == 0) .{ .object = .empty } else try json.parse(arena, raw, .strict),
        });
    }
};

fn list(e: *Event) Event.Error!void {
    try base.adminList(e, &fields, .{ .columns = fields[0..5], .from = &.{"_logs"} }, true, Reader{});
}

fn view(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const entry = logs.findById(a.app, e.arena, try e.pathValue("id")) catch |err| return e.notFoundError("", .{ .cause = err });
    try base.respond(e, encode(e.arena, entry) catch return error.WriteFailed);
}

fn stats(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var resolver: @import("../tools/search/simple_field_resolver.zig").SimpleFieldResolver = .{ .allowed_fields = &fields };
    var diagnostic: @import("../tools/fexpr.zig").Diagnostic = .{};
    const filters = @import("../tools/search/filter.zig");
    var names: filters.Names = .{};
    const raw = try e.queryFirst("filter");
    const where = if (raw.len == 0) null else filters.buildExpr(raw, .{
        .arena = e.arena, .resolver = resolver.fieldResolver(), .names = &names, .now = .now(a.app.io()), .diagnostic = &diagnostic,
    }) catch |err| return e.badRequestError("Invalid filter format.", .{ .cause = err });
    const items = logs.stats(a.app, e.arena, where) catch |err| return e.badRequestError("Failed to generate logs stats.", .{ .cause = err });
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try out.writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try out.writer.writeByte(',');
        item.write(&out.writer) catch return error.WriteFailed;
    }
    try out.writer.writeByte(']');
    try base.respond(e, out.written());
}

fn truncate(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    a.app.auxExec("DELETE FROM _logs", &.{}, null) catch |err| return e.internalServerError("Failed to truncate all logs.", .{ .cause = err });
    a.app.auxExec("VACUUM", &.{}, null) catch |err| {
        if (a.logger) |logger| logger.log(.warn, @errorName(err), &.{});
    };
    e.noContent(204);
}
