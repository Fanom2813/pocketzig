//! Runs the cases of gen_rules.go (rules, filters, sorts, expands) and compares the answers of the real PocketBase.
//! compare-rules <cases> <the data directory that gen_rules.go left> [differences to print]
const std = @import("std");
const pz = @import("pocketzig");
const core = pz.core;
const json = pz.tools.json;
const filters = pz.tools.search.filter;
const Provider = pz.tools.search.provider.Provider;
const Diagnostic = pz.tools.fexpr.Diagnostic;
const DateTime = pz.tools.DateTime;
const Resolver = core.record_field_resolver.RecordFieldResolver;
const RequestInfo = core.RequestInfo;
const Expander = core.record_query_expand.Expander;
const ViewRuleFetch = core.record_query_expand.ViewRuleFetch;
const Snapshot = core.collections.Snapshot;
const Record = core.Record;
const Collection = core.Collection;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Case = struct {
    k: Bytes,
    c: Bytes,
    auth: Bytes,
    method: Bytes,
    context: Bytes,
    query: std.json.ArrayHashMap(Bytes),
    headers: std.json.ArrayHashMap(Bytes),
    body: Bytes,
    filter: Bytes,
    sort: Bytes,
    url: Bytes,
    ids: ?[]const Bytes,
    expand: ?[]const Bytes,
    now: Bytes,
    want: Bytes,
};

const Env = struct {
    app: core.App,
    arena: Allocator,
    snapshot: *Snapshot,
};

fn pairs(arena: Allocator, map: std.json.ArrayHashMap(Bytes)) ![]const RequestInfo.Pair {
    const result = try arena.alloc(RequestInfo.Pair, map.map.count());
    for (result, map.map.keys(), map.map.values()) |*pair, name, value| pair.* = .{ .name = name, .value = value };
    return result;
}

/// The header as a client sends it: rules see "X-Token" as "x_token", which the Go side is given.
fn received(arena: Allocator, list_: []const RequestInfo.Pair) ![]const RequestInfo.Pair {
    const result = try arena.dupe(RequestInfo.Pair, list_);
    for (result) |*pair| if (std.mem.eql(u8, pair.name, "x_token")) {
        pair.name = "X-Token";
    };
    return result;
}

fn requestInfo(env: Env, case: Case) !*RequestInfo {
    const info = try env.arena.create(RequestInfo);
    info.* = .{
        .method = case.method,
        .context = case.context,
        .query = try pairs(env.arena, case.query),
        .headers = try received(env.arena, try pairs(env.arena, case.headers)),
        .body = (try json.parse(env.arena, case.body, .{})).object,
    };
    if (std.mem.findScalar(u8, case.auth, '/')) |slash| {
        const collection = env.snapshot.find(case.auth[0..slash]).?;
        info.auth = try core.record_query.findRecordById(env.app, env.arena, collection, case.auth[slash + 1 ..]);
    }
    return info;
}

const Reader = struct {
    app: core.App,
    collection: *const Collection,
    rows: ?core.record_query.RowReader = null,

    pub fn read(r: *Reader, arena: Allocator, cursor: anytype) !*Record {
        if (r.rows == null) r.rows = try .init(arena, r.collection, cursor.statement);
        return r.rows.?.read(arena, r.app.io(), cursor.statement);
    }
};

