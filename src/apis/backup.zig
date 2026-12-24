// Partial port of: apis/backup.go, backup_create.go, backup_upload.go (missing: timeouts)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const ApiEvent = @import("ApiEvent.zig");
const App = @import("../core/App.zig");
const backup = @import("../core/backup.zig");
const backup_create = @import("../core/backup_create.zig");
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const validation = @import("../tools/validation/validation.zig");
const multipart = @import("../tools/router/multipart.zig");
const File = @import("../tools/filesystem/file.zig");
const Bytes = []const u8;
const busy = "Try again later - another backup/restore process has already been started";
const invalid = "An error occurred while validating the submitted data.";

pub fn bind(api: *Router) !void {
    const group = try api.group("/backups");
    const auth = @import("middlewares.zig").requireSuperuserAuth;
    try (try group.get("", list)).bind(auth);
    try (try group.post("", create)).bind(auth);
    const route = try group.post("/upload", upload);
    try route.bind(.{ .id = "pbBodyLimit", .priority = -990, .call = unlimited });
    try route.bind(auth);
    _ = try group.get("/{key}", download);
    try (try group.delete("/{key}", remove)).bind(auth);
    try (try group.post("/{key}/restore", restore)).bind(auth);
}

fn unlimited(e: *Event) Event.Error!void {
    try @import("middlewares/body_limit.zig").apply(e, 0);
}

fn open(a: *ApiEvent) Event.Error!Filesystem {
    return backup.newFilesystem(a.app, a.event.arena) catch |err|
        return a.event.internalServerError("Failed to load backups filesystem.", .{ .cause = err });
}

fn list(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var fs = backup.newFilesystem(a.app, e.arena) catch |err| return e.badRequestError("Failed to load backups filesystem.", .{ .cause = err });
    defer fs.close();
    const items = fs.list(e.arena, "") catch |err| return e.badRequestError(try e.arena.print("Failed to retrieve backup items. Raw error: \n{s}", .{@errorName(err)}), .none);
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try out.writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try out.writer.writeByte(',');
        const date: @import("../tools/types/DateTime.zig") = .{ .ns = item.mod_time };
        try out.writer.writeAll("{\"modified\":");
        date.write(&out.writer) catch return error.WriteFailed;
        try out.writer.writeAll(",\"key\":");
        try @import("../tools/json.zig").writeString(&out.writer, item.key);
        try out.writer.print(",\"size\":{d}}}", .{item.size});
    }
    try out.writer.writeByte(']');
    try @import("base.zig").respond(e, out.written());
}

fn fieldError(e: *Event, key: Bytes, problem: validation.Error) Event.Error {
    var errors: validation.Errors = .{};
    errors.field(e.arena, key, problem) catch return error.OutOfMemory;
    return e.badRequestError(invalid, .{ .fields = errors });
}

fn create(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    if (a.app.shared.active_backup.load(.acquire)) return e.badRequestError(busy, .none);
    var form: struct { name: Bytes = "" } = .{};
    e.bindInto(&form) catch |err| return e.badRequestError("An error occurred while loading the submitted data.", .{ .cause = err });
    const name = form.name;
    if (name.len != 0) {
        if (try validation.length(e.arena, name.len, 1, 150)) |problem| return fieldError(e, "name", problem);
        const format = validation.newError("validation_match_invalid", "must be in a valid format");
        if (name.len <= 4 or !std.mem.endsWith(u8, name, ".zip")) return fieldError(e, "name", format);
        for (name[0 .. name.len - 4]) |ch| switch (ch) {
            'a'...'z', '0'...'9', '_', '-' => {},
            else => return fieldError(e, "name", format),
        };
        var fs = try open(a);
        defer fs.close();
        if (fs.exists(name) catch true) return fieldError(e, "name", validation.newError("validation_backup_name_exists", "The backup file name is invalid or already exists."));
    }
    backup_create.createBackup(a.app, e.arena, name) catch |err| return e.badRequestError("Failed to create backup.", .{ .cause = err });
    e.noContent(204);
}

fn upload(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var fs = backup.newFilesystem(a.app, e.arena) catch |err| return e.badRequestError("", .{ .cause = err });
    defer fs.close();
    const missing = validation.required(true) orelse return error.Internal;
    const files = e.findUploadedFiles("file") catch return fieldError(e, "file", missing);
    if (files.len == 0) return fieldError(e, "file", missing);
    const file = files[0];
    const name = file.original_name;
    const mime = @import("../tools/filesystem/mimetype.zig");
    var head: [mime.read_limit]u8 = undefined;
    const n = try file.readAt(a.app.io(), 0, &head);
    if (!mime.detect(head[0..n]).is("application/zip")) return fieldError(e, "file", validation.newError("validation_invalid_mime_type",
        try e.arena.print("Failed to upload \"{s}\" due to unsupported file type.", .{name[0..@min(name.len, 300)]})));
    if (fs.exists(name) catch true) return fieldError(e, "file", validation.newError("validation_backup_name_exists", "Backup file with the specified name already exists."));
    store(a, fs, file, name) catch |err| return e.badRequestError("Failed to upload backup.", .{ .cause = err });
    e.noContent(204);
}

