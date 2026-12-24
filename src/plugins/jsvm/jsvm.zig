// Partial port of: plugins/jsvm/jsvm.go (missing: non-Linux hooks watching, OnInit)
// Partial port of: plugins/jsvm/binds.go (hooksBinds, cronBinds; routerBinds in http_binds.zig)
//! The hooks of `pb_hooks`: the files run once in a loader engine, which keeps each handler as its source text.
//! A hook runs the handler in an engine of the pool.
const std = @import("std");
pub const http_binds = @import("http_binds.zig");
pub const migrations = @import("migrations.zig");
const Engine = @import("engine.zig");
const pool_module = @import("Pool.zig");
const bindings = @import("bindings.zig");
const mail_binds = @import("mail_binds.zig");
const mailer = @import("../../tools/mailer/mailer.zig");
const templates = @import("template_binds.zig");
const cron = @import("../../tools/cron.zig");
const Modules = @import("modules.zig").Modules;
const events = @import("../../core/events.zig");
const App = @import("../../core/App.zig");
const Record = @import("../../core/Record.zig");
const Collection = @import("../../core/Collection.zig");
const RequestInfo = @import("../../core/request_info.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// For test/stress/js.zig, which the root of the package gives no other way to these.
pub const record_enrich = @import("../../apis/record_enrich.zig");
/// The native stack below the caller on a fiber; null on a thread without fibers.
pub const stackLeft = Engine.stackLeft;

const log = std.log.scoped(.jsvm);

/// The hooks of Go's `core.App`, which scripts register as `onRecordCreate` and so on. OnServe is left out, as
/// in Go. A hook binds when `events.Hooks` has it under its name in snake case.
pub const hook_names = [_][:0]const u8{
    "onBootstrap",                         "onBootstrapClear",                   "onTerminate",
    "onBackupCreate",                      "onBackupRestore",                    "onModelValidate",
    "onModelCreate",                       "onModelCreateExecute",               "onModelAfterCreateSuccess",
    "onModelAfterCreateError",             "onModelUpdate",                      "onModelUpdateExecute",
    "onModelAfterUpdateSuccess",           "onModelAfterUpdateError",            "onModelDelete",
    "onModelDeleteExecute",                "onModelAfterDeleteSuccess",          "onModelAfterDeleteError",
    "onRecordEnrich",                      "onRecordValidate",                   "onRecordCreate",
    "onRecordCreateExecute",               "onRecordAfterCreateSuccess",         "onRecordAfterCreateError",
    "onRecordUpdate",                      "onRecordUpdateExecute",              "onRecordAfterUpdateSuccess",
    "onRecordAfterUpdateError",            "onRecordDelete",                     "onRecordDeleteExecute",
    "onRecordAfterDeleteSuccess",          "onRecordAfterDeleteError",           "onCollectionValidate",
    "onCollectionCreate",                  "onCollectionCreateExecute",          "onCollectionAfterCreateSuccess",
    "onCollectionAfterCreateError",        "onCollectionUpdate",                 "onCollectionUpdateExecute",
    "onCollectionAfterUpdateSuccess",      "onCollectionAfterUpdateError",       "onCollectionDelete",
    "onCollectionDeleteExecute",           "onCollectionAfterDeleteSuccess",     "onCollectionAfterDeleteError",
    "onMailerSend",                        "onMailerRecordAuthAlertSend",        "onMailerRecordPasswordResetSend",
    "onMailerRecordVerificationSend",      "onMailerRecordEmailChangeSend",      "onMailerRecordOTPSend",
    "onRealtimeConnectRequest",            "onRealtimeMessageSend",              "onRealtimeSubscribeRequest",
    "onSettingsListRequest",               "onSettingsUpdateRequest",            "onSettingsReload",
    "onFileDownloadRequest",               "onFileTokenRequest",                 "onRecordAuthRequest",
    "onRecordAuthWithPasswordRequest",     "onRecordAuthRefreshRequest",         "onRecordRequestPasswordResetRequest",
    "onRecordAuthWithOAuth2Request",
    "onRecordConfirmPasswordResetRequest", "onRecordRequestVerificationRequest", "onRecordConfirmVerificationRequest",
    "onRecordRequestEmailChangeRequest",   "onRecordConfirmEmailChangeRequest",  "onRecordRequestOTPRequest",
    "onRecordAuthWithOTPRequest",          "onRecordsListRequest",               "onRecordViewRequest",
    "onRecordCreateRequest",               "onRecordUpdateRequest",              "onRecordDeleteRequest",
    "onCollectionsListRequest",            "onCollectionViewRequest",            "onCollectionCreateRequest",
    "onCollectionUpdateRequest",           "onCollectionDeleteRequest",          "onCollectionsImportRequest",
    "onBatchRequest",                      "onFilesystemNewWriter",              "onFilesystemDelete",
};

/// "onRecordAuthWithOTPRequest" is "on_record_auth_with_otp_request".
pub fn snakeCase(comptime name: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var result: []const u8 = "";
        var skip: usize = 0;
        for (name, 0..) |char, i| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            // One word, which the letters do not say.
            if (std.mem.startsWith(u8, name[i..], "OAuth2")) {
                result = result ++ "_oauth2";
                skip = "OAuth2".len - 1;
                continue;
            }
            if (std.ascii.isUpper(char)) {
                const after_lower = i > 0 and !std.ascii.isUpper(name[i - 1]);
                const before_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
                if (after_lower or before_lower) result = result ++ "_";
                result = result ++ &[_]u8{std.ascii.toLower(char)};
            } else result = result ++ &[_]u8{char};
        }
        return result;
    }
}