fn list(env: Env, case: Case, collection: *const Collection, info: *RequestInfo) !Bytes {
    const arena = env.arena;
    const super = info.hasSuperuserAuth();
    if (collection.list_rule == null and !super) return "forbidden";
    var names: filters.Names = .{};
    var diagnostic: Diagnostic = .{};
    const now: DateTime = .parse(case.now);
    var resolver: Resolver = .{
        .arena = arena,
        .collections = env.snapshot,
        .base_collection = collection,
        .request_info = info,
        .allow_hidden_fields = true,
        .names = &names,
        .now = now,
    };
    var select = try core.record_query.recordQuery(arena, collection);
    if (!super and collection.list_rule.?.len > 0) {
        const built = filters.buildExpr(collection.list_rule.?, .{
            .arena = arena,
            .resolver = resolver.fieldResolver(),
            .names = &names,
            .now = now,
            .diagnostic = &diagnostic,
        }) catch |err| return failed(arena, "rule err ", err, diagnostic);
        try select.andWhere(arena, built);
    }
    resolver.allow_hidden_fields = super;
    var provider: Provider = .init(arena, resolver.fieldResolver());
    provider.select = select;
    if (!collection.isView()) provider.count_col = "_rowid_";
    provider.parse(case.url, &diagnostic) catch |err| return failed(arena, "err ", err, diagnostic);
    var lease = try env.app.reader();
    defer lease.release();
    var reader: Reader = .{ .app = env.app, .collection = collection };
    const result = provider.exec(*Record, lease.connection, &reader, .{ .names = &names, .now = now, .diagnostic = &diagnostic }) catch |err|
        return failed(arena, "err ", err, diagnostic);
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("ok {d} ", .{result.total_items});
    for (result.items, 0..) |record, i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(record.id);
    }
    return out.written();
}

fn failed(arena: Allocator, prefix: Bytes, err: anyerror, diagnostic: Diagnostic) !Bytes {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return std.mem.concat(arena, u8, &.{ prefix, if (diagnostic.message.len > 0) diagnostic.message else @errorName(err) });
}

fn view(env: Env, case: Case, collection: *const Collection, info: *RequestInfo) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    for (case.ids.?) |id| {
        const record = try core.record_query.findRecordById(env.app, env.arena, collection, id);
        const ok = core.record_query.canAccessRecord(env.app, env.arena, record, info, case.filter) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return "err";
        };
        if (out.items.len > 0) try out.append(env.arena, ',');
        try out.appendSlice(env.arena, if (ok) "true" else "false");
    }
    return out.items;
}

fn tree(arena: Allocator, out: *std.Io.Writer, record: *Record, depth: u32) !void {
    try out.writeAll(record.id);
    const expanded = record.expanded orelse return;
    if (expanded.count() == 0 or depth > 8) return;
    const keys = try arena.dupe(Bytes, expanded.keys());
    std.mem.sort(Bytes, keys, {}, lessText);
    try out.writeByte('{');
    for (keys, 0..) |key, i| {
        if (i > 0) try out.writeByte(';');
        try out.print("{s}:", .{key});
        switch (expanded.get(key).?) {
            .one => |item| try tree(arena, out, item, depth + 1),
            .many => |items| {
                try out.writeByte('[');
                for (items, 0..) |item, j| {
                    if (j > 0) try out.writeByte(' ');
                    try tree(arena, out, item, depth + 1);
                }
                try out.writeByte(']');
            },
            // What a hook put there; expanding does not.
            .value => try out.writeByte('?'),
        }
    }
    try out.writeByte('}');
}

fn lessText(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessId(_: void, a: *Record, b: *Record) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

fn expand(env: Env, case: Case, collection: *const Collection, info: *RequestInfo) !Bytes {
    const records = try core.record_query.findRecordsByIds(env.app, env.arena, collection, case.ids.?);
    std.mem.sort(*Record, records, {}, lessId);
    var fetch: ViewRuleFetch = .{ .app = env.app, .collections = env.snapshot, .request_info = info, .now = .parse(case.now) };
    const expander: Expander = .{ .app = env.app, .arena = env.arena, .collections = env.snapshot, .fetch = fetch.fetch() };
    const errors = try expander.expandRecords(records, case.expand.?);
    var out: std.Io.Writer.Allocating = .init(env.arena);
    for (records, 0..) |record, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try tree(env.arena, &out.writer, record, 0);
    }
    try out.writer.writeAll(" | ");
    const lines = try env.arena.alloc(Bytes, errors.count());
    for (lines, errors.keys(), errors.values()) |*line, path, message| line.* = try env.arena.print("{s}: {s}", .{ path, message });
    std.mem.sort(Bytes, lines, {}, lessText);
    for (lines, 0..) |line, i| {
        if (i > 0) try out.writer.writeAll("; ");
        try out.writer.writeAll(line);
    }
    return out.written();
}

