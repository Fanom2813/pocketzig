// Ported from: apis/cron.go
const std = @import("std");
const Job = @import("../tools/cron.zig").Job;
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");

pub fn bind(api: *Router) !void {
    const group = try api.group("/crons");
    try group.bind(@import("middlewares.zig").requireSuperuserAuth);
    _ = try group.get("", list);
    _ = try group.post("/{id}", run);
}

fn earlier(_: void, left: *Job, right: *Job) bool {
    if (std.mem.startsWith(u8, left.id, "__pb")) return false;
    return std.mem.startsWith(u8, right.id, "__pb") or std.mem.lessThan(u8, left.id, right.id);
}

fn list(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const jobs = try a.app.cron().list(e.arena);
    defer for (jobs) |job| job.release();
    std.mem.sort(*Job, jobs, {}, earlier);
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try out.writer.writeByte('[');
    for (jobs, 0..) |job, i| {
        if (i != 0) try out.writer.writeByte(',');
        job.write(&out.writer) catch return error.WriteFailed;
    }
    try out.writer.writeByte(']');
    try @import("base.zig").respond(e, out.written());
}

fn execute(job: *Job) void {
    defer job.release();
    job.run();
}

fn run(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const id = try e.pathValue("id");
    const cron = a.app.cron();
    const jobs = try cron.list(e.arena);
    defer for (jobs) |job| job.release();
    for (jobs) |job| {
        if (!std.mem.eql(u8, id, job.id)) continue;
        job.retain();
        cron.running.concurrent(cron.io, execute, .{job}) catch cron.running.async(cron.io, execute, .{job});
        return e.noContent(204);
    }
    return e.notFoundError("Missing or invalid cron job", .none);
}
