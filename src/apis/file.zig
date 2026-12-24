// Partial port of: apis/file.go (missing: the answer of a token waits for no open transaction: no transaction
// surrounds a request), apis/middlewares_rate_limit.go (collectionPathRateLimit)
const std = @import("std");
const ApiEvent = @import("ApiEvent.zig");
const hooks = @import("request_hooks.zig");
const middlewares = @import("middlewares.zig");
const limiter = @import("middlewares/rate_limit.zig");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const Pattern = @import("../tools/router/Pattern.zig");
const Record = @import("../core/Record.zig");
const RequestInfo = @import("../core/request_info.zig");
const records = @import("../core/record_query.zig");
const record_files = @import("../core/record_files.zig");
const tokens = @import("../core/record_tokens.zig");
const view = @import("../core/view.zig");
const Field = @import("../core/field.zig").Field;
const Filesystem = @import("../tools/filesystem/Filesystem.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

const image_content_types = [_]Bytes{ "image/png", "image/jpg", "image/jpeg", "image/gif", "image/webp" };
const default_thumb_sizes = [_]Bytes{"100x100"};

/// bindFileApi.
pub fn bind(api: *Router) !void {
    const group = try api.group("/files");
    try (try group.post("/token", fileToken)).bind(middlewares.requireAuth(&.{}));
    try (try group.get("/{collection}/{recordId}/{filename}", download)).bind(collectionPathRateLimit("file"));
}

/// The rate limit of a route of one collection, named by its {collection}. It has the id of the global one and
/// so takes its place.
pub fn collectionPathRateLimit(comptime tag: Bytes) Router.Middleware {
    return .{
        .id = limiter.id,
        .priority = limiter.priority,
        .call = struct {
            fn check(e: *Event) Event.Error!void {
                const a = e.api orelse return error.Internal;
                const collection = a.collections.find(try e.pathValue("collection")) orelse
                    return e.notFoundError("Missing or invalid collection context.", .none);
                const settings = a.settings.value.rate_limits;
                if (!settings.enabled or a.hasSuperuserAuth()) return e.next();
                const ip = try a.realIP();
                if (ip.len == 0 or limiter.excluded(ip, settings.excluded_ips)) return e.next();
                const path = try Pattern.decode(e.arena, e.path);
                const labels = [_]Bytes{
                    try e.arena.print("{s}:{s}", .{ collection.name, tag }),
                    "*:" ++ tag,
                    try e.arena.print("{s} {s}", .{ e.method, path }),
                    path,
                };
                const source = settings.findRateLimitRule(&labels, &.{ "", if (a.auth == null) "@guest" else "@auth" }) orelse return e.next();
                // Each collection counts for itself.
                const key = try e.arena.print("{s}/{s}/{s}/{s}/{d}/{d}", .{ collection.id, tag, source.label, source.audience, source.max_requests, source.duration });
                const rule: limiter.Rule = .{
                    .label = source.label,
                    .slots = a.limits,
                    .seed = std.hash.Wyhash.hash(0, key),
                    .max_requests = std.math.cast(u32, source.max_requests) orelse return error.Internal,
                    .duration = std.math.cast(u32, source.duration) orelse return error.Internal,
                };
                const now = std.math.cast(u32, std.Io.Timestamp.now(a.app.io(), .real).toSeconds()) orelse return error.Internal;
                if (!rule.consume(ip, now)) return e.tooManyRequestsError("", .none);
                try e.next();
            }
        }.check,
    };
}

fn fileToken(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const auth = a.auth orelse return e.unauthorizedError("Missing auth context.", .none);
    const token = tokens.newFileToken(auth, std.Io.Timestamp.now(a.app.io(), .real).nanoseconds) catch |err|
        return e.internalServerError("Failed to generate file token", .{ .cause = err });
    var request: hooks.FileToken = .{ .api = a, .record = auth, .token = token };
    try hooks.trigger("on_file_token_request", &request, &.{ auth.collection.id, auth.collection.name }, sendToken);
}

fn sendToken(request: *hooks.FileToken) Event.Error!void {
    const e = request.api.event;
    var response: json.Object = .empty;
    try response.put(e.arena, "token", .{ .string = request.token });
    try e.json(200, .{ .object = response });
}

/// FindFileFieldByFile: the file field of the record that has the file.
fn fileFieldOf(record: *Record, filename: Bytes) !?*const Field {
    for (record.collection.fields.items()) |*field| {
        if (field.* != .file) continue;
        for (try record.getStringSlice(field.name())) |name| {
            if (std.mem.eql(u8, name, filename)) return field;
        }
    }
    return null;
}

/// Whether the file token of the query may see the record of a protected file.
fn canSee(a: *ApiEvent, record: *Record) Event.Error!void {
    const e = a.event;
    const original = try a.requestInfo();
    const now = std.Io.Timestamp.now(a.app.io(), .real).toSeconds();
    var auth: ?*Record = records.findAuthRecordByToken(a.app, e.arena, a.collections, try e.queryFirst("token"), &.{"file"}, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    // File tokens live shortly, but a superuser is checked here too.
    const allowed = a.settings.value.superuser_ips;
    var info: RequestInfo = original.*;
    info.context = RequestInfo.context_protected_file;
    info.auth = auth;
    if (info.hasSuperuserAuth() and allowed.len > 0 and !limiter.excluded(try a.realIP(), allowed)) auth = null;
    info.auth = auth;
    const ok = records.canAccessRecord(a.app, e.arena, record, &info, record.collection.view_rule) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    if (!ok) return e.notFoundError("", .{ .text = "insufficient permissions to access the file resource" });
}

fn listed(list: []const Bytes, value: Bytes) bool {
    for (list) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn download(e: *Event) Event.Error!void {
    const a = e.api orelse return error.Internal;
    const collection = a.collections.find(try e.pathValue("collection")) orelse return e.notFoundError("", .none);
    const record_id = try e.pathValue("recordId");
    if (record_id.len == 0) return e.notFoundError("", .none);
    const record = records.findRecordById(a.app, e.arena, collection, record_id) catch |err| return e.notFoundError("", .{ .cause = err });
    const filename = try e.pathValue("filename");
    const field = (fileFieldOf(record, filename) catch return error.OutOfMemory) orelse return e.notFoundError("", .none);
    if (field.file.protected) try canSee(a, record);

    var base = record_files.basePath(e.arena, record) catch return error.OutOfMemory;
    if (collection.isView()) {
        // The files are those of the record that the view shows.
        var failure: @import("../core/events.zig").Failure = .{};
        const owner = view.findRecordByViewFile(a.app, e.arena, collection.id, field.name(), filename, &failure) catch |err|
            return e.notFoundError("", .{ .cause = err });
        base = record_files.basePath(e.arena, owner) catch return error.OutOfMemory;
    }
    var storage = record_files.newFilesystem(a.app, e.arena) catch |err|
        return e.internalServerError("Filesystem initialization failure.", .{ .cause = err });
    defer storage.close();

    const original = try std.mem.concat(e.arena, u8, &.{ base, "/", filename });
    var request: hooks.FileDownload = .{ .api = a, .collection = collection, .record = record, .field = field, .served_path = original, .served_name = filename, .storage = &storage };

    const size = try e.queryFirst("thumb");
    if (size.len != 0 and (listed(&default_thumb_sizes, size) or listed(field.file.thumbs, size))) {
        const attributes = storage.attributes(e.arena, original) catch |err| return e.notFoundError("", .{ .cause = err });
        if (listed(&image_content_types, attributes.content_type)) {
            request.served_name = try e.arena.print("{s}_{s}", .{ size, filename });
            request.served_path = try e.arena.print("{s}/thumbs_{s}/{s}", .{ base, filename, request.served_name });
            if (!(storage.exists(request.served_path) catch false)) {
                createThumb(a, &storage, original, request.served_path, size) catch |err| {
                    if (a.logger) |logger| logger.log(.warn, try e.arena.print("Fallback to original - failed to create thumb {s}", .{request.served_name}), &.{
                        .{ .key = "error", .value = .{ .string = @errorName(err) } },
                        .{ .key = "original", .value = .{ .string = original } },
                        .{ .key = "thumb", .value = .{ .string = request.served_path } },
                    });
                    request.thumb_error = err;
                    request.served_name = filename;
                    request.served_path = original;
                };
            }
        }
    }
    if (size.len != 0 and request.thumb_error == null and std.mem.eql(u8, request.served_path, original)) {
        // "the thumb size or the original file format are not supported"
        request.thumb_error = error.UnsupportedThumb;
    }

    // An uploaded file may be embedded; a hook can set the header again.
    e.removeHeader("X-Frame-Options");
    try hooks.trigger("on_file_download_request", &request, &.{ collection.id, collection.name }, serveFile);
}

const Thumbing = struct {
    storage: *const Filesystem,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    original: Bytes,
    thumb: Bytes,
    size: Bytes,
    max_pixels: u64,

    fn make(t: *const Thumbing) anyerror!void {
        try t.storage.createThumb(t.arena, t.gpa, t.original, t.thumb, t.size, t.max_pixels);
    }
};

fn createThumb(a: *ApiEvent, storage: *const Filesystem, original: Bytes, thumb: Bytes, size: Bytes) !void {
    const shared = a.app.shared;
    const work: Thumbing = .{
        .storage = storage,
        .arena = a.event.arena,
        .gpa = shared.gpa,
        .original = original,
        .thumb = thumb,
        .size = size,
        .max_pixels = shared.thumbs.max_pixels,
    };
    try shared.thumbs.run(a.app.io(), shared.gpa, thumb, &work, Thumbing.make);
}

fn serveFile(request: *hooks.FileDownload) Event.Error!void {
    const e = request.api.event;
    send(request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.notFoundError("", .{ .cause = err }),
    };
}

/// fsys.Serve of the chosen file.
fn send(request: *hooks.FileDownload) !void {
    try serveStorage(request.api.event, request.storage, request.served_path, request.served_name);
}

pub fn serveStorage(e: *Event, storage: *const Filesystem, path: Bytes, name: Bytes) !void {
    const head = std.mem.eql(u8, e.method, "HEAD");
    const response = try storage.serve(e.arena, path, name, .{
        .head = head,
        .download = try e.queryFirst("download"),
        .range = e.requestHeader("Range"),
        .if_range = e.requestHeader("If-Range"),
        .if_match = e.requestHeader("If-Match"),
        .if_none_match = e.requestHeader("If-None-Match"),
        .if_modified_since = e.requestHeader("If-Modified-Since"),
        .if_unmodified_since = e.requestHeader("If-Unmodified-Since"),
    });
    // Before the headers go: a file that can not be read is still a 404.
    var buffer: [16 * 1024]u8 = undefined;
    var file = try storage.reader(e.arena, path, &buffer);
    defer file.close();
    for (response.headers) |header| {
        if (header.if_missing and e.responseHeader(header.name).len != 0) continue;
        try e.header(header.name, header.value);
    }
    e.noContent(@intCast(response.status)); // 200 to 416
    // Sends the headers, so that a long body is not kept in memory.
    try e.flush();
    if (head) return;
    if (e.sink) |sink| return Filesystem.writeBody(&file, response, sink);
    // Without a connection, as in tests, the answer is collected.
    var out: std.Io.Writer.Allocating = .init(e.arena);
    try Filesystem.writeBody(&file, response, &out.writer);
    try e.write(out.written());
}

test {
    _ = @import("file_test.zig");
}