pub const Config = struct {
    hooks_dir: Bytes,
    pool: pool_module.Options = .{ .max_depth = 64, .engine = .{ .error_text = bindings.errorText, .stack_size = 8 << 20 } },
    /// Gets why `init` failed to run a file, in `gpa`; the caller frees it.
    diagnostic: ?*Bytes = null,
    /// Go's HooksWatch: a file that can not run is reported and the others still load, since a change of it restarts the program.
    skip_broken: bool = false,
};

const Registration = struct {
    plugin: *Plugin,
    hook: usize,
    handler: u32,
    /// Its text has the word "record", so `e.record` is made before it runs.
    reads_record: bool,
    /// The function around it sets `$app`.
    sets_app: bool,
    tags: []const Bytes,
    /// The id of the bound handler, or empty if the hook does not exist yet.
    id: Bytes = "",
};

const Hook = @import("../../tools/hook.zig").Hook;

fn EventOf(comptime HookType: type) type {
    return std.meta.Child(@FieldType(HookType.Chain, "event"));
}

/// An event while its handlers run.
fn Held(comptime Event: type) type {
    return struct {
        event: *Event,
        chain: *Hook(Event).Chain,
        /// The object of the last `e.record`, owned, and the record it is for.
        object: Value = .undef,
        object_of: ?*Record = null,
        /// The nesting of the handler: what an inner one makes ends with that one.
        level: u32,
        /// The message and meta of a mail that the script has.
        lent: mail_binds.Lent = .{},
    };
}

/// A script handler needs the app and the arena of an event.
fn isBindable(comptime Event: type) bool {
    return @hasField(Event, "app") and @hasField(Event, "arena");
}

/// Whether the event has the field, with that type.
fn has(comptime Event: type, comptime name: []const u8, comptime T: type) bool {
    return @hasField(Event, name) and @FieldType(Event, name) == T;
}

/// The event types of `events.Hooks` that scripts can have handlers for, each once.
const event_types: []const type = blk: {
    @setEvalBranchQuota(100_000);
    var types: []const type = &.{};
    outer: for (@typeInfo(events.Hooks).@"struct".field_types) |HookType| {
        const Event = EventOf(HookType);
        if (!isBindable(Event) or Event == events.RealtimeMessageEvent) continue;
        for (types) |T| if (T == Event) continue :outer;
        types = types ++ &[_]type{Event};
    }
    break :blk types;
};

const EventClasses = blk: {
    var types: [event_types.len]type = undefined;
    for (&types, event_types) |*to, Event| to.* = Engine.Class(Held(Event));
    break :blk @Tuple(&types);
};

fn eventIndex(comptime Event: type) comptime_int {
    for (event_types, 0..) |T, i| if (T == Event) return i;
    @compileError("no script event for " ++ @typeName(Event));
}

/// What every engine starts with. `plugin` is the one that takes the cron jobs; migrations have none.
pub const Context = struct { app: App, cwd: Bytes, hooks_dir: Bytes, plugin: ?*Plugin = null };

