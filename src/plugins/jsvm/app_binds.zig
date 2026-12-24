// Partial port of: core/base.go (script settings, logger and filesystem factories)
const std = @import("std");
const Engine = @import("engine.zig");
const State = @import("bindings.zig").State;
const App = @import("../../core/App.zig");
const model = @import("../../core/settings_model.zig");
const log = @import("../../tools/logger.zig");
const net = @import("net_binds.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Bytes = []const u8;
const Logger = struct { handler: ?log.Handler };

pub const Classes = struct {
    settings: Engine.Class(model.Settings),
    logger: Engine.Class(Logger),
    cron: Engine.Class(Cron),
    job: Engine.Class(Job),
    mail: Engine.Class(Mail),
    /// The content of an attachment that a mail had before a script saw it.
    attachment: Engine.Class(std.Io.Reader),
};

pub fn bind(engine: *Engine) !Classes {
    const class = try engine.defineClass(Logger, "Logger");
    inline for (.{
        .{ "debug", debug }, .{ "info", info }, .{ "warn", warn },
        .{ "error", logError }, .{ "with", with }, .{ "withGroup", withGroup },
    }) |item| try engine.method(class, item[0], item[1]);
    const scheduler = try engine.defineClass(Cron, "Cron");
    inline for (.{
        .{ "add", add }, .{ "mustAdd", add }, .{ "remove", remove }, .{ "removeAll", removeAll },
        .{ "total", total }, .{ "jobs", jobs }, .{ "setInterval", setInterval }, .{ "setTimezone", setTimezone },
        .{ "start", start }, .{ "stop", stop }, .{ "hasStarted", hasStarted },
    }) |item| try engine.method(scheduler, item[0], item[1]);
    const client = try engine.defineClass(Mail, "MailClient");
    try engine.method(client, "send", send);
    const config = try engine.defineClass(model.Settings, "Settings");
    try engine.method(config, "toJSON", publicSettings);
    const job = try engine.defineClass(Job, "Job");
    inline for (.{ .{ "id", jobId }, .{ "expression", jobExpression }, .{ "run", jobRun }, .{ "toJSON", jobJson } }) |item| try engine.method(job, item[0], item[1]);
    return .{
        .settings = config,
        .job = job,
        .logger = class,
        .cron = scheduler,
        .mail = client,
        .attachment = try engine.defineClass(std.Io.Reader, "Reader"),
    };
}

pub fn filesystem(app: *App, call: *Call) !Value {
    const state = State.of(call.engine);
    return net.wrapStorage(&state.net, call, try @import("../../core/record_files.zig").newFilesystem(app.*, state.arena));
}

pub fn backups(app: *App, call: *Call) !Value {
    const state = State.of(call.engine);
    return net.wrapStorage(&state.net, call, try @import("../../core/backup.zig").newFilesystem(app.*, state.arena));
}

pub fn settings(app: *App, call: *Call) !Value {
    const arena = State.of(call.engine).arena;
    return wrapSettings(call.engine, arena, try @import("../../core/settings_query.zig").cloneCurrent(app.*, arena));
}

/// The script object of `source`, which must live in `arena`.
pub fn wrapSettings(engine: *Engine, arena: std.mem.Allocator, source: model.Settings) !Value {
    const config = try arena.create(model.Settings);
    config.* = source;
    const object = try engine.wrap(State.of(engine).classes.services.settings, config);
    errdefer engine.free(object);
    try fields(engine, object, config.*);
    return object;
}

/// Go's MarshalJSON: what the script holds now, without the secrets.
fn publicSettings(config: *model.Settings, call: *Call) !@import("../../tools/json.zig").Value {
    var copy = try config.clone(call.arena);
    try copy.read(call.arena, .{ .object = try call.engine.fieldsJson(call.arena, call.this, 0) });
    var out: std.Io.Writer.Allocating = .init(call.arena);
    try copy.write(call.arena, &out.writer);
    return @import("../../tools/json.zig").parse(call.arena, out.written(), .strict);
}

fn fields(engine: *Engine, object: Value, source: anytype) anyerror!void {
    inline for (@typeInfo(@TypeOf(source)).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "is_new")) {
            try engine.defineField(object, comptime model.jsonName(name), try fieldValue(engine, @field(source, name)));
        }
    }
}