/// How a difference is counted: the kind and how each side ended, with names and numbers left out.
fn signature(arena: Allocator, kind: Bytes, want: Bytes, got: Bytes) !Bytes {
    return std.mem.concat(arena, u8, &.{ kind, " | ", shape(kind, want), " | ", shape(kind, got) });
}

fn shape(kind: Bytes, text: Bytes) Bytes {
    if (std.mem.startsWith(u8, text, "ok ")) return "ok";
    if (std.mem.eql(u8, kind, "expand")) return "answer";
    const end = std.mem.findAny(u8, text, "\"'") orelse text.len;
    return text[0..@min(end, 60)];
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const shown = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 30;
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    const app = try core.App.open(std.heap.smp_allocator, init.io, args[2], .{});
    defer app.close();
    const snapshot = try app.collections();
    defer snapshot.release();

    var request: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer request.deinit();
    var seen: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var total: usize = 0;
    var wrong: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        if (line.len == 0) continue;
        _ = request.reset(.retain_capacity);
        const a = request.allocator();
        const case = try std.json.parseFromSliceLeaky(Case, a, line, .{});
        const env: Env = .{ .app = app, .arena = a, .snapshot = snapshot };
        const collection = snapshot.find(case.c).?;
        total += 1;
        const info = try requestInfo(env, case);
        const got = (if (std.mem.eql(u8, case.k, "list"))
            list(env, case, collection, info)
        else if (std.mem.eql(u8, case.k, "view"))
            view(env, case, collection, info)
        else
            expand(env, case, collection, info)) catch |err| try a.print("zig error {t}", .{err});
        // canAccessRecord gives no message: the texts of a rule's errors are compared by the list cases.
        const want = if (std.mem.eql(u8, case.k, "view") and std.mem.startsWith(u8, case.want, "err ")) "err" else case.want;
        if (std.mem.eql(u8, want, got)) continue;
        // When SQLite itself fails, both must fail; the API does not show what it said.
        if (std.mem.startsWith(u8, want, "err SQL logic error") and std.mem.startsWith(u8, got, "err ")) continue;
        wrong += 1;
        const key = try signature(a, case.k, case.want, got);
        const entry = try seen.getOrPut(arena, key);
        if (entry.found_existing) {
            entry.value_ptr.* += 1;
            continue;
        }
        entry.key_ptr.* = try arena.dupe(u8, key);
        entry.value_ptr.* = 1;
        if (seen.count() > shown) continue;
        std.debug.print("line {d}: {s} {s} auth={s} method={s} context={s}\n   filter {s}\n   sort {s} expand {?f}\n   body {s} query {f} headers {f}\n   go   {s}\n   zig  {s}\n", .{
            number,                                 case.k,                        case.c,
            case.auth,                              case.method,                   case.context,
            case.filter,                            case.sort,                     if (case.expand) |e| Joined{ .parts = e } else null,
            case.body,                              std.json.fmt(case.query, .{}), std.json.fmt(case.headers, .{}),
            case.want[0..@min(case.want.len, 500)], got[0..@min(got.len, 500)],
        });
    }
    for (seen.keys(), seen.values()) |key, count| std.debug.print("{d:6}  {s}\n", .{ count, key });
    std.debug.print("{d} of {d} differ\n", .{ wrong, total });
    if (wrong != 0) return error.Different;
}

const Joined = struct {
    parts: []const Bytes,

    pub fn format(joined: Joined, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (joined.parts) |part| try writer.print("{s} ", .{part});
    }
};