/// What an engine of the pool, or the loader, has.
pub const HookState = struct {
    pub const Context = *const @import("jsvm.zig").Context;

    /// The engine's `user`; the rest is found from it.
    base: bindings.State,
    arena: std.heap.ArenaAllocator,
    modules: Modules,
    event_classes: EventClasses,
    /// The global `$app`, which a handler replaces with its event's.
    app_object: Value = .undef,
    global: Value = .undef,
    app_name: Engine.Name,
    record_name: Engine.Name,
    /// An object of each layout that the events with a record have, see `Engine.sample`.
    samples: std.ArrayList(Value) = .empty,
    record_sample: Value = .undef,
    /// By event type, for those with a record.
    event_samples: [event_types.len]Value = @splat(.undef),
    /// Objects of ended handlers that no script kept, for the next ones. By event type.
    spare: [event_types.len]std.ArrayList(Pair) = @splat(.empty),
    /// In the loader engine: whom the `on...` functions register with.
    loading: ?*Plugin = null,
    plugin: ?*Plugin = null,
    /// In the engine of a migration file: the file that `migrate` registers for.
    migrating: ?*migrations.File = null,

    pub fn of(engine: *Engine) *HookState {
        return @fieldParentPtr("base", bindings.State.of(engine));
    }

    pub fn modulesOf(engine: *Engine) *Modules {
        return &of(engine).modules;
    }

    pub fn init(state: *HookState, context: *const @import("jsvm.zig").Context, engine: *Engine) !void {
        state.arena = .init(engine.gpa);
        errdefer state.arena.deinit();
        state.modules = .{ .io = context.app.io() };
        errdefer state.modules.deinit(engine);
        state.app_object = .undef;
        state.global = .undef;
        state.app_name = try engine.keepName("$app");
        state.record_name = try engine.keepName("record");
        state.samples = .empty;
        state.spare = @splat(.empty);
        state.loading = null;
        state.plugin = context.plugin;
        state.migrating = null;
        try state.base.init(context.app, state.arena.allocator(), engine);
        state.base.templates.shared = if (context.plugin) |plugin| &plugin.templates else null;
        inline for (event_types, 0..) |Event, i| state.event_classes[i] = try bindEvent(engine, Event);
        try state.addSamples(engine);
        try state.modules.bind(engine, HookState, context.cwd, context.hooks_dir);
        const global = engine.global();
        defer engine.free(global);
        state.app_object = try engine.get(global, "$app");
        state.global = engine.dup(global);
        if (context.plugin != null) {
            state.base.cron_add = schedulerAdd;
            try engine.setFunction(global, "cronAdd", cronAdd);
            try engine.setFunction(global, "cronRemove", cronRemove);
        }
    }

    fn addSamples(state: *HookState, engine: *Engine) !void {
        const arena = state.arena.allocator();
        errdefer for (state.samples.items) |object| engine.free(object);
        try state.samples.ensureTotalCapacity(arena, 2 * event_types.len + 1);
        state.record_sample = try engine.sample(state.base.classes.record);
        state.samples.appendAssumeCapacity(state.record_sample);
        inline for (event_types, 0..) |Event, i| if (comptime has(Event, "record", *Record)) {
            state.samples.appendAssumeCapacity(try engine.sample(state.event_classes[i]));
            const object = try engine.sample(state.event_classes[i]);
            state.samples.appendAssumeCapacity(object);
            state.event_samples[i] = object;
            try engine.defineNamed(object, state.record_name, .nil);
        };
    }

    /// The object of an event and that of its record, which is a property of the first.
    const Pair = struct { event: Value, record: Value };
    const max_spare = 64;

    fn takePair(state: *HookState, engine: *Engine, comptime index: usize) !Pair {
        if (state.spare[index].pop()) |pair| return pair;
        const record = try engine.wrapAimed(state.base.classes.record);
        errdefer engine.free(record);
        const event = try engine.wrapAimed(state.event_classes[index]);
        errdefer engine.free(event);
        try engine.defineNamed(event, state.record_name, engine.dup(record));
        return .{ .event = event, .record = record };
    }

    /// Cuts the objects off from what they stood for. They are kept unless a script has or changed one.
    fn givePair(state: *HookState, engine: *Engine, comptime index: usize, pair: Pair) void {
        Engine.aim(state.event_classes[index], pair.event, null);
        Engine.aim(state.base.classes.record, pair.record, null);
        const spare = &state.spare[index];
        if (spare.items.len < max_spare and Engine.reusable(pair.event, state.event_samples[index], pair.record, state.record_sample)) {
            if (spare.append(engine.gpa, pair)) return else |_| {}
        }
        engine.free(pair.event);
        engine.free(pair.record);
    }

    pub fn deinit(state: *HookState, engine: *Engine) void {
        for (&state.spare) |*spare| {
            for (spare.items) |pair| {
                engine.free(pair.event);
                engine.free(pair.record);
            }
            spare.deinit(engine.gpa);
        }
        for (state.samples.items) |object| engine.free(object);
        state.base.deinit();
        engine.free(state.app_object);
        engine.free(state.global);
        state.modules.deinit(engine);
        state.arena.deinit();
    }
};

fn bindEvent(engine: *Engine, comptime Event: type) !Engine.Class(Held(Event)) {
    const class = try engine.defineClass(Held(Event), "Event");
    const E = struct {
        fn next(held: *Held(Event), call: *Call) !void {
            const is_mail = comptime has(Event, "message", *mailer.Message);
            if (is_mail) try mail_binds.apply(Event, held.event, &held.lent, call);
            // The handlers after this one may change the message: it is read again when asked for.
            defer if (is_mail) held.lent.deinit(call.engine);
            held.chain.next() catch |err| {
                if (comptime !has(Event, "failure", *events.Failure)) return err;
                const failure = held.event.failure;
                return bindings.raise(call.engine, err, if (failure.message.len > 0) failure.message else null, failure.api);
            };
        }
        fn app(held: *Held(Event), call: *Call) !Value {
            const state = bindings.State.of(call.engine);
            // The global `$app` is the event's app while its handler runs.
            if (std.meta.eql(held.event.app, state.global_app)) return call.engine.dup(HookState.of(call.engine).app_object);
            const copy = try held.event.arena.create(App);
            copy.* = held.event.app;
            return call.engine.wrap(state.classes.app, copy);
        }
        fn record(held: *Held(Event), call: *Call) !Value {
            const current = held.event.record;
            if (held.object_of == current) return call.engine.dup(held.object);
            const object = try bindings.wrapRecord(call.engine, current);
            if (call.engine.level != held.level) return object;
            call.engine.free(held.object);
            held.object = call.engine.dup(object);
            held.object_of = current;
            return object;
        }
        fn collection(held: *Held(Event), call: *Call) !Value {
            return bindings.wrapCollection(call.engine, held.event.arena, held.event.collection);
        }
        fn model(held: *Held(Event), call: *Call) !Value {
            return switch (held.event.model) {
                .record => |r| bindings.wrapRecord(call.engine, r),
                .collection => |c| bindings.wrapCollection(call.engine, held.event.arena, c),
                .custom => .nil,
            };
        }
        fn isRestart(held: *Held(Event), _: *Call) bool {
            return held.event.is_restart;
        }
        fn kind(held: *Held(Event), _: *Call) Bytes {
            return @tagName(held.event.type);
        }
        fn failed(held: *Held(Event), call: *Call) !Value {
            const err = held.event.err orelse return .nil;
            return call.engine.newGoError(err, held.event.failure.message);
        }
    };
    try engine.method(class, "next", E.next);
    try engine.property(class, "app", E.app, null);
    if (comptime has(Event, "message", *mailer.Message)) try mail_binds.bind(engine, Held(Event), Event, class);
    if (comptime has(Event, "request_info", *const RequestInfo)) {
        const Info = struct {
            fn requestInfo(held: *Held(Event), call: *Call) !Value {
                const js = call.engine;
                const info = held.event.request_info;
                const result = try http_binds.requestInfoValue(js, held.event.arena, info);
                errdefer js.free(result);
                try js.set(result, "auth", if (info.auth) |record| try bindings.wrapRecord(js, record) else .nil);
                const global = js.global();
                defer js.free(global);
                const finish = try js.get(global, "__pbRequestInfo");
                defer js.free(finish);
                js.free(try js.call(finish, .undef, &.{result}));
                return result;
            }
        };
        try engine.property(class, "requestInfo", Info.requestInfo, null);
    }
    if (comptime has(Event, "record", *Record) or has(Event, "collection", *Collection) or has(Event, "model", events.Model)) {
        const Tags = struct {
            fn tags(held: *Held(Event), call: *Call) ![]const Bytes {
                const event = held.event;
                if (comptime has(Event, "record", *Record)) return call.arena.dupe(Bytes, &events.recordTags(event.record));
                if (comptime has(Event, "collection", *Collection)) return events.collectionTags(call.arena, event.collection);
                if (comptime has(Event, "model", events.Model)) return event.model.tags(call.arena);
            }
        };
        try engine.method(class, "tags", Tags.tags);
    }
    if (comptime has(Event, "record", *Record)) try engine.property(class, "record", E.record, null);
    if (comptime has(Event, "collection", *Collection)) try engine.property(class, "collection", E.collection, null);
    if (comptime has(Event, "model", events.Model)) try engine.property(class, "model", E.model, null);
    if (comptime has(Event, "is_restart", bool)) try engine.property(class, "isRestart", E.isRestart, null);
    if (comptime has(Event, "type", events.EventType)) try engine.property(class, "type", E.kind, null);
    if (comptime has(Event, "err", ?anyerror) and has(Event, "failure", *events.Failure)) try engine.property(class, "error", E.failed, null);
    return class;
}