fn fieldValue(engine: *Engine, source: anytype) anyerror!Value {
    const T = @TypeOf(source);
    if (T == Bytes) return engine.newString(source);
    if (T == bool) return .boolean(source);
    if (T == i64) return .integer(source);
    if (@typeInfo(T) == .@"struct") {
        const result = try engine.newObject();
        errdefer engine.free(result);
        try fields(engine, result, source);
        return result;
    }
    const result = try engine.newArray();
    errdefer engine.free(result);
    for (source, 0..) |item, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try engine.setIndex(result, index, try fieldValue(engine, item));
    }
    return result;
}

fn wrapLogger(call: *Call, handler: ?log.Handler) !Value {
    const state = State.of(call.engine);
    const target = try state.arena.create(Logger);
    target.* = .{ .handler = handler };
    return call.engine.wrap(state.classes.services.logger, target);
}

pub fn logger(app: *App, call: *Call) !Value {
    return wrapLogger(call, if (app.shared.logger) |writer| writer.handler() else null);
}

fn attributes(call: *Call, arena: std.mem.Allocator, args: []const Value) ![]const log.Attr {
    const attrs = try arena.alloc(log.Attr, args.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < args.len) : (i += 1) {
        const paired = args[i].isString() and i + 1 < args.len;
        const key = if (paired) try call.engine.string(arena, args[i]) else "!BADKEY";
        if (paired) i += 1;
        attrs[n] = .{ .key = key, .value = try call.engine.toJson(arena, args[i]) };
        n += 1;
    }
    return attrs[0..n];
}

fn with(target: *Logger, call: *Call, args: []const Value) !Value {
    const handler = if (target.handler) |*h| h else return wrapLogger(call, null);
    return wrapLogger(call, handler.withAttrs(try attributes(call, State.of(call.engine).arena, args)));
}

fn withGroup(target: *Logger, call: *Call, name: Bytes) !Value {
    const handler = if (target.handler) |*h| h else return wrapLogger(call, null);
    return wrapLogger(call, handler.withGroup(try State.of(call.engine).arena.dupe(u8, name)));
}

fn emit(target: *Logger, call: *Call, level: log.Level, message: Bytes, args: []const Value) !void {
    if (target.handler) |*h| try h.handle(level, message, try attributes(call, call.arena, args));
}

fn debug(target: *Logger, call: *Call, message: Bytes, args: []const Value) !void {
    try emit(target, call, .debug, message, args);
}

fn info(target: *Logger, call: *Call, message: Bytes, args: []const Value) !void {
    try emit(target, call, .info, message, args);
}

fn warn(target: *Logger, call: *Call, message: Bytes, args: []const Value) !void {
    try emit(target, call, .warn, message, args);
}

fn logError(target: *Logger, call: *Call, message: Bytes, args: []const Value) !void {
    try emit(target, call, .err, message, args);
}

const Cron = @import("../../tools/cron.zig").Cron;
const Job = @import("../../tools/cron.zig").Job;

pub fn cron(app: *App, call: *Call) !Value {
    return call.engine.wrap(State.of(call.engine).classes.services.cron, app.cron());
}

fn add(_: *Cron, call: *Call, id: Bytes, expression: Bytes, callback: Value) !void {
    const register = State.of(call.engine).cron_add orelse return error.NoPlugin;
    try register(call, id, expression, callback);
}

fn remove(c: *Cron, _: *Call, id: Bytes) void {
    c.remove(id);
}

fn removeAll(c: *Cron, _: *Call) void {
    c.removeAll();
}

fn total(c: *Cron, _: *Call) usize {
    return c.total();
}

fn jobs(c: *Cron, call: *Call) !Value {
    const list = try c.list(call.arena);
    defer for (list) |job| job.release();
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    for (list, 0..) |job, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        job.retain(); // for the script, until its handler ends
        const item = call.engine.wrapResource(State.of(call.engine).classes.services.job, job) catch |err| {
            job.release();
            return err;
        };
        try call.engine.setIndex(result, index, item);
    }
    return result;
}

fn jobId(job: *Job, _: *Call) Bytes {
    return job.id;
}

fn jobExpression(job: *Job, _: *Call) Bytes {
    return job.expression;
}

fn jobRun(job: *Job, _: *Call) void {
    job.run();
}