/// Through a temporary file, so that a backup on disk is never whole in memory.
fn store(a: *ApiEvent, fs: Filesystem, file: multipart.File, name: Bytes) !void {
    const arena = a.event.arena;
    const io = a.app.io();
    if (file.disk == null) return fs.upload(file.memory, name);

    const temp = try std.fs.path.join(arena, &.{ a.app.shared.data_dir, backup_create.temp_dir_name });
    try std.Io.Dir.cwd().createDirPath(io, temp);
    var suffix: [8]u8 = undefined;
    try @import("../tools/security/random.zig").randomString(io, &suffix, "abcdefghijklmnopqrstuvwxyz0123456789");
    const path = try std.fs.path.join(arena, &.{ temp, try arena.print("pb_upload_{s}", .{&suffix}) });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    {
        const target = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer target.close(io);
        var buffer: [32 * 1024]u8 = undefined;
        var offset: usize = 0;
        while (offset < file.size) {
            const len = try file.readAt(io, offset, &buffer);
            if (len == 0) return error.ReadFailed;
            try target.writeStreamingAll(io, buffer[0..len]);
            offset += len;
        }
    }
    var copy: File = .{ .name = name, .original_name = name, .size = @intCast(file.size), .source = .{ .path = path } };
    try fs.uploadFile(&copy, name);
}

fn download(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const denied = "Insufficient permissions to access the resource.";
    const record = @import("../core/record_query.zig").findAuthRecordByToken(a.app, e.arena, a.collections, try e.queryFirst("token"), &.{"file"}, std.Io.Timestamp.now(a.app.io(), .real).toSeconds()) catch |err|
        return e.forbiddenError(denied, .{ .cause = err });
    if (!std.mem.eql(u8, record.collection.name, "_superusers")) return e.forbiddenError(denied, .none);
    const ips = a.settings.value.superuser_ips;
    if (ips.len != 0 and !@import("middlewares/rate_limit.zig").excluded(try a.realIP(), ips)) return e.forbiddenError(denied, .none);
    var fs = try open(a);
    defer fs.close();
    const key = try e.pathValue("key");
    const name = if (std.mem.findScalarLast(u8, key, '/')) |i| key[i + 1 ..] else key;
    const head = std.mem.eql(u8, e.method, "HEAD");
    const result = fs.serve(e.arena, key, name, .{
        .head = head, .download = try e.queryFirst("download"), .range = e.requestHeader("Range"),
        .if_range = e.requestHeader("If-Range"), .if_match = e.requestHeader("If-Match"),
        .if_none_match = e.requestHeader("If-None-Match"), .if_modified_since = e.requestHeader("If-Modified-Since"),
        .if_unmodified_since = e.requestHeader("If-Unmodified-Since"),
    }) catch |err| return e.notFoundError("", .{ .cause = err });
    for (result.headers) |h| {
        if (!h.if_missing or e.responseHeader(h.name).len == 0) try e.header(h.name, h.value);
    }
    const code = std.math.cast(u10, result.status) orelse return error.Internal;
    if (result.message.len != 0) return e.blob(code, "text/plain", result.message);
    if (head or result.length == 0) return e.noContent(code);
    var reader = fs.reader(e.arena, key, try e.arena.alloc(u8, 32768)) catch return error.ReadFailed;
    defer reader.close();
    e.noContent(code);
    if (e.response != null) try e.flush();
    var out: std.Io.Writer.Allocating = .init(e.arena);
    Filesystem.writeBody(&reader, result, e.sink orelse &out.writer) catch return error.WriteFailed;
    if (e.sink == null) e.output = out.written();
}

fn remove(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    var fs = try open(a);
    defer fs.close();
    const key = try e.pathValue("key");
    if (backup_create.isActive(a.app, key)) return e.badRequestError("The backup is currently being used and cannot be deleted.", .none);
    fs.delete(key) catch |err| return e.badRequestError(try e.arena.print("Invalid or already deleted backup file. Raw error: \n{s}", .{@errorName(err)}), .none);
    e.noContent(204);
}

fn restore(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    if (a.app.shared.active_backup.load(.acquire)) return e.badRequestError(busy ++ ".", .none);
    var fs = try open(a);
    defer fs.close();
    const key = try e.pathValue("key");
    if (!(fs.exists(key) catch false)) return e.badRequestError("Missing or invalid backup file.", .none);
    const owned = try a.app.shared.gpa.dupe(u8, key);
    errdefer a.app.shared.gpa.free(owned);
    const tasks = a.background orelse return error.Internal;
    tasks.concurrent(a.app.io(), delayedRestore, .{ a.app, owned, a.logger }) catch return error.Internal;
    e.noContent(204);
}

fn delayedRestore(app: App, key: Bytes, logger: ?*@import("../core/log_printer.zig").LogWriter) void {
    defer app.shared.gpa.free(key);
    app.io().sleep(.fromMilliseconds(1000), .awake) catch return;
    var arena = std.heap.ArenaAllocator.init(app.shared.gpa);
    defer arena.deinit();
    @import("../core/backup_restore.zig").restoreBackup(app, arena.allocator(), key) catch |err| {
        if (logger) |sink| sink.log(.err, "Failed to restore backup", &.{
            .{ .key = "key", .value = .{ .string = key } },
            .{ .key = "error", .value = .{ .string = @errorName(err) } },
        });
    };
}
