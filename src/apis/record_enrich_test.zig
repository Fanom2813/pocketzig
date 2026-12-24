// Partial port of: apis/record_helpers_test.go (only TestEnrichRecords and TestHiddenRelationEnrichExpand)
const std = @import("std");
const zio = @import("zio");
const record_enrich = @import("record_enrich.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const collections = @import("../core/collections.zig");
const record_query = @import("../core/record_query.zig");
const RequestInfo = @import("../core/request_info.zig");
const Record = @import("../core/Record.zig");
const TestApp = @import("../core/test_app.zig").TestApp;
const testing = std.testing;
const Bytes = []const u8;

const RecordEnrichHook = events.RecordEnrichHook;

fn addCustomField(_: ?*anyopaque, e: *events.RecordEnrichEvent, chain: *RecordEnrichHook.Chain) anyerror!void {
    e.record.export_custom = true;
    try e.record.set("customField", .{ .text = "123" });
    return chain.next();
}

const Auth = enum { guest, user, superuser };

fn authRecord(t: *TestApp, auth: Auth) !?*Record {
    const name: Bytes = switch (auth) {
        .guest => return null,
        .user => "users",
        .superuser => "_superusers",
    };
    return try record_query.findAuthRecordByEmail(t.app, t.arena.allocator(), try t.collection(name), "test@example.com");
}

fn setViewRule(t: *TestApp, name: Bytes, rule: Bytes) !void {
    const arena = t.arena.allocator();
    const collection = try collections.findByNameOrId(t.app, arena, name);
    collection.view_rule = rule;
    var failure: events.Failure = .{};
    try db.save(t.app, arena, .{ .collection = collection }, &failure);
}

fn toJson(arena: std.mem.Allocator, records: []const *Record) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte('[');
    for (records, 0..) |record, i| {
        if (i > 0) try out.writer.writeByte(',');
        try record.writeJson(&out.writer);
    }
    try out.writer.writeByte(']');
    return out.written();
}

const Scenario = struct {
    name: Bytes,
    auth: Auth = .guest,
    collection: Bytes,
    ids: []const Bytes,
    query_expand: Bytes = "",
    default_expands: []const Bytes = &.{},
    expected: []const Bytes,
    not_expected: []const Bytes = &.{},
};

const users_ids: []const Bytes = &.{ "4q1xlclmfloku33", "bgs820n361vj1qd" };
const nologin_ids: []const Bytes = &.{ "dc49k6jgejn40h3", "oos036e9xvqeexy" };
const demo1_ids: []const Bytes = &.{ "al1h9ijdeojtsjy", "84nmscqy84lsi1t" };
const demo5_ids: []const Bytes = &.{ "la4y2w4o98acwuj", "qjeql998mtp1azp" };