fn jobJson(job: *Job, call: *Call) !@import("../../tools/json.zig").Value {
    var out: std.Io.Writer.Allocating = .init(call.arena);
    try job.write(&out.writer);
    return @import("../../tools/json.zig").parse(call.arena, out.written(), .strict);
}

fn setInterval(c: *Cron, _: *Call, interval: i64) !void {
    if (interval <= 0) return error.InvalidInterval;
    try c.setInterval(interval);
}

fn setTimezone(c: *Cron, call: *Call, name: Bytes) !void {
    var owner = std.heap.ArenaAllocator.init(c.gpa);
    errdefer owner.deinit();
    const zone = try @import("library.zig").loadZone(owner.allocator(), State.of(call.engine).io, name) orelse return error.InvalidTimezone;
    c.replaceZone(zone, owner);
}

fn start(c: *Cron, _: *Call) !void {
    try c.start();
}

fn stop(c: *Cron, _: *Call) void {
    c.stop();
}

fn hasStarted(c: *Cron, _: *Call) bool {
    return c.hasStarted();
}

const mailer = @import("../../tools/mailer/mailer.zig");
const Mail = struct { app: App };

pub fn mailClient(app: *App, call: *Call) !Value {
    const state = State.of(call.engine);
    const client = try state.arena.create(Mail);
    client.* = .{ .app = app.* };
    return call.engine.wrap(state.classes.services.mail, client);
}

const Arena = std.mem.Allocator;

fn text(call: *Call, object: Value, name: Bytes) !Bytes {
    return textIn(call.engine, call.arena, object, name);
}

fn textIn(engine: *Engine, arena: Arena, object: Value, name: Bytes) !Bytes {
    const value = try engine.get(object, name);
    defer engine.free(value);
    return if (value.isNil()) "" else engine.string(arena, value);
}

fn address(engine: *Engine, arena: Arena, value: Value) !mailer.Address {
    if (value.isNil()) return .{ .address = "" };
    return .{ .name = try textIn(engine, arena, value, "name"), .address = try textIn(engine, arena, value, "address") };
}

fn addresses(engine: *Engine, arena: Arena, message: Value, name: Bytes) ![]const mailer.Address {
    const list = try engine.get(message, name);
    defer engine.free(list);
    if (list.isNil()) return &.{};
    const count = try engine.length(list);
    if (count > 1 << 22) return error.TooLarge;
    const result = try arena.alloc(mailer.Address, count);
    for (result, 0..) |*item, i| {
        const value = try engine.getIndex(list, @intCast(i)); // bounded by the u32 count
        defer engine.free(value);
        item.* = try address(engine, arena, value);
    }
    return result;
}

fn named(comptime T: type, call: *Call, arena: Arena, message: Value, name: Bytes) ![]const T {
    const engine = call.engine;
    const object = try engine.get(message, name);
    defer engine.free(object);
    if (object.isNil()) return &.{};
    const names = try engine.ownKeys(arena, object);
    const result = try arena.alloc(T, names.len);
    for (names, result) |key, *item| {
        if (T == mailer.Header) {
            item.* = .{ .name = key, .value = try textIn(engine, arena, object, key) };
        } else {
            const value = try engine.get(object, key);
            defer engine.free(value);
            // One that the mail already had, or a reader of `$filesystem` or `$os`.
            const reader = try engine.unwrap(State.of(engine).classes.services.attachment, value) orelse
                try net.readerOf(call, value) orelse return error.InvalidReader;
            item.* = .{ .name = key, .content = reader };
        }
    }
    return result;
}

/// The message of a script object, in `arena`. The readers of its attachments are those of the script.
pub fn readMessage(call: *Call, arena: Arena, value: Value) !mailer.Message {
    const engine = call.engine;
    const from = try engine.get(value, "from");
    defer engine.free(from);
    return .{
        .from = try address(engine, arena, from),
        .to = try addresses(engine, arena, value, "to"),
        .cc = try addresses(engine, arena, value, "cc"),
        .bcc = try addresses(engine, arena, value, "bcc"),
        .subject = try textIn(engine, arena, value, "subject"),
        .html = try textIn(engine, arena, value, "html"),
        .text = try textIn(engine, arena, value, "text"),
        .headers = try named(mailer.Header, call, arena, value, "headers"),
        .attachments = try named(mailer.Attachment, call, arena, value, "attachments"),
        .inline_attachments = try named(mailer.Attachment, call, arena, value, "inlineAttachments"),
    };
}

