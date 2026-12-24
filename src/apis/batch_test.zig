// Ported from: apis/batch_test.go (the time limit is tested with a clock of its own, not with sleeps)
const std = @import("std");
const testing = std.testing;
const batch = @import("batch.zig");
const hooks = @import("request_hooks.zig");
const scenarios = @import("testing.zig");
const Scenario = scenarios.ApiScenario;
const Fixture = scenarios.Fixture;
const records = @import("../core/record_query.zig");
const collections = @import("../core/collections.zig");
const Event = @import("../tools/router/Event.zig");
const Settings = @import("../core/settings_model.zig").Settings;
const Hook = @import("../tools/hook.zig").Hook;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Count = std.meta.Child(@FieldType(Scenario, "expected_events"));

fn publish(f: Fixture, change: *const fn (*Settings) void) !void {
    const app = f.db.app;
    var copy = try @import("../core/settings_query.zig").cloneCurrent(app, f.db.arena.allocator());
    change(&copy);
    app.shared.settings.publish(testing.io, try @import("../core/settings_model.zig").Snapshot.create(app.shared.gpa, &copy));
}

fn setUp(_: Fixture) anyerror!void {
}

fn settings(comptime change: fn (*Settings) void) *const fn (Fixture) anyerror!void {
    return struct {
        fn before(f: Fixture) anyerror!void {
            try setUp(f);
            try publish(f, change);
        }
    }.before;
}

fn disabled(s: *Settings) void {
    s.batch.enabled = false;
}
fn two(s: *Settings) void {
    s.batch.enabled = true;
    s.batch.max_requests = 2;
}
fn hundred(s: *Settings) void {
    s.batch.enabled = true;
    s.batch.max_requests = 100;
}
fn tiny(s: *Settings) void {
    s.batch.max_body_size = 10;
}

fn scenario(name: Bytes, body: Bytes, status: u10, content: []const Bytes, counts: []const Count) Scenario {
    return .{ .name = name, .method = "POST", .url = "/api/batch", .body = body, .expected_status = status, .expected_content = content, .expected_events = counts, .before = setUp };
}

fn count(comptime collection_name: Bytes, comptime filter: Bytes, comptime expected: usize) *const fn (Fixture, *Event) anyerror!void {
    return struct {
        fn after(f: Fixture, _: *Event) anyerror!void {
            const arena = f.db.arena.allocator();
            const c = try collections.findByNameOrId(f.db.app, arena, collection_name);
            const found = try records.findRecordsByFilter(f.db.app, arena, c, .{ .filter = filter });
            try testing.expectEqual(expected, found.len);
        }
    }.after;
}

fn exists(f: Fixture, collection_name: Bytes, id: Bytes) !bool {
    const arena = f.db.arena.allocator();
    const c = try collections.findByNameOrId(f.db.app, arena, collection_name);
    _ = records.findRecordById(f.db.app, arena, c, id) catch |err| switch (err) {
        error.NoRows => return false,
        else => return err,
    };
    return true;
}

const clients = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImdrMzkwcWVnczR5NDd3biIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoidjg1MXE0cjc5MHJoa25sIiwiZXhwIjoyNTI0NjA0NDYxLCJyZWZyZXNoYWJsZSI6dHJ1ZX0.0ONnm_BsvPRZyDNT31GN1CKUB6uQRxvVvQ-Wc9AZfG0";
const superuser = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InN5d2JoZWNuaDQ2cmhtMCIsInR5cGUiOiJhdXRoIiwiY29sbGVjdGlvbklkIjoicGJjXzMxNDI2MzU4MjMiLCJleHAiOjI1MjQ2MDQ0NjEsInJlZnJlc2hhYmxlIjp0cnVlfQ.UXgO3j-0BumcugrFjbd7j0M4MQvbrLggLlcu_YNGjoY";

const none = [_]Count{.{ .name = "*", .count = 0 }};

fn events(comptime names: []const Bytes, comptime counts: []const usize) [names.len + 1]Count {
    var result: [names.len + 1]Count = undefined; // Filled below.
    result[0] = .{ .name = "*", .count = 0 };
    for (result[1..], names, counts) |*to, name, n| to.* = .{ .name = name, .count = n };
    return result;
}

/// The model and record events of a write that succeeds, without those of validation and enrichment.
fn written(comptime operation: Bytes, comptime n: usize) [8]Count {
    return .{
        .{ .name = "OnModel" ++ operation, .count = n },
        .{ .name = "OnModel" ++ operation ++ "Execute", .count = n },
        .{ .name = "OnModelAfter" ++ operation ++ "Success", .count = n },
        .{ .name = "OnRecord" ++ operation, .count = n },
        .{ .name = "OnRecord" ++ operation ++ "Execute", .count = n },
        .{ .name = "OnRecordAfter" ++ operation ++ "Success", .count = n },
        .{ .name = "OnRecord" ++ operation ++ "Request", .count = n },
        .{ .name = "OnBatchRequest", .count = 1 },
    };
}