/// A script's cron job, owned by the job of the app's cron.
const CronJob = struct {
    plugin: *Plugin,
    id: Bytes,
    handler: union(enum) {
        /// Added to the pool while the files loaded.
        pooled: u32,
        /// Added later, when the pool takes no more: compiled at each run.
        text: [:0]const u8,
    },

    fn run(context: ?*anyopaque) void {
        const job: *CronJob = @ptrCast(@alignCast(context.?)); // set by `cronAdd`
        job.execute() catch |err| job.report(@errorName(err));
    }

    fn report(job: *CronJob, message: Bytes) void {
        const title = "[cronAdd] failed to execute cron job";
        if (job.plugin.app.shared.logger) |writer| {
            writer.log(.err, title, &.{
                .{ .key = "jobId", .value = .{ .string = job.id } },
                .{ .key = "error", .value = .{ .string = message } },
            });
        } else log.err(title ++ " {s}: {s}", .{ job.id, message });
    }

    fn execute(job: *CronJob) !void {
        const plugin = job.plugin;
        var arena: std.heap.ArenaAllocator = .init(plugin.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        // As in `Runner`: the hooks that the job's saves run go on in its engine.
        const key = @intFromPtr(allocator.ptr);
        const fiber = Engine.fiber();
        _ = try plugin.join(key, fiber);
        defer plugin.goBack(key);
        const lease = try plugin.pool.acquire(0);
        defer lease.release();
        plugin.share(key, lease, fiber);
        defer plugin.share(key, null, 0);
        const engine = lease.engine();
        const state = lease.state();
        state.base.app = plugin.app;
        state.base.global_app = plugin.app;
        state.base.arena = allocator;
        state.base.failure = .{};
        const function = switch (job.handler) {
            .pooled => |number| engine.dup(try lease.function(number)),
            .text => |text| try engine.compileFunction(text, "pb.js"),
        };
        defer engine.free(function);
        // The last handler of this engine may have left an object in `$app` that ended with it.
        const global = engine.global();
        defer engine.free(global);
        try engine.set(global, "$app", engine.dup(state.app_object));
        call(engine, function) catch |err| {
            if (err != error.Script) return err;
            job.report(engine.thrown.message);
        };
    }

    fn call(engine: *Engine, function: Value) !void {
        const result = try engine.call(function, .undef, &.{});
        defer engine.free(result);
        try engine.rejection(result);
    }

    fn free(context: ?*anyopaque) void {
        const job: *CronJob = @ptrCast(@alignCast(context.?)); // set by `cronAdd`
        const gpa = job.plugin.gpa;
        switch (job.handler) {
            .pooled => {},
            .text => |text| gpa.free(text),
        }
        gpa.free(job.id);
        gpa.destroy(job);
    }
};

fn cronAdd(call: *Call, id: Bytes, expression: Bytes, handler: Value) !void {
    return registerJob(call, id, expression, handler, true);
}

/// `$app.cron().add`, which gives the error of the scheduler itself.
fn schedulerAdd(call: *Call, id: Bytes, expression: Bytes, handler: Value) !void {
    return registerJob(call, id, expression, handler, false);
}

fn registerJob(call: *Call, id: Bytes, expression: Bytes, handler: Value, global: bool) !void {
    const state = HookState.of(call.engine);
    const plugin = state.plugin orelse return;
    const text = try call.engine.string(call.arena, handler);
    const wrapped = try std.mem.concat(call.arena, u8, &.{ "function() { return (", text, ").apply(undefined) }" });
    try plugin.remember(id);
    const job = blk: {
        const job = try plugin.gpa.create(CronJob);
        errdefer plugin.gpa.destroy(job);
        const owned = try plugin.gpa.dupe(u8, id);
        errdefer plugin.gpa.free(owned);
        job.* = .{ .plugin = plugin, .id = owned, .handler = if (state.loading != null)
            .{ .pooled = try plugin.pool.add(wrapped, "pb.js") }
        else
            .{ .text = try plugin.gpa.dupeSentinel(u8, wrapped, 0) } };
        break :blk job;
    };
    var diagnostic: cron.Diagnostic = .{};
    plugin.app.cron().add(id, expression, .{ .ctx = job, .run = CronJob.run, .free = CronJob.free }, &diagnostic) catch |err| {
        // `add` has freed the job.
        const reason = if (diagnostic.message().len > 0) diagnostic.message() else @errorName(err);
        if (!global) return bindings.raise(call.engine, err, reason, null);
        return call.engine.throw(try call.engine.newString(try call.arena.print("[cronAdd] failed to register cron job {s}: {s}", .{ id, reason })));
    };
}

fn cronRemove(call: *Call, id: Bytes) void {
    const plugin = HookState.of(call.engine).plugin orelse return;
    plugin.app.cron().remove(id);
}

const types_hook = "__jsvmTypes";

fn refreshTypesFile(arena: Allocator, io: std.Io, directory: Bytes) !void {
    const flate = std.compress.flate;
    var input: std.Io.Reader = .fixed(@embedFile("jsvm_types"));
    // Direct mode respects the output limit instead of filling a history window.
    var stream: flate.Decompress = .init(&input, .gzip, &.{});
    var prefix: [13]u8 = undefined;
    var head = std.Io.Writer.fixed(&prefix);
    try stream.reader.streamExact(&head, prefix.len);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, directory);
    const path = try std.fs.path.join(arena, &.{ directory, "types.d.ts" });
    var timestamp: [13]u8 = undefined;
    const old: Bytes = cwd.readFile(io, path, &timestamp) catch &.{};
    if (std.mem.eql(u8, old, &prefix)) return;
    const window = try arena.alloc(u8, flate.max_window_len);
    defer arena.free(window);
    const file = try cwd.createFile(io, path, .{
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o644),
    });
    defer file.close(io);
    // Direct mode uses the writer's buffered bytes as deflate history.
    var output = file.writerStreaming(io, window);
    try output.interface.writeAll(&prefix);
    _ = try stream.reader.streamRemaining(&output.interface);
    try output.interface.flush();
}