fn addressValue(engine: *Engine, source: mailer.Address) !Value {
    const result = try engine.newObject();
    errdefer engine.free(result);
    try engine.defineField(result, "name", try engine.newString(source.name));
    try engine.defineField(result, "address", try engine.newString(source.address));
    return result;
}

fn addressList(engine: *Engine, list: []const mailer.Address) !Value {
    const result = try engine.newArray();
    errdefer engine.free(result);
    for (list, 0..) |item, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try engine.setIndex(result, index, try addressValue(engine, item));
    }
    return result;
}

fn attachmentsValue(engine: *Engine, list: []const mailer.Attachment) !Value {
    const result = try engine.newObject();
    errdefer engine.free(result);
    for (list) |item| try engine.defineField(result, item.name, try engine.wrap(State.of(engine).classes.services.attachment, item.content));
    return result;
}

/// `message` as a script changes it: a plain object with the names of Go.
pub fn messageValue(engine: *Engine, message: mailer.Message) !Value {
    const result = try engine.newObject();
    errdefer engine.free(result);
    try engine.defineField(result, "from", try addressValue(engine, message.from));
    try engine.defineField(result, "to", try addressList(engine, message.to));
    try engine.defineField(result, "cc", try addressList(engine, message.cc));
    try engine.defineField(result, "bcc", try addressList(engine, message.bcc));
    try engine.defineField(result, "subject", try engine.newString(message.subject));
    try engine.defineField(result, "html", try engine.newString(message.html));
    try engine.defineField(result, "text", try engine.newString(message.text));
    const headers = try engine.newObject();
    {
        errdefer engine.free(headers);
        for (message.headers) |header| try engine.defineField(headers, header.name, try engine.newString(header.value));
    }
    try engine.defineField(result, "headers", headers);
    try engine.defineField(result, "attachments", try attachmentsValue(engine, message.attachments));
    try engine.defineField(result, "inlineAttachments", try attachmentsValue(engine, message.inline_attachments));
    return result;
}

fn send(client: *Mail, call: *Call, value: Value) !void {
    var message = try readMessage(call, call.arena, value);
    const delivery = @import("../../mails/send.zig");
    try delivery.message(client.app, call.arena, &message, delivery.background_timeout);
}

const bindings = @import("bindings.zig");
const query = @import("../../core/record_query.zig");
const expand = @import("../../core/record_query_expand.zig");
const collections = @import("../../core/collections.zig");
const Record = @import("../../core/Record.zig");
const RequestInfo = @import("../../core/request_info.zig");

pub fn unsafeWithoutHooks(app: *App, call: *Call) !Value {
    const state = State.of(call.engine);
    const copy = try state.arena.create(App);
    copy.* = try app.unsafeWithoutHooks(state.arena);
    return call.engine.wrap(state.classes.app, copy);
}

pub fn findAuthRecordByToken(app: *App, call: *Call, token: Bytes, types: []const Value) !Value {
    const state = State.of(call.engine);
    const allowed = try call.arena.alloc(Bytes, types.len);
    for (allowed, types) |*name, item| name.* = try call.engine.string(call.arena, item);
    const snapshot = try app.collections();
    defer snapshot.release();
    const now = std.Io.Timestamp.now(app.io(), .real).toSeconds();
    const record = query.findAuthRecordByToken(app.*, state.arena, snapshot, token, allowed, now) catch |err| {
        if (err != error.InvalidTokenType) return err;
        var claims: @import("../../tools/json.zig").Object = .empty;
        _ = try @import("../../tools/security/jwt.zig").parseUnverified(call.arena, token, now, &claims);
        const found = claims.get("type") orelse return err;
        if (found != .string) return err;
        const message = if (allowed.len == 0)
            try call.arena.print("unknown token type {s}", .{found.string})
        else
            try call.arena.print("invalid token type \"{s}\", expects \"{s}\"", .{ found.string, try std.mem.join(call.arena, ",", allowed) });
        return bindings.raise(call.engine, err, message, null);
    };
    // Script records can outlive the current cache generation.
    record.collection = try collections.findByNameOrId(app.*, state.arena, record.collection.id);
    return bindings.wrapRecord(call.engine, record);
}

