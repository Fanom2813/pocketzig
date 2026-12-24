// Partial port of: apis/record_helpers.go (only EnrichRecord, EnrichRecords, the enrich hooks, expandFetch with
// record_query_expand.zig and autoResolveRecordsFlags; missing: the auth response, MFA and auth alerts, firstApiError,
// checkForSuperuserOnlyRuleFields and execAfterSuccessTx)
//! What happens to records before they are answered: the enrich hook, visibility and expands.
//!
//! As in Go the hook of each record runs inside the `next` of the one before. Go's stack grows without limit, a
//! fiber's does not: when it gets low, the deepest level runs the hooks of the remaining records one after another, so
//! for them what follows `next` happens before the expands and not after them.
const std = @import("std");
const zio = @import("zio");
const fexpr = @import("../tools/fexpr.zig");
const filters = @import("../tools/search/filter.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const expression = @import("../db/expression.zig");
const events = @import("../core/events.zig");
const record_query = @import("../core/record_query.zig");
const record_query_expand = @import("../core/record_query_expand.zig");
const RecordFieldResolver = @import("../core/record_field_resolver.zig").RecordFieldResolver;
const RequestInfo = @import("../core/request_info.zig");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Snapshot = @import("../core/collections.zig").Snapshot;
const ApiEvent = @import("ApiEvent.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.apis);
const expand_query_param = "expand";

/// Below this much native stack no more hooks are nested: enough for the expands, their hooks and a script (which
/// wants 352 KiB, see jsvm's Engine).
const stack_reserve = 1 << 20;
/// The most levels on a thread that runs no fiber, whose stack can not be asked for.
const thread_levels = 64;

/// The native stack below the caller, down to the guard page, or null on a thread that runs no fiber. As jsvm's
/// Engine finds it.
fn stackLeft() ?usize {
    const coroutine = zio.coro.Coroutine.getCurrent() orelse return null;
    const stack = &coroutine.context.stack_info;
    // Zero for the task that stands for a thread itself.
    if (stack.base == 0) return null;
    // zio aborts when its own step of growth does not fit, so the rest is committed at once.
    zio.coro.stackExtend(stack, .full) catch return @frameAddress() -| stack.limit;
    return @frameAddress() -| (@intFromPtr(stack.allocation_ptr) + std.heap.pageSize());
}

/// What one enrichment needs. `arena` must live as long as the records, `collections` too.
pub const Context = struct {
    app: App,
    arena: Allocator,
    collections: *const Snapshot,
    request_info: *const RequestInfo,
};

/// The `ApiEvent.Enrich` of the server.
pub fn enrich(a: *ApiEvent, records: []const *Record) anyerror!void {
    if (records.len == 0) return;
    try enrichRecords(.{
        .app = a.app,
        .arena = a.event.arena,
        .collections = a.collections,
        .request_info = try a.requestInfo(),
    }, records, &.{});
}

pub fn enrichRecord(context: Context, record: *Record, default_expands: []const Bytes) !void {
    return enrichRecords(context, &.{record}, default_expands);
}

/// Runs the enrich hooks, sets what the caller may see and expands `default_expands` and "?expand". The records are
/// of one collection. A failed expand is only logged.
pub fn enrichRecords(context: Context, records: []const *Record, default_expands: []const Bytes) !void {
    var job: Job = .{ .context = context, .default_expands = default_expands };
    try job.triggerHooks(context.request_info, records, .answer);
}

const Stage = enum { answer, expanded };

const Job = struct {
    context: Context,
    default_expands: []const Bytes,

    /// The hook of each record, nested as in Go: what a handler does after `next` happens when all records went
    /// through and the rest (`finish`) is done. With no handler this is one check for the whole list.
    fn triggerHooks(job: *Job, info: *const RequestInfo, records: []const *Record, stage: Stage) anyerror!void {
        if (records.len == 0) return;
        const hook = &job.context.app.hooks().on_record_enrich;
        if (hook.length() == 0) return job.finish(info, records, stage);

        const collection = records[0].collection;
        const tags = [_]Bytes{ collection.id, collection.name };
        try Record.separateValues(job.context.arena, records);
        // One look at the handlers for the whole list.
        const handlers = try hook.keep();
        defer handlers.release();
        var walk: Walk = .{
            .handlers = handlers,
            .stack_floor = if (stackLeft()) |left| @frameAddress() -| left else null,
            .job = job,
            .info = info,
            .records = records,
            .stage = stage,
            .tags = &tags,
            .event = .{ .app = job.context.app, .arena = job.context.arena, .request_info = info, .record = records[0] },
        };
        try handlers.trigger(&walk.event, &tags, &.{.{ .ctx = &walk, .call = Walk.advance }});
    }

    fn finish(job: *Job, info: *const RequestInfo, records: []const *Record, stage: Stage) !void {
        const context = job.context;
        autoResolveRecordsFlags(context, info, records) catch |err| {
            if (err == error.OutOfMemory) return err;
            log.warn("failed to resolve records flags: {t}", .{err});
            return;
        };
        if (stage == .expanded) return;

        const param = info.queryValue(expand_query_param) orelse "";
        var expands: std.ArrayList(Bytes) = .empty;
        try expands.appendSlice(context.arena, job.default_expands);
        if (param.len > 0) {
            var parts = std.mem.splitScalar(u8, param, ',');
            while (parts.next()) |part| try expands.append(context.arena, part);
        }
        if (expands.items.len == 0) return;

        var fetch: record_query_expand.ViewRuleFetch = .{
            .app = context.app,
            .collections = context.collections,
            .request_info = info,
            .now = .now(context.app.io()),
            .enrich = .{ .context = job, .func = enrichExpanded },
        };
        const expander: record_query_expand.Expander = .{
            .app = context.app,
            .arena = context.arena,
            .collections = context.collections,
            .fetch = fetch.fetch(),
        };
        const failed = try expander.expandRecords(records, expands.items);
        for (failed.keys(), failed.values()) |path, message| {
            log.warn("failed to expand \"{s}\": {s}", .{ path, message });
        }
    }

    /// For the related records that an expand has fetched.
    fn enrichExpanded(ptr: *anyopaque, info: *const RequestInfo, records: []const *Record) anyerror!void {
        const job: *Job = @ptrCast(@alignCast(ptr));
        return job.triggerHooks(info, records, .expanded);
    }
};

/// The records that still wait for their hook.
const Walk = struct {
    job: *Job,
    handlers: events.RecordEnrichHook.Kept,
    /// The lowest address of the native stack; null on a thread that runs no fiber.
    stack_floor: ?usize,
    info: *const RequestInfo,
    records: []const *Record,
    stage: Stage,
    tags: []const Bytes,
    event: events.RecordEnrichEvent,
    next: usize = 1,
    /// Set by the end of the chain of a hook that runs without nesting.
    reached: bool = false,

    const Chain = events.RecordEnrichHook.Chain;

    fn of(ptr: ?*anyopaque) *Walk {
        return @ptrCast(@alignCast(ptr.?)); // `triggerHooks` and the two below set it
    }

    fn advance(ptr: ?*anyopaque, event: *events.RecordEnrichEvent, _: *Chain) anyerror!void {
        const walk = of(ptr);
        if (walk.next == walk.records.len) return walk.job.finish(walk.info, walk.records, walk.stage);
        const deep = if (walk.stack_floor) |floor| @frameAddress() -| floor < stack_reserve else walk.next + 1 >= thread_levels;
        if (deep) return walk.oneAfterAnother(event);
        const current = event.record;
        event.record = walk.records[walk.next];
        walk.next += 1;
        // A handler may have put a transaction in `app`: the next record sees it, this one gets its own back.
        defer {
            event.app = walk.job.context.app;
            event.record = current;
        }
        try walk.handlers.trigger(event, walk.tags, &.{.{ .ctx = walk, .call = advance }});
    }

    /// The hooks of the remaining records without nesting, then the rest. As with nesting, a handler that does not
    /// call `next` ends it.
    fn oneAfterAnother(walk: *Walk, event: *events.RecordEnrichEvent) anyerror!void {
        const current = event.record;
        defer {
            event.app = walk.job.context.app;
            event.record = current;
        }
        while (walk.next < walk.records.len) {
            event.record = walk.records[walk.next];
            walk.next += 1;
            walk.reached = false;
            try walk.handlers.trigger(event, walk.tags, &.{.{ .ctx = walk, .call = arrive }});
            if (!walk.reached) return;
        }
        event.app = walk.job.context.app;
        return walk.job.finish(walk.info, walk.records, walk.stage);
    }

    fn arrive(ptr: ?*anyopaque, _: *events.RecordEnrichEvent, _: *Chain) anyerror!void {
        of(ptr).reached = true;
    }
};

/// Hidden fields for superusers, and the email of auth records for superusers, their owner and their managers.
pub fn autoResolveRecordsFlags(context: Context, info: *const RequestInfo, records: []const *Record) !void {
    if (records.len == 0) return;
    const arena = context.arena;
    const collection = records[0].collection;

    if (info.hasSuperuserAuth()) {
        for (records) |record| {
            try record.unhideAll();
            record.ignore_email_visibility = true;
        }
    }
    if (!collection.isAuth()) return;

    if (info.auth) |auth| for (records) |record| {
        if (std.mem.eql(u8, record.id, auth.id)) record.ignore_email_visibility = true;
    };

    const rule = collection.auth.manage_rule orelse return;
    if (rule.len == 0) return;

    var by_id: std.StringHashMapUnmanaged(*Record) = .empty;
    const ids = try arena.alloc(expression.Term, records.len);
    for (records, ids) |record, *id| {
        try by_id.put(arena, record.id, record);
        id.* = expression.term(record.id);
    }

    const id_column = try std.mem.concat(arena, u8, &.{ collection.name, ".id" });
    var select = try record_query.recordQuery(arena, collection);
    select.columns = try arena.dupe(Bytes, &.{id_column});
    select.where = .{ .in = .{ .column = id_column, .values = ids } };

    var names: filters.Names = .{};
    var diagnostic: fexpr.Diagnostic = .{};
    const now: DateTime = .now(context.app.io());
    var resolver: RecordFieldResolver = .{
        .arena = arena,
        .collections = context.collections,
        .base_collection = collection,
        .request_info = info,
        .allow_hidden_fields = true,
        .names = &names,
        .now = now,
    };
    const built = try filters.buildExpr(rule, .{
        .arena = arena,
        .resolver = resolver.fieldResolver(),
        .names = &names,
        .now = now,
        .diagnostic = &diagnostic,
    });
    try select.andWhere(arena, built);
    try resolver.updateQuery(&select, &diagnostic);

    const compiled = try (try select.build(arena)).compile(arena);
    var lease = try context.app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    while (try statement.step()) switch (statement.column(0)) {
        .text => |id| if (by_id.get(id)) |record| {
            record.ignore_email_visibility = true;
        },
        else => {},
    };
}

test {
    _ = @import("record_enrich_test.zig");
}