test "TestBatchRequest: refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var s = scenario("disabled", "", 403, &.{"\"data\":{}"}, &none);
    s.before = settings(disabled);
    try s.run();

    s = scenario("max requests", "{\"requests\":[{\"method\":\"GET\",\"url\":\"/test1\"},{\"method\":\"GET\",\"url\":\"/test2\"},{\"method\":\"GET\",\"url\":\"/test3\"}]}", 400, &.{ "\"data\":{", "\"requests\":{\"code\":\"validation_length_too_long\"" }, &none);
    s.before = settings(two);
    try s.run();

    const long: [2001]u8 = @splat('a');
    s = scenario("request validations", try a.print("{{\"requests\":[{{}},{{\"method\":\"GET\",\"url\":\"/valid\"}},{{\"method\":\"invalid\",\"url\":\"/valid\"}},{{\"method\":\"POST\",\"url\":\"{s}\"}}]}}", .{&long}), 400, &.{
        "\"data\":{",
        "\"requests\":{",
        "\"0\":{\"method\":{\"code\":\"validation_required\"",
        "\"2\":{\"method\":{\"code\":\"validation_in_invalid\"",
        "\"3\":{\"url\":{\"code\":\"validation_length_too_long\"",
    }, &none);
    s.not_expected_content = &.{"\"1\":"};
    s.before = settings(hundred);
    try s.run();

    try scenario("unknown action", "{\"requests\":[{\"method\":\"GET\",\"url\":\"/api/health\"}]}", 400, &.{ "\"data\":{", "\"requests\":{", "0\":{\"code\":\"batch_request_failed\"", "\"response\":{" }, &events(&.{"OnBatchRequest"}, &.{1})).run();

    s = scenario("body limit", "{\"requests\":[{\"method\":\"POST\",\"url\":\"/api/collections/demo5/records?expand=rel_one\",\"body\":{\"total\":9,\"rel_one\":\"qzaqccwrmva4o1n\"}}]}", 413, &.{"\"data\":{}"}, &none);
    s.headers = &.{.{ .key = "Authorization", .value = superuser }};
    s.before = settings(tiny);
    try s.run();
}

test "TestBatchRequest: creates" {
    var s = scenario("2 successful and 1 failed", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch1\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch2\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"\"}}]}", 400, &.{ "\"data\":{", "\"response\":{", "\"2\":{\"code\":\"batch_request_failed\"", "\"response\":{\"data\":{\"title\":{\"code\":\"validation_required\"" }, &events(&.{
        "OnBatchRequest", "OnRecordCreateRequest", "OnModelCreate",            "OnModelCreateExecute", "OnModelAfterCreateError", "OnModelValidate",
        "OnRecordCreate", "OnRecordCreateExecute", "OnRecordAfterCreateError", "OnRecordValidate",     "OnRecordEnrich",
    }, &.{ 1, 3, 3, 2, 3, 3, 3, 2, 3, 3, 2 }));
    s.not_expected_content = &.{ "\"0\":", "\"1\":" };
    s.after = count("demo2", "title~\"batch\"", 0);
    try s.run();

    s = scenario("4 successful", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch1\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch2\"}}," ++
        "{\"method\":\"PUT\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch3\"}}," ++
        "{\"method\":\"PUT\",\"url\":\"/api/collections/demo2/records?fields=*,id:excerpt(4,true)\",\"body\":{\"id\":\"achvryl401bhse3\",\"title\":\"batch4\"}}]}", 200, &.{
        "\"title\":\"batch1\"", "\"title\":\"batch2\"", "\"title\":\"batch3\"", "\"title\":\"batch4\"", "\"id\":\"achv...\"",
        "\"active\":false",     "\"active\":true",      "\"status\":200",       "\"body\":{",
    }, &(written("Create", 3) ++ [_]Count{
        .{ .name = "*", .count = 0 },                     .{ .name = "OnModelValidate", .count = 4 },            .{ .name = "OnRecordValidate", .count = 4 },
        .{ .name = "OnRecordEnrich", .count = 4 },        .{ .name = "OnRecordUpdateRequest", .count = 1 },      .{ .name = "OnModelUpdate", .count = 1 },
        .{ .name = "OnModelUpdateExecute", .count = 1 },  .{ .name = "OnModelAfterUpdateSuccess", .count = 1 },  .{ .name = "OnRecordUpdate", .count = 1 },
        .{ .name = "OnRecordUpdateExecute", .count = 1 }, .{ .name = "OnRecordAfterUpdateSuccess", .count = 1 },
    }));
    s.after = count("demo2", "title~\"batch\"", 4);
    try s.run();
}