fn pairs(call: *Call, source: Value, key: Bytes) ![]const RequestInfo.Pair {
    const object = try call.engine.get(source, key);
    defer call.engine.free(object);
    if (object.isNil()) return &.{};
    const names = try call.engine.ownKeys(call.arena, object);
    const result = try call.arena.alloc(RequestInfo.Pair, names.len);
    for (names, result) |name, *pair| pair.* = .{ .name = name, .value = try text(call, object, name) };
    return result;
}

pub fn canAccessRecord(app: *App, call: *Call, value: Value, source: Value, rule: Value) !bool {
    const class = State.of(call.engine).classes.record;
    const record = try call.engine.unwrap(class, value) orelse return error.InvalidRecord;
    var request: RequestInfo = .{};
    if (!source.isNil()) {
        const auth = try call.engine.get(source, "auth");
        defer call.engine.free(auth);
        request.auth = try call.engine.unwrap(class, auth);
        const body = try call.engine.get(source, "body");
        defer call.engine.free(body);
        const parsed = try call.engine.toJson(call.arena, body);
        if (parsed == .object) request.body = parsed.object;
        request.method = try text(call, source, "method");
        request.context = try text(call, source, "context");
        request.query = try pairs(call, source, "query");
        request.headers = try pairs(call, source, "headers");
    }
    return query.canAccessRecord(app.*, call.arena, record, &request, if (rule.isNil()) null else try call.engine.string(call.arena, rule));
}

fn readRecords(call: *Call, list: Value) ![]*Record {
    const class = State.of(call.engine).classes.record;
    const count = try call.engine.length(list);
    if (count > 1 << 22) return error.TooLarge;
    const records = try call.arena.alloc(*Record, count);
    for (records, 0..) |*record, i| {
        const value = try call.engine.getIndex(list, @intCast(i)); // i is below the u32 count
        defer call.engine.free(value);
        record.* = try call.engine.unwrap(class, value) orelse return error.InvalidRecord;
    }
    return records;
}

const Fetch = struct {
    app: App,
    call: *Call,
    callback: Value,

    fn run(ptr: *anyopaque, arena: std.mem.Allocator, relation: *const @import("../../core/field.zig").Relation, related: *const @import("../../core/Collection.zig"), ids: []const Bytes, _: *@import("../../tools/fexpr.zig").Diagnostic) anyerror![]*Record {
        const self: *Fetch = @ptrCast(@alignCast(ptr)); // run is paired with &fetch below
        const engine = self.call.engine;
        if (self.callback.isNil()) {
            const collection = try collections.findByNameOrId(self.app, arena, related.id);
            return query.findRecordsByIds(self.app, arena, collection, ids);
        }
        const object = try fieldValue(engine, relation.*);
        defer engine.free(object);
        const list = try engine.newArray();
        defer engine.free(list);
        for (ids, 0..) |id, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            try engine.setIndex(list, index, try engine.newString(id));
        }
        const result = try engine.call(self.callback, .undef, &.{ object, list });
        defer engine.free(result);
        return readRecords(self.call, result);
    }
};

fn expandList(app: *App, call: *Call, records: []const *Record, paths: Value, callback: Value) !Value {
    const arena = State.of(call.engine).arena;
    const snapshot = try app.collections();
    defer snapshot.release();
    var fetch: Fetch = .{ .app = app.*, .call = call, .callback = callback };
    const expander: expand.Expander = .{
        .arena = arena, .app = app.*, .collections = snapshot, .fetch = .{ .context = &fetch, .func = Fetch.run },
    };
    const names = try (try bindings.toStored(call.engine, arena, paths)).toStringSlice(arena);
    const failed = try expander.expandRecords(records, names);
    const result = try call.engine.newObject();
    errdefer call.engine.free(result);
    for (failed.keys(), failed.values()) |key, message| {
        try call.engine.defineField(result, key, try call.engine.newGoError(error.Expand, message));
    }
    return result;
}

pub fn expandRecord(app: *App, call: *Call, value: Value, paths: Value, callback: Value) !Value {
    const record = try call.engine.unwrap(State.of(call.engine).classes.record, value) orelse return error.InvalidRecord;
    return expandList(app, call, &.{record}, paths, callback);
}

pub fn expandRecords(app: *App, call: *Call, values: Value, paths: Value, callback: Value) !Value {
    return expandList(app, call, try readRecords(call, values), paths, callback);
}