test "EnrichRecords" {
    for ([_]Scenario{
        .{
            .name = "[emailVisibility] guest",
            .collection = "users",
            .ids = users_ids,
            .expected = &.{ "\"customField\":\"123\"", "\"test3@example.com\"" },
            .not_expected = &.{"\"test@example.com\""},
        },
        .{
            .name = "[emailVisibility] owner",
            .auth = .user,
            .collection = "users",
            .ids = users_ids,
            .expected = &.{ "\"customField\":\"123\"", "\"test3@example.com\"", "\"test@example.com\"" },
        },
        .{
            .name = "[emailVisibility] manager",
            .auth = .user,
            .collection = "nologin",
            .ids = nologin_ids,
            .expected = &.{ "\"customField\":\"123\"", "\"test3@example.com\"", "\"test@example.com\"" },
        },
        .{
            .name = "[emailVisibility] superuser",
            .auth = .superuser,
            .collection = "nologin",
            .ids = nologin_ids,
            .expected = &.{ "\"customField\":\"123\"", "\"test3@example.com\"", "\"test@example.com\"" },
        },
        .{
            .name = "[emailVisibility + expand] recursive auth rule checks (regular user)",
            .auth = .user,
            .collection = "demo1",
            .ids = demo1_ids,
            .default_expands = &.{"rel_many"},
            .expected = &.{ "\"customField\":\"123\"", "\"expand\":{\"rel_many\"", "\"expand\":{}", "\"test@example.com\"" },
            .not_expected = &.{ "\"id\":\"bgs820n361vj1qd\"", "\"id\":\"oap640cot4yru2s\"" },
        },
        .{
            .name = "[emailVisibility + expand] recursive auth rule checks (superuser)",
            .auth = .superuser,
            .collection = "demo1",
            .ids = demo1_ids,
            .default_expands = &.{"rel_many"},
            .expected = &.{
                "\"customField\":\"123\"",       "\"test@example.com\"",     "\"expand\":{\"rel_many\"",
                "\"id\":\"bgs820n361vj1qd\"",    "\"id\":\"4q1xlclmfloku33\"", "\"id\":\"oap640cot4yru2s\"",
            },
            .not_expected = &.{"\"expand\":{}"},
        },
        .{
            .name = "[expand] guest (query)",
            .collection = "users",
            .ids = users_ids,
            .query_expand = "rel",
            .expected = &.{ "\"customField\":\"123\"", "\"expand\":{\"rel\"", "\"id\":\"llvuca81nly1qls\"", "\"id\":\"0yxhwia2amd8gec\"" },
            .not_expected = &.{"\"expand\":{}"},
        },
        .{
            .name = "[expand] guest (default expands)",
            .collection = "users",
            .ids = users_ids,
            .default_expands = &.{"rel"},
            .expected = &.{ "\"customField\":\"123\"", "\"expand\":{\"rel\"", "\"id\":\"llvuca81nly1qls\"", "\"id\":\"0yxhwia2amd8gec\"" },
        },
        .{
            .name = "[expand] @request.context=expand check",
            .collection = "demo5",
            .ids = demo5_ids,
            .query_expand = "rel_one",
            .default_expands = &.{"rel_many"},
            .expected = &.{
                "\"customField\":\"123\"", "\"expand\":{}",              "\"expand\":{\"",
                "\"rel_many\":[{",         "\"rel_one\":{",              "\"id\":\"i9naidtvr6qsgb4\"",
                "\"id\":\"qzaqccwrmva4o1n\"",
            },
        },
    }) |s| {
        errdefer std.debug.print("{s}\n", .{s.name});
        var t: TestApp = try .init();
        defer t.deinit();
        const arena = t.arena.allocator();
        // Only related records that are fetched for an expand may then be seen.
        if (std.mem.eql(u8, s.collection, "demo5")) try setViewRule(&t, "demo4", "@request.context = 'expand'");
        const loaded = try record_query.findRecordsByIds(t.app, arena, try t.collection(s.collection), s.ids);
        const records = try arena.alloc(*Record, loaded.len);
        for (records, loaded) |*to, record| to.* = try record.fresh();
        _ = try t.app.hooks().on_record_enrich.bind(.{ .call = addCustomField });

        const snapshot = try t.app.collections();
        defer snapshot.release();
        const info: RequestInfo = .{
            .auth = try authRecord(&t, s.auth),
            .query = &.{.{ .name = "expand", .value = s.query_expand }},
        };
        try record_enrich.enrichRecords(.{ .app = t.app, .arena = arena, .collections = snapshot, .request_info = &info }, records, s.default_expands);

        const raw = try toJson(arena, records);
        errdefer std.debug.print("{s}\n", .{raw});
        for (s.expected) |part| try testing.expect(std.mem.find(u8, raw, part) != null);
        for (s.not_expected) |part| try testing.expect(std.mem.find(u8, raw, part) == null);
    }
}

test "HiddenRelationEnrichExpand" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    {
        const demo4 = try collections.findByNameOrId(t.app, arena, "demo4");
        const index = demo4.indexOf("self_rel_one") orelse return error.MissingField;
        demo4.fields.items()[index].relation.hidden = true;
        var failure: events.Failure = .{};
        try db.save(t.app, arena, .{ .collection = demo4 }, &failure);
    }
    const snapshot = try t.app.collections();
    defer snapshot.release();

    for ([_]struct { Auth, Bytes, bool }{
        .{ .user, "self_rel_one", false },
        .{ .superuser, "self_rel_one", true },
        .{ .user, "demo4_via_self_rel_one", false },
        .{ .superuser, "demo4_via_self_rel_one", true },
    }) |s| {
        errdefer std.debug.print("{t} {s}\n", .{ s[0], s[1] });
        const info: RequestInfo = .{
            .auth = try authRecord(&t, s[0]),
            .query = &.{.{ .name = "expand", .value = s[1] }},
        };
        const record = try record_query.findRecordById(t.app, arena, snapshot.find("demo4").?, "qzaqccwrmva4o1n");
        try record_enrich.enrichRecord(.{ .app = t.app, .arena = arena, .collections = snapshot, .request_info = &info }, record, &.{});
        var out: std.Io.Writer.Allocating = .init(arena);
        try record.writeJson(&out.writer);
        const marker = try arena.print("\"expand\":{{\"{s}\":", .{s[1]});
        try testing.expectEqual(s[2], std.mem.find(u8, out.written(), marker) != null);
    }
}