const mixed = "{\"requests\":[" ++
    "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch_create\"},\"headers\":{\"Authorization\":\"ignored\"}}," ++
    "{\"method\":\"DELETE\",\"url\":\"/api/collections/demo2/records/achvryl401bhse3\",\"headers\":{\"Authorization\":\"ignored\"}}," ++
    "{\"method\":\"PATCH\",\"url\":\"/api/collections/demo3/records/1tmknxy2868d869\",\"body\":{\"title\":\"batch_update\"},\"headers\":{\"Authorization\":\"ignored\"}}]}";

fn mixedDone(f: Fixture, e: *Event) anyerror!void {
    try count("demo2", "title=\"batch_create\"", 1)(f, e);
    try count("demo3", "title=\"batch_update\"", 1)(f, e);
    try testing.expect(!try exists(f, "demo2", "achvryl401bhse3"));
}

const mixed_events = written("Create", 1) ++ written("Delete", 1)[0..7].* ++ written("Update", 1)[0..7].* ++ [_]Count{
    .{ .name = "*", .count = 0 },
    .{ .name = "OnModelValidate", .count = 2 },
    .{ .name = "OnRecordValidate", .count = 2 },
    .{ .name = "OnRecordEnrich", .count = 2 },
};

test "TestBatchRequest: mixed writes" {
    var s = scenario("non-superuser rule failure", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch_create\"}}," ++
        "{\"method\":\"DELETE\",\"url\":\"/api/collections/demo2/records/achvryl401bhse3\"}," ++
        "{\"method\":\"PATCH\",\"url\":\"/api/collections/demo3/records/1tmknxy2868d869\",\"body\":{\"title\":\"batch_update\"}}]}", 400, &.{ "\"data\":{", "\"requests\":{", "\"2\":{\"code\":\"batch_request_failed\"", "\"response\":{" }, &events(&.{
        "OnBatchRequest",           "OnModelCreate",            "OnModelCreateExecute",  "OnModelAfterCreateError", "OnModelDelete",
        "OnModelDeleteExecute",     "OnModelAfterDeleteError",  "OnModelValidate",       "OnRecordCreateRequest",   "OnRecordCreate",
        "OnRecordCreateExecute",    "OnRecordAfterCreateError", "OnRecordDeleteRequest", "OnRecordDelete",          "OnRecordDeleteExecute",
        "OnRecordAfterDeleteError", "OnRecordEnrich",           "OnRecordValidate",
    }, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 }));
    s.not_expected_content = &.{ "\"0\":", "\"1\":" };
    s.after = struct {
        fn after(f: Fixture, e: *Event) anyerror!void {
            try count("demo2", "title=\"batch_create\"", 0)(f, e);
            try count("demo3", "title=\"batch_update\"", 0)(f, e);
            try testing.expect(try exists(f, "demo2", "achvryl401bhse3"));
        }
    }.after;
    try s.run();

    s = scenario("superuser rule failure", "{\"requests\":[" ++
        "{\"method\":\"DELETE\",\"url\":\"/api/collections/demo2/records/achvryl401bhse3\",\"headers\":{\"Authorization\":\"ignored\"}}," ++
        "{\"method\":\"PATCH\",\"url\":\"/api/collections/demo3/records/1tmknxy2868d869\",\"body\":{\"title\":\"batch_update\"},\"headers\":{\"Authorization\":\"ignored\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/_superusers/records\",\"body\":{\"email\":\"test_batch@example.com\",\"password\":\"1234567890\"}}]}", 400, &.{ "\"data\":{", "\"requests\":{", "\"2\":{\"code\":\"batch_request_failed\"", "403" }, &events(&.{
        "OnBatchRequest",           "OnModelUpdate",            "OnModelUpdateExecute",  "OnModelAfterUpdateError", "OnModelDelete",
        "OnModelDeleteExecute",     "OnModelAfterDeleteError",  "OnModelValidate",       "OnRecordUpdateRequest",   "OnRecordUpdate",
        "OnRecordUpdateExecute",    "OnRecordAfterUpdateError", "OnRecordDeleteRequest", "OnRecordDelete",          "OnRecordDeleteExecute",
        "OnRecordAfterDeleteError", "OnRecordEnrich",           "OnRecordValidate",
    }, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 }));
    s.headers = &.{.{ .key = "Authorization", .value = clients }};
    s.not_expected_content = &.{ "\"0\":", "\"1\":" };
    s.after = struct {
        fn after(f: Fixture, e: *Event) anyerror!void {
            try testing.expect(try exists(f, "demo2", "achvryl401bhse3"));
            try count("demo3", "title=\"batch_update\"", 0)(f, e);
            try count("_superusers", "email=\"test_batch@example.com\"", 0)(f, e);
        }
    }.after;
    try s.run();

    for ([_]Bytes{ clients, superuser }) |token| {
        s = scenario("success", mixed, 200, &.{ "\"title\":\"batch_create\"", "\"title\":\"batch_update\"", "\"status\":200", "\"status\":204", "\"body\":{", "\"body\":null" }, &mixed_events);
        s.headers = &.{.{ .key = "Authorization", .value = token }};
        s.after = mixedDone;
        try s.run();
    }
}

