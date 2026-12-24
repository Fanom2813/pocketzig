// Partial port of: apis/sql.go (missing: whole-script deadline, driver-specific date conversions)
const std = @import("std");
const App = @import("../core/App.zig");
const Router = @import("../tools/router/Router.zig");
const Event = @import("../tools/router/Event.zig");
const validation = @import("../tools/validation/validation.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

pub fn bind(api: *Router) !void {
    const group = try api.group("/sql");
    try group.bind(@import("middlewares.zig").requireSuperuserAuth);
    _ = try group.post("", run);
}

pub fn queryText(e: *Event) Event.Error!Bytes {
    var form: struct { query: Bytes = "" } = .{};
    e.bindInto(&form) catch |err| return e.badRequestError("An error occurred while loading the submitted data.", .{ .cause = err });
    var errors: validation.Errors = .{};
    try errors.field(e.arena, "query", validation.required(form.query.len == 0) orelse try validation.length(e.arena, form.query.len, 0, 5000));
    if (errors.filter() != null) return e.badRequestError("An error occurred while validating the submitted data.", .{ .fields = errors });
    return form.query;
}

const Query = struct {
    sql: Bytes,
    arena: std.mem.Allocator,
    message: Bytes = "",
    affected: i64 = 0,

    fn write(q: *Query, tx: App) anyerror!void {
        var lease = try tx.reader();
        defer lease.release();
        const conn = lease.connection;
        const previous = conn.timeout;
        conn.timeout = .fromSeconds(180);
        defer conn.timeout = previous;
        conn.exec(q.sql, &.{}) catch |err| {
            q.message = try q.arena.dupe(u8, conn.errorMessage());
            return err;
        };
        q.affected = conn.changes();
    }

    fn execute(q: *Query, app: App, w: *std.Io.Writer) !void {
        for ([_]Bytes{ "INSERT", "CREATE", "UPDATE", "DELETE", "DROP", "DETACH", "ALTER", "REPLACE" }) |prefix| {
            if (!std.ascii.startsWithIgnoreCase(q.sql, prefix)) continue;
            try app.runInTransaction(q, write);
            return w.writeAll("\"columns\":[],\"rows\":[]");
        }
        var lease = try app.reader();
        defer lease.release();
        const conn = lease.connection;
        const previous = conn.timeout;
        conn.timeout = .fromSeconds(180);
        defer conn.timeout = previous;
        errdefer q.message = q.arena.dupe(u8, conn.errorMessage()) catch "";
        // As Go's driver: every statement runs, and the rows of the last one are the answer.
        const stmt = try conn.prepare(try conn.lastStatement(q.sql));
        defer stmt.finish();
        // Before the first step a cached statement still has the columns of the schema it was prepared with.
        var more = try stmt.step();
        try w.writeAll("\"columns\":[");
        for (0..stmt.columnCount()) |i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try json.writeString(w, stmt.columnName(i));
            try w.writeAll(",\"type\":");
            try json.writeString(w, try std.ascii.allocUpperString(q.arena, stmt.declaredType(i) orelse ""));
            try w.writeAll(",\"nullable\":true}");
        }
        try w.writeAll("],\"rows\":[");
        var count: usize = 0;
        while (count < 1000 and more) : (count += 1) {
            if (count != 0) try w.writeByte(',');
            try w.writeByte('[');
            for (0..stmt.columnCount()) |i| {
                if (i != 0) try w.writeByte(',');
                switch (stmt.column(i)) {
                    .null => try w.writeAll("null"),
                    .text, .blob => |text| try json.writeString(w, text),
                    else => |value| try json.writeString(w, try @import("../db/query_run.zig").convert(Bytes, q.arena, value)),
                }
            }
            try w.writeByte(']');
            // Go's loop reads no row past the last one that it answers.
            if (count + 1 < 1000) more = try stmt.step();
        }
        try w.writeByte(']');
    }
};

fn run(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    if (!a.hasSuperuserAuth()) return e.forbiddenError("", .none);
    const sql = std.mem.trim(u8, try queryText(e), " \t\r\n");
    if (sql.len == 0) return e.badRequestError("Failed to execute query. Raw error:\nempty query", .none);
    var q: Query = .{ .arena = e.arena, .sql = sql };
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try out.writer.writeByte('{');
    const start = std.Io.Timestamp.now(a.app.io(), .awake);
    q.execute(a.app, &out.writer) catch |err|
        return e.badRequestError(try e.arena.print("Failed to execute query. Raw error:\n{s}", .{if (q.message.len == 0) @errorName(err) else q.message}), .none);
    const elapsed = start.durationTo(std.Io.Timestamp.now(a.app.io(), .awake)).toMilliseconds();
    try out.writer.print(",\"execTime\":{d},\"affectedRows\":{d}}}", .{ elapsed, q.affected });
    try @import("base.zig").respond(e, out.written());
}