const Order = struct {
    steps: std.ArrayList(u8) = .empty,
    arena: std.mem.Allocator,

    fn handler(ptr: ?*anyopaque, e: *events.RecordEnrichEvent, chain: *RecordEnrichHook.Chain) anyerror!void {
        const order: *Order = @ptrCast(@alignCast(ptr.?));
        const kind: u8 = if (std.mem.eql(u8, e.record.collection.name, "users")) 'u' else 'r';
        try order.steps.append(order.arena, kind);
        try chain.next();
        // After all records went through, and the expands are there.
        try order.steps.append(order.arena, std.ascii.toUpper(kind));
        if (kind == 'u') try testing.expect(e.record.expanded != null);
    }
};

test "the enrich hooks of a list are nested around the expands, and expanded records have their own" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const records = try record_query.findRecordsByIds(t.app, arena, try t.collection("users"), users_ids);
    var order: Order = .{ .arena = arena };
    _ = try t.app.hooks().on_record_enrich.bind(.{ .ctx = &order, .call = Order.handler });
    const snapshot = try t.app.collections();
    defer snapshot.release();
    const info: RequestInfo = .{ .query = &.{.{ .name = "expand", .value = "rel" }} };
    try record_enrich.enrichRecords(.{ .app = t.app, .arena = arena, .collections = snapshot, .request_info = &info }, records, &.{});
    const steps = order.steps.items;
    try testing.expectStringStartsWith(steps, "uur");
    try testing.expectStringEndsWith(steps, "RUU");
}

/// Counts what a list's hooks do, and how deep they are inside each other.
const Deep = struct {
    before: usize = 0,
    after: usize = 0,
    depth: usize = 0,
    deepest: usize = 0,
    /// The call, counted from 1, that does not call `next`.
    stop_at: usize = 0,

    fn handler(ptr: ?*anyopaque, e: *events.RecordEnrichEvent, chain: *RecordEnrichHook.Chain) anyerror!void {
        const deep: *Deep = @ptrCast(@alignCast(ptr.?));
        deep.before += 1;
        if (deep.before == deep.stop_at) return;
        deep.depth += 1;
        defer deep.depth -= 1;
        deep.deepest = @max(deep.deepest, deep.depth);
        e.record.export_custom = true;
        try chain.next();
        deep.after += 1;
    }
};

fn enrichMany(t: *TestApp, records: []const *Record) anyerror!void {
    const snapshot = try t.app.collections();
    defer snapshot.release();
    const info: RequestInfo = .{};
    try record_enrich.enrichRecords(.{ .app = t.app, .arena = t.arena.allocator(), .collections = snapshot, .request_info = &info }, records, &.{});
}

fn onFiber(stack: usize, t: *TestApp, records: []const *Record) !void {
    const runtime = try zio.Runtime.init(testing.allocator, .{ .executors = .exact(1), .stack_pool = .{ .maximum_size = stack, .committed_size = 64 << 10 } });
    defer runtime.deinit();
    var task = try runtime.io().concurrent(enrichMany, .{ t, records });
    try task.await(runtime.io());
}

test "the enrich hooks of long lists do not outgrow a fiber's stack" {
    var t: TestApp = try .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const found = try record_query.findRecordsByIds(t.app, arena, try t.collection("users"), users_ids);
    var deep: Deep = .{};
    _ = try t.app.hooks().on_record_enrich.bind(.{ .ctx = &deep, .call = Deep.handler });
    for ([_]usize{ 1000, 5000 }) |count| {
        const records = try arena.alloc(*Record, count);
        for (records, 0..) |*record, i| record.* = found[i % found.len];
        for ([_]usize{ 2 << 20, 8 << 20 }) |stack| {
            deep = .{};
            try onFiber(stack, &t, records);
            try testing.expectEqual(count, deep.before);
            try testing.expectEqual(count, deep.after);
            try testing.expect(deep.deepest > 1 and deep.deepest <= count);
            // 5000 levels do not fit in what 2 MiB leave.
            if (stack == 2 << 20 and count == 5000) try testing.expect(deep.deepest < count);
            // A handler that does not go on ends the walk where nothing is nested too.
            deep = .{ .stop_at = count - 1 };
            try onFiber(stack, &t, records);
            try testing.expectEqual(count - 1, deep.before);
        }
        // Without a fiber the levels are counted.
        deep = .{};
        try enrichMany(&t, records);
        try testing.expectEqual(count, deep.after);
        try testing.expectEqual(64, deep.deepest);
    }
}