test "TestBatchRequest: cascade delete and update" {
    var s = scenario("cascade", "{\"requests\":[" ++
        "{\"method\":\"DELETE\",\"url\":\"/api/collections/demo3/records/1tmknxy2868d869\"}," ++
        "{\"method\":\"DELETE\",\"url\":\"/api/collections/demo3/records/mk5fmymtx4wsprk\"}]}", 200, &.{ "\"status\":204", "\"body\":null" }, &events(&.{
        "OnBatchRequest",        "OnModelDelete",              "OnModelDeleteExecute",       "OnModelAfterDeleteSuccess",
        "OnModelUpdate",         "OnModelUpdateExecute",       "OnModelAfterUpdateSuccess",  "OnRecordDeleteRequest",
        "OnRecordDelete",        "OnRecordDeleteExecute",      "OnRecordAfterDeleteSuccess", "OnRecordUpdate",
        "OnRecordUpdateExecute", "OnRecordAfterUpdateSuccess",
    }, &.{ 1, 3, 3, 3, 5, 5, 5, 2, 3, 3, 3, 5, 5, 5 }));
    s.headers = &.{.{ .key = "Authorization", .value = superuser }};
    s.not_expected_content = &.{ "\"status\":200", "\"body\":{" };
    s.after = struct {
        fn after(f: Fixture, _: *Event) anyerror!void {
            for ([_]Bytes{ "1tmknxy2868d869", "mk5fmymtx4wsprk", "qzaqccwrmva4o1n" }) |id| try testing.expect(!try exists(f, "demo2", id));
        }
    }.after;
    try s.run();
}

/// A clock that a hook moves on.
var ticks: i64 = 0;

fn readTicks(_: ?*anyopaque, _: std.Io) std.Io.Timestamp {
    return .{ .nanoseconds = ticks * std.time.ns_per_ms };
}

/// Go sleeps 600 ms in each request with a limit of 1 s.
fn slow(f: Fixture) anyerror!void {
    try setUp(f);
    ticks = 0;
    _ = try f.hooks.on_batch_request.bind(.{ .call = struct {
        fn call(_: ?*anyopaque, e: *hooks.Batch, chain: *Hook(hooks.Batch).Chain) anyerror!void {
            e.timeout = .fromSeconds(1);
            e.clock = .{ .read = readTicks };
            try chain.next();
        }
    }.call });
    _ = try f.hooks.on_record_create_request.bind(.{ .call = struct {
        fn call(_: ?*anyopaque, _: *hooks.Single, chain: *Hook(hooks.Single).Chain) anyerror!void {
            ticks += 600;
            try chain.next();
        }
    }.call });
}

test "TestBatchRequest: transaction timeout" {
    // The second request is saved before the limit is looked at, so that the model events of Go, which has
    // not got that far when it answers, are not compared.
    var s = scenario("timeout", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch1\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"batch2\"}}]}", 400, &.{"\"data\":{}"}, &.{
        .{ .name = "OnBatchRequest", .count = 1 },
        .{ .name = "OnRecordCreateRequest", .count = 2 },
    });
    s.headers = &.{.{ .key = "Authorization", .value = superuser }};
    s.before = slow;
    s.after = count("demo2", "title~\"batch\"", 0);
    try s.run();
}