fn refresh(_: ?*anyopaque, event: *events.BootstrapEvent, chain: *events.BootstrapHook.Chain) anyerror!void {
    try chain.next();
    const io = event.app.io();
    const pool = @import("../../tools/worker.zig").io(io);
    var task = pool.concurrent(refreshTypesFile, .{ event.arena, io, event.app.shared.data_dir }) catch |err| {
        log.warn("Unable to refresh app types file: {t}", .{err});
        return;
    };
    task.await(pool) catch |err| log.warn("Unable to refresh app types file: {t}", .{err});
}

/// Loads the hooks and binds them to the app's. It must not move until `deinit`.
pub const Plugin = struct {
    gpa: Allocator,
    app: App,
    /// Owns the texts and the registrations.
    arena: std.heap.ArenaAllocator,
    context: Context,
    pool: pool_module.Pool(HookState),
    routes: @import("http_binds.zig").Routes = .{},
    /// `$template` of all engines.
    templates: templates.Shared,
    registrations: std.ArrayList(*Registration) = .empty,
    /// The handlers that run for each request arena, one inside another.
    depths: std.AutoHashMapUnmanaged(usize, Running) = .empty,
    mutex: std.Io.Mutex = .init,
    /// The ids of the cron jobs that scripts added, which `unbind` removes. Guarded by `mutex`.
    cron_ids: std.StringHashMapUnmanaged(void) = .empty,
    /// Set while the files load.
    diagnostic: ?*Bytes = null,
    skip_broken: bool = false,

    pub fn init(plugin: *Plugin, gpa: Allocator, app: App, config: Config) !void {
        plugin.* = .{ .gpa = gpa, .app = app, .arena = .init(gpa), .context = undefined, .pool = undefined, .templates = try .init(gpa, app.io()), .diagnostic = config.diagnostic };
        errdefer plugin.arena.deinit();
        errdefer plugin.templates.deinit();
        const arena = plugin.arena.allocator();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = try arena.dupe(u8, buffer[0..try std.process.currentPath(app.io(), &buffer)]);
        plugin.context = .{ .app = app, .cwd = cwd, .hooks_dir = try std.fs.path.resolveAlloc(arena, &.{ cwd, config.hooks_dir }), .plugin = plugin };
        plugin.skip_broken = config.skip_broken;
        plugin.pool = .init(gpa, app.io(), &plugin.context, config.pool);
        errdefer plugin.pool.deinit();
        errdefer plugin.unbind();
        try plugin.load(config.pool.engine);
        _ = try app.hooks().on_bootstrap.bind(.{ .id = types_hook, .call = refresh });
        try plugin.bind();
        app.shared.idle_scripts.set(app.io(), plugin, freeIdle);
    }

    fn freeIdle(context: *anyopaque) void {
        const plugin: *Plugin = @ptrCast(@alignCast(context)); // set by `init`
        plugin.pool.trim(3);
    }

    /// No hook may be running.
    pub fn deinit(plugin: *Plugin) void {
        plugin.app.shared.idle_scripts.set(plugin.app.io(), null, null);
        plugin.unbind();
        plugin.pool.deinit();
        plugin.registrations.deinit(plugin.gpa);
        plugin.depths.deinit(plugin.gpa);
        plugin.templates.deinit();
        plugin.arena.deinit();
    }

    /// Runs the files of the hooks dir, in the order of their names, in one engine that only registers handlers.
    fn load(plugin: *Plugin, options: Engine.Options) !void {
        const io = plugin.app.io();
        const arena = plugin.arena.allocator();
        var dir = std.Io.Dir.cwd().openDir(io, plugin.context.hooks_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        var names: std.ArrayList(Bytes) = .empty;
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, ".pb.js") and !std.mem.endsWith(u8, entry.name, ".pb.ts")) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
        if (names.items.len == 0) return;
        std.mem.sort(Bytes, names.items, {}, lessThan);

        const engine = try Engine.init(plugin.gpa, options);
        defer engine.deinit();
        engine.enter(try engine.options.room(0));
        var state: HookState = undefined;
        try state.init(&plugin.context, engine);
        defer state.deinit(engine);
        defer engine.leave();
        state.loading = plugin;
        state.base.http.loading = plugin;
        const global = engine.global();
        defer engine.free(global);
        inline for (hook_names, 0..) |name, i| try engine.setFunction(global, name, Registrar(i).register);
        // A script's path for `require`, as in Go, is one in the working directory.
        for (names.items) |name| {
            const source = try dir.readFileAlloc(io, name, arena, .limited(16 << 20));
            const value = engine.eval(source, try arena.dupeSentinel(u8, name, 0)) catch |err| {
                const format = "failed to execute {s}:\n - {s}\n{s}";
                const details = .{ name, engine.thrown.message, engine.thrown.stack };
                if (plugin.skip_broken and err == error.Script) {
                    std.debug.print(format ++ "\n", details);
                    continue;
                }
                if (plugin.diagnostic) |to| to.* = try plugin.gpa.print(format, details);
                return err;
            };
            engine.free(value);
        }
    }

    fn Registrar(comptime hook: usize) type {
        return struct {
            fn register(call: *Call, callback: Value, tags: []const Value) !void {
                const plugin = HookState.of(call.engine).loading orelse return error.HooksAreRegisteredAtTheStart;
                const arena = plugin.arena.allocator();
                const text = try call.engine.string(call.arena, callback);
                // Go puts a function around each handler. Only an arrow function with `arguments` can see it: for the
                // others the handler itself is made once in each engine, and `handle` sets `$app`.
                const sets_app = std.mem.find(u8, text, "arguments") != null;
                const wrapped = if (!sets_app) text else
                    try std.mem.concat(call.arena, u8, &.{ "function(e) { $app = e.app; return (", text, ").call(undefined, e) }" });
                const copies = try arena.alloc(Bytes, tags.len);
                for (copies, tags) |*to, tag| to.* = try call.engine.string(arena, tag);
                const registration = try arena.create(Registration);
                registration.* = .{ .plugin = plugin, .hook = hook, .handler = try plugin.pool.add(wrapped, "pb.js"), .reads_record = std.mem.find(u8, text, "record") != null, .sets_app = sets_app, .tags = copies };
                try plugin.registrations.append(plugin.gpa, registration);
            }
        };
    }

    fn bind(plugin: *Plugin) !void {
        const hooks = plugin.app.hooks();
        for (plugin.registrations.items) |registration| {
            inline for (hook_names, 0..) |name, i| {
                const field = comptime snakeCase(name);
                if (registration.hook == i) {
                    if (comptime std.mem.eql(u8, field, "on_realtime_message_send")) {
                        const id = try http_binds.bindRealtimeMessage(plugin, registration.handler, registration.tags);
                        registration.id = try plugin.arena.allocator().dupe(u8, id);
                    } else if (comptime bindable(field)) {
                        const id = try @field(hooks, field).bind(.{ .ctx = registration, .tags = registration.tags, .call = Runner(@FieldType(events.Hooks, field)).call });
                        registration.id = try plugin.arena.allocator().dupe(u8, id);
                    } else if (comptime !@hasField(@import("../../apis/request_hooks.zig").Hooks, field)) log.warn("{s} is not available yet, its handler will not run", .{name});
                }
            }
        }
    }

    fn remember(plugin: *Plugin, id: Bytes) !void {
        try plugin.mutex.lock(plugin.app.io());
        defer plugin.mutex.unlock(plugin.app.io());
        if (plugin.cron_ids.contains(id)) return;
        const owned = try plugin.gpa.dupe(u8, id);
        errdefer plugin.gpa.free(owned);
        try plugin.cron_ids.put(plugin.gpa, owned, {});
    }

    fn unbind(plugin: *Plugin) void {
        for (plugin.routes.roots.items) |dir| dir.close(plugin.app.io());
        plugin.app.hooks().on_bootstrap.unbind(&.{types_hook});
        var ids = plugin.cron_ids.keyIterator();
        while (ids.next()) |id| {
            plugin.app.cron().remove(id.*);
            plugin.gpa.free(id.*);
        }
        plugin.cron_ids.clearAndFree(plugin.gpa);
        const hooks = plugin.app.hooks();
        for (plugin.registrations.items) |registration| {
            inline for (hook_names, 0..) |name, i| {
                const field = comptime snakeCase(name);
                if (comptime bindable(field)) {
                    if (registration.hook == i and registration.id.len > 0) @field(hooks, field).unbind(&.{registration.id});
                }
            }
        }
    }

    fn bindable(comptime field: []const u8) bool {
        return @hasField(events.Hooks, field) and isBindable(EventOf(@FieldType(events.Hooks, field)));
    }

    const Running = struct {
        count: u32 = 0,
        /// The lease of the first one, and the fiber that it is for.
        lease: ?pool_module.Pool(HookState).Lease = null,
        fiber: usize = 0,
    };

    /// What `event.script` points to while a handler runs with that event.
    const Inside = struct { plugin: *Plugin, lease: pool_module.Pool(HookState).Lease, fiber: usize };

    const Deeper = struct {
        /// How many handlers run outside this one.
        depth: u32,
        /// The lease of an outer one on this fiber, in whose engine this one runs.
        lease: ?pool_module.Pool(HookState).Lease,
    };

    pub fn goDeeper(plugin: *Plugin, key: usize) !u8 {
        return std.math.cast(u8, (try plugin.join(key, Engine.fiber())).depth) orelse {
            plugin.goBack(key);
            return error.HandlersTooDeep;
        };
    }

    fn join(plugin: *Plugin, key: usize, fiber: usize) !Deeper {
        try plugin.mutex.lock(plugin.app.io());
        defer plugin.mutex.unlock(plugin.app.io());
        const entry = try plugin.depths.getOrPut(plugin.gpa, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const running = entry.value_ptr;
        defer running.count += 1;
        return .{ .depth = running.count, .lease = if (running.fiber == fiber) running.lease else null };
    }

    /// Lets the handlers inside this one use its lease, or no longer with null.
    fn share(plugin: *Plugin, key: usize, lease: ?pool_module.Pool(HookState).Lease, fiber: usize) void {
        plugin.mutex.lockUncancelable(plugin.app.io());
        defer plugin.mutex.unlock(plugin.app.io());
        const running = plugin.depths.getPtr(key) orelse return;
        running.lease = lease;
        running.fiber = fiber;
    }

    pub fn goBack(plugin: *Plugin, key: usize) void {
        plugin.mutex.lockUncancelable(plugin.app.io());
        defer plugin.mutex.unlock(plugin.app.io());
        const running = plugin.depths.getPtr(key) orelse return;
        running.count -= 1;
        if (running.count == 0) _ = plugin.depths.remove(key);
    }

    /// The Zig handler of a hook that runs a script's.
    fn Runner(comptime HookType: type) type {
        const Chain = HookType.Chain;
        const Event = EventOf(HookType);
        return struct {
            fn call(ptr: ?*anyopaque, event: *Event, chain: *Chain) anyerror!void {
                const registration: *const Registration = @ptrCast(@alignCast(ptr.?)); // set by `bind`
                const plugin = registration.plugin;
                const key = @intFromPtr(event.arena.ptr);
                const fiber = Engine.fiber();
                if (comptime @hasField(Event, "script")) if (event.script) |outer| {
                    const inside: *const Inside = @ptrCast(@alignCast(outer)); // set below
                    if (inside.plugin == plugin and inside.fiber == fiber) return nested(registration, inside.lease, event, chain);
                };
                const running = try plugin.join(key, fiber);
                defer plugin.goBack(key);
                var inside: Inside = .{ .plugin = plugin, .lease = undefined, .fiber = fiber };
                const outer_script = if (comptime @hasField(Event, "script")) event.script;
                defer if (comptime @hasField(Event, "script")) {
                    event.script = outer_script;
                };
                if (running.lease) |lease| {
                    inside.lease = lease;
                    if (comptime @hasField(Event, "script")) event.script = &inside;
                    return nested(registration, lease, event, chain);
                }

                const depth = std.math.cast(u8, running.depth) orelse return tooDeep(event, error.HandlersTooDeep);
                const lease = plugin.pool.acquire(depth) catch |err| return tooDeep(event, err);
                defer lease.release();
                plugin.share(key, lease, fiber);
                defer plugin.share(key, null, 0);
                inside.lease = lease;
                if (comptime @hasField(Event, "script")) event.script = &inside;
                const state = lease.state();
                state.base.app = event.app;
                state.base.global_app = event.app;
                state.base.arena = event.arena;
                state.base.failure = .{};
                defer state.base.global_app = plugin.app;
                try handle(registration, lease, event, chain);
            }

            /// A handler inside another one of the same engine: what the outer one has is put back afterwards.
            fn nested(registration: *const Registration, lease: pool_module.Pool(HookState).Lease, event: *Event, chain: *Chain) anyerror!void {
                const engine = lease.engine();
                engine.nest() catch |err| return tooDeep(event, err);
                defer engine.unnest();
                const state = lease.state();
                const base = &state.base;
                const app = base.app;
                const global_app = base.global_app;
                const arena = base.arena;
                const failure = base.failure;
                defer {
                    base.app = app;
                    base.global_app = global_app;
                    base.arena = arena;
                    base.failure = failure;
                }
                // The script of the handler sets the global `$app`, which the outer one goes on with.
                var global: ?Value = null;
                var saved: Value = .undef;
                defer if (global) |object| {
                    engine.set(object, "$app", saved) catch engine.clearException();
                    engine.free(object);
                };
                if (!std.meta.eql(event.app, global_app)) {
                    global = engine.global();
                    saved = try engine.get(global.?, "$app");
                }
                base.app = event.app;
                base.global_app = event.app;
                base.arena = event.arena;
                base.failure = .{};
                try handle(registration, lease, event, chain);
            }

            fn tooDeep(event: *Event, err: anyerror) anyerror {
                if (comptime has(Event, "failure", *events.Failure)) {
                    if (bindings.errorText(err)) |text| event.failure.message = text;
                }
                return err;
            }

            fn handle(registration: *const Registration, lease: pool_module.Pool(HookState).Lease, event: *Event, chain: *Chain) anyerror!void {
                const engine = lease.engine();
                const state = lease.state();
                var held: Held(Event) = .{ .event = event, .chain = chain, .level = engine.level };
                defer engine.free(held.object);
                defer held.lent.deinit(engine);
                const index = comptime eventIndex(Event);
                if (comptime has(Event, "record", *Record)) if (registration.reads_record) {
                    const pair = try state.takePair(engine, index);
                    defer state.givePair(engine, index, pair);
                    Engine.aim(state.event_classes[index], pair.event, &held);
                    Engine.aim(state.base.classes.record, pair.record, event.record);
                    return handleObject(registration, lease, event, pair.event);
                };
                const object = try engine.wrap(state.event_classes[index], &held);
                defer engine.free(object);
                return handleObject(registration, lease, event, object);
            }

            fn handleObject(registration: *const Registration, lease: pool_module.Pool(HookState).Lease, event: *Event, object: Value) anyerror!void {
                const engine = lease.engine();
                const state = lease.state();
                if (!registration.sets_app) {
                    // `$app` is the event's app already, unless a script replaced it.
                    if (!engine.globalIs(state.app_name, state.app_object)) try engine.setNamed(state.global, state.app_name, engine.dup(state.app_object));
                }
                run(engine, try lease.function(registration.handler), object) catch |err| {
                    if (comptime has(Event, "failure", *events.Failure)) try explain(event, state, engine, err);
                    return err;
                };
            }

            fn run(engine: *Engine, function: Value, object: Value) !void {
                const result = try engine.call(function, .undef, &.{object});
                defer engine.free(result);
                try engine.rejection(result);
            }

            /// Why it failed, for the one who saves: in the event's arena.
            fn explain(event: *Event, state: *HookState, engine: *Engine, err: anyerror) !void {
                if (err == error.Script) {
                    // An ApiError goes on as one; another error of the script replaces what a deeper handler threw.
                    event.failure.api = try bindings.apiError(engine, event.arena, engine.thrown.value);
                    if (event.failure.api) |api| {
                        event.failure.message = api.message;
                        return;
                    }
                    // The outer handler has the last word, unless it only passed on what a deeper one said.
                    const said = event.failure.message;
                    if (said.len == 0 or !std.mem.endsWith(u8, engine.thrown.message, said))
                        event.failure.message = try event.arena.dupe(u8, engine.thrown.message);
                } else if (event.failure.message.len == 0 and event.failure.errors.entries.items.len == 0) {
                    event.failure.* = state.base.failure;
                    if (event.failure.message.len == 0) event.failure.message = bindings.errorText(err) orelse "";
                }
            }
        };
    }
};