/// The multipart body of Go's test: the payload and four small files.
fn multipart(arena: Allocator) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("--b\r\nContent-Disposition: form-data; name=\"@jsonPayload\"\r\n\r\n" ++
        "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo3/records\",\"body\":{\"title\":\"batch1\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo3/records\",\"body\":{\"title\":\"batch2\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo3/records\",\"body\":{\"title\":\"batch3\"}}," ++
        "{\"method\":\"PATCH\",\"url\":\"/api/collections/demo3/records/lcl9d87w22ml6jy\",\"body\":{\"files-\":\"test_FLurQTgrY8.txt\"}}]}\r\n");
    for ([_]Bytes{ "requests.0.files", "requests.0.files", "requests.0.files", "requests[2].files" }) |name| {
        try w.print("--b\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"tmpfile.txt\"\r\nContent-Type: application/octet-stream\r\n\r\ntest\r\n", .{name});
    }
    try w.writeAll("--b--\r\n");
    return out.written();
}

test "TestBatchRequest: multipart with files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var s = scenario("files", try multipart(arena_state.allocator()), 200, &.{
        "\"title\":\"batch1\"",               "\"title\":\"batch2\"", "\"title\":\"batch3\"", "\"id\":\"lcl9d87w22ml6jy\"",
        "\"files\":[\"300_UhLKX91HVb.png\"]", "\"tmpfile_",           "\"status\":200",       "\"body\":{",
    }, &(written("Create", 3) ++ written("Update", 1)[0..7].* ++ [_]Count{
        .{ .name = "*", .count = 0 },
        .{ .name = "OnModelValidate", .count = 4 },
        .{ .name = "OnRecordValidate", .count = 4 },
        .{ .name = "OnRecordEnrich", .count = 4 },
    }));
    s.headers = &.{ .{ .key = "Authorization", .value = clients }, .{ .key = "Content-Type", .value = "multipart/form-data; boundary=b" } };
    s.after = struct {
        fn after(f: Fixture, _: *Event) anyerror!void {
            const arena = f.db.arena.allocator();
            const c = try collections.findByNameOrId(f.db.app, arena, "demo3");
            for ([_]Bytes{ "batch1", "batch2", "batch3" }, [_]usize{ 3, 0, 1 }) |title, files| {
                const record = try records.findFirstRecordByData(f.db.app, arena, c, "title", .{ .text = title });
                try testing.expectEqual(files, (try record.getStringSlice("files")).len);
            }
            const changed = try records.findRecordById(f.db.app, arena, c, "lcl9d87w22ml6jy");
            try testing.expectEqual(1, (try changed.getStringSlice("files")).len);
        }
    }.after;
    try s.run();
}

test "TestBatchRequest: expand" {
    var s = scenario("expand", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo5/records?expand=rel_one\",\"body\":{\"total\":9,\"rel_one\":\"qzaqccwrmva4o1n\"}}," ++
        "{\"method\":\"PATCH\",\"url\":\"/api/collections/demo5/records/qjeql998mtp1azp?expand=rel_many\",\"body\":{\"total\":10}}]}", 200, &.{
        "\"body\":{",              "\"id\":\"qjeql998mtp1azp\"", "\"id\":\"qzaqccwrmva4o1n\"", "\"id\":\"i9naidtvr6qsgb4\"",
        "\"expand\":{\"rel_one\"", "\"expand\":{\"rel_many\"",
    }, &(written("Create", 1) ++ written("Update", 1)[0..7].* ++ [_]Count{
        .{ .name = "*", .count = 0 },
        .{ .name = "OnModelValidate", .count = 2 },
        .{ .name = "OnRecordValidate", .count = 2 },
        .{ .name = "OnRecordEnrich", .count = 5 },
    }));
    s.headers = &.{.{ .key = "Authorization", .value = superuser }};
    try s.run();
}

var order: [8]u8 = undefined;
var order_len: usize = 0;

fn mark(byte: u8) void {
    order[order_len] = byte;
    order_len += 1;
}

fn nested(f: Fixture) anyerror!void {
    order_len = 0;
    _ = try f.hooks.on_record_create_request.bind(.{ .call = struct {
        fn call(_: ?*anyopaque, e: *hooks.Single, chain: *Hook(hooks.Single).Chain) anyerror!void {
            const title = e.record.getRaw("title").text;
            mark(title[title.len - 1]);
            try chain.next();
            mark(title[title.len - 1]);
        }
    }.call });
}

fn expectOrder(_: Fixture, _: *Event) anyerror!void {
    try testing.expectEqualStrings("123321", order[0..order_len]);
}

test "a request of a batch runs inside the hooks of the one before it" {
    var s = scenario("nesting", "{\"requests\":[" ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"nest1\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"nest2\"}}," ++
        "{\"method\":\"POST\",\"url\":\"/api/collections/demo2/records\",\"body\":{\"title\":\"nest3\"}}]}", 200, &.{"\"status\":200"}, &.{});
    s.headers = &.{.{ .key = "Authorization", .value = superuser }};
    s.before = nested;
    s.after = expectOrder;
    try s.run();
}