fn lessThan(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

test {
    _ = @import("watch.zig");
    _ = @import("jsvm_test.zig");
    _ = @import("migrations_test.zig");
}

test "refreshTypesFile replaces a short file and preserves a matching timestamp" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "types.d.ts", .data = "old" });
    try refreshTypesFile(a, io, dir);
    try std.testing.expect((try tmp.dir.statFile(io, "types.d.ts", .{})).size > 13);
    var prefix: [13]u8 = undefined;
    try std.testing.expectEqual(13, (try tmp.dir.readFile(io, "types.d.ts", &prefix)).len);
    const file = try tmp.dir.openFile(io, "types.d.ts", .{});
    {
        defer file.close(io);
        var input: std.Io.Reader = .fixed(@embedFile("jsvm_types"));
        const flate = std.compress.flate;
        var expected: flate.Decompress = .init(&input, .gzip, try a.alloc(u8, flate.max_window_len));
        var actual = file.reader(io, &.{});
        var buf: [4096]u8 = undefined;
        var bytes: [4096]u8 = undefined;
        while (true) {
            const n = try expected.reader.readSliceShort(&buf);
            const count = try actual.interface.readSliceShort(&bytes);
            try std.testing.expectEqualSlices(u8, buf[0..n], bytes[0..count]);
            if (n == 0) break;
        }
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "types.d.ts", .data = &prefix });
    try refreshTypesFile(a, io, dir);
    try std.testing.expectEqual(13, (try tmp.dir.statFile(io, "types.d.ts", .{})).size);
}
