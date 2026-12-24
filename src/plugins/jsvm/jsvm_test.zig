// Partial port of: plugins/jsvm/binds_test.go (of BindCore: Sleep, ToString, ToBytes, ReaderToString,
// Context, TimeoutContext, Cookie, SubscriptionMessage, Command, RequestInfo, Middleware, Record, Unmarshal, Collection,
// FieldsList, Field, NamedFields, Timezone, DateTime, ValidationError; TestBindDbx, the security tests,
// TestBindCoreCount, TestBindCoreMailerMessage, TestBindForms, TestCronBindsCount, TestBindApisErrors, the DynamicModel and ArrayOf tests, TestBindFilepathCount, TestBindOSCount, TestHooksBinds)
// Partial port of: plugins/jsvm/mapper_test.go (no mapper: the names of the methods are written out in bindings.zig)
const std = @import("std");
const zio = @import("zio");
const jsvm = @import("jsvm.zig");
const TestApp = @import("../../core/test_app.zig").TestApp;
const record_query = @import("../../core/record_query.zig");
const db = @import("../../core/db.zig");
const events = @import("../../core/events.zig");
const testing = std.testing;
const Record = @import("../../core/Record.zig");
const Bytes = []const u8;
const record_enrich = @import("../../apis/record_enrich.zig");
const RequestInfo = @import("../../core/request_info.zig");

/// An app with the given files as its hooks dir, which is inside the test's temporary one.
const Fixture = struct {
    t: TestApp,
    plugin: jsvm.Plugin,

    fn init(f: *Fixture, files: []const [2]Bytes) !void {
        f.t = try .init();
        errdefer f.t.deinit();
        try f.t.tmp.dir.createDirPath(testing.io, "pb_hooks/node_modules/pkg/lib");
        for (files) |file| try f.t.tmp.dir.writeFile(testing.io, .{ .sub_path = try f.t.arena.allocator().print("pb_hooks/{s}", .{file[0]}), .data = file[1] });
        const dir = try f.t.arena.allocator().print(".zig-cache/tmp/{s}/pb_hooks", .{f.t.tmp.sub_path});
        var diagnostic: Bytes = "";
        defer testing.allocator.free(diagnostic);
        f.plugin.init(testing.allocator, f.t.app, .{ .hooks_dir = dir, .diagnostic = &diagnostic }) catch |err| {
            std.debug.print("{s}\n", .{diagnostic});
            return err;
        };
    }

    fn deinit(f: *Fixture) void {
        f.plugin.deinit();
        f.t.deinit();
    }

    fn save(f: *Fixture, collection: Bytes, field: Bytes, value: Bytes, failure: *events.Failure) !void {
        const arena = f.t.arena.allocator();
        const found = try f.t.collection(collection);
        const records = try record_query.findRecordsByFilter(f.t.app, arena, found, .{ .filter = "1=1", .limit = 1 });
        try records[0].set(field, .{ .text = value });
        try db.save(f.t.app, arena, .{ .record = records[0] }, failure);
    }
};

/// Fails in the hook when a check of the script fails, so that the message is in `failure`.
const checks_hook =
    \\onRecordUpdate((e) => {
    \\    function check(name, got, expected) {
    \\        if (got !== expected) throw new Error(name + ": expected " + expected + ", got " + got)
    \\    }
    \\    // TestBindCoreRecord
    \\    const collection = e.app.findCollectionByNameOrId("users")
    \\    check("empty", new Record(collection).email(), "")
    \\    const made = new Record(collection, { email: "test@example.com" })
    \\    check("collection", made.collection().name, "users")
    \\    check("email", made.email(), "test@example.com")
    \\    check("isNew", made.isNew(), true)
    \\
    \\    // TestBindCoreToString
    \\    const scenarios = [[null, ""], ["test", "test"], [-12.4, "-12.4"], [true, "true"], [[1, 2, 3], "[1,2,3]"], [{ test: 123 }, '{"test":123}']]
    \\    for (const [value, expected] of scenarios) check("toString", toString(value), expected)
    \\
    \\    // TestBindCoreSleep, without the clock
    \\    sleep(1)
    \\
    \\    // TestBindCoreDateTime, without time zones
    \\    check("now", new DateTime().isZero(), false)
    \\    check("empty date", new DateTime("").isZero(), false)
    \\    check("date", new DateTime("2023-01-01 00:00:00.000Z").string(), "2023-01-01 00:00:00.000Z")
    \\    check("offset", new DateTime("2025-10-26 01:00:00 +0200").string(), "2025-10-25 23:00:00.000Z")
    \\
    \\    // Values of a record.
    \\    const record = e.record
    \\    check("string", record.getString("text"), "update")
    \\    check("get", record.get("text"), "update")
    \\    check("unknown", record.get("nothing"), null)
    \\    check("id", record.id, record.get("id"))
    \\    record.set("nothing", { a: [1, 2] })
    \\    check("custom", JSON.stringify(record.get("nothing")), '{"a":[1,2]}')
    \\    record.set("select_many", ["optionA", "optionB"])
    \\    check("list", record.get("select_many").join(), "optionA,optionB")
    \\    record.set("select_many-", "optionA")
    \\    check("modifier", record.getStringSlice("select_many").join(), "optionB")
    \\    record.set("number", 5)
    \\    check("number", record.get("number"), 5)
    \\    record.set("datetime", new Date(1700000000000))
    \\    check("date value", record.get("datetime").string(), "2023-11-14 22:13:20.000Z")
    \\    record.set("json", { b: 1, list: [true] })
    \\    const raw = record.get("json")
    \\    check("json", raw.string(), '{"b":1,"list":[true]}')
    \\    check("json stringify", JSON.stringify(raw), '{"b":1,"list":[true]}')
    \\    check("json string", record.getString("json"), '{"b":1,"list":[true]}')
    \\    const exported = JSON.parse(JSON.stringify(record))
    \\    check("export", exported.text, "update")
    \\    check("publicExport", record.publicExport().collectionName, "demo1")
    \\    check("fields", e.record.collection().fields.map(f => f.name).includes("text"), true)
    \\
    \\    // $app
    \\    check("find", $app.findRecordById("demo1", record.id).id, record.id)
    \\    check("by data", $app.findFirstRecordByData("demo1", "id", record.id).id, record.id)
    \\    check("by filter", $app.findRecordsByFilter("demo1", "id = {:id}", "", 10, 0, { id: record.id }).length, 1)
    \\    check("count", $app.countRecords("demo2") > 0, true)
    \\    let missing = ""
    \\    try { $app.findRecordById("demo1", "nothing") } catch (err) { missing = err.message }
    \\    check("missing", missing, "sql: no rows in result set")
    \\    check("security", $security.sha256("a").length, 64)
    \\    check("random", $security.randomString(10).length, 10)
    \\    e.next()
    \\}, "demo1")
;

test "records, dates, helpers and $app in a hook" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "checks.pb.js", checks_hook }});
    defer f.deinit();
    var failure: events.Failure = .{};
    f.save("demo1", "text", "update", &failure) catch |err| {
        std.debug.print("{s}\n{any}\n", .{ failure.message, failure.errors.entries.items });
        return err;
    };
}

test "TestHooksBinds: order, tags, stopping and errors" {
    var f: Fixture = undefined;
    // The handlers of Go's test. They count in `text` and `title` what Go counts in `result.called`.
    try f.init(&.{.{
        "a.pb.js",
        \\onModelUpdate((e) => { e.next() }, "demo1")
        \\onModelUpdate((e) => { throw new Error("example") }, "demo1")
        \\onModelUpdate((e) => { e.model.set("title", e.model.get("title") + "a"); e.next() }, "demo2")
        \\onModelUpdate((e) => { e.model.set("title", e.model.get("title") + "b"); e.next() }, "demo2")
        \\onModelUpdate((e) => { if (e.model.get("title").startsWith("stop")) return; e.next() }, "demo2")
        \\onModelUpdate((e) => { e.model.set("title", e.model.get("title") + "c"); e.next() }, "demo2")
    }});
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    const records = try record_query.findRecordsByFilter(f.t.app, arena, demo2, .{ .limit = 1 });
    var failure: events.Failure = .{};
    try records[0].set("title", .{ .text = "update" });
    try db.save(f.t.app, arena, .{ .record = records[0] }, &failure);
    try testing.expectEqualStrings("updateabc", try records[0].getString("title"));
    try records[0].set("title", .{ .text = "stop" });
    try db.save(f.t.app, arena, .{ .record = records[0] }, &failure);
    const stored = try record_query.findRecordById(f.t.app, arena, demo2, records[0].id);
    try testing.expectEqualStrings("updateabc", try stored.getString("title"));

    try testing.expectError(error.Script, f.save("demo1", "text", "update", &failure));
    try testing.expectEqualStrings("Error: example", failure.message);
}

test "require, saves in hooks, transactions and Go errors through e.next" {
    var f: Fixture = undefined;
    try f.init(&.{
        .{ "node_modules/pkg/package.json", "{\"main\": \"lib/main\"}" },
        .{ "node_modules/pkg/lib/main.js", "exports.suffix = require('./data.json').suffix" },
        .{ "node_modules/pkg/lib/data.json", "{\"suffix\": \"!\"}" },
        .{ "utils.js", "module.exports = { mark: (text) => text + require('pkg').suffix }" },
        .{
            "a.pb.js",
            \\onRecordUpdate((e) => {
            \\    const utils = require(`${__hooks}/utils.js`)
            \\    e.record.set("title", utils.mark(e.record.get("title")))
            \\    $app.runInTransaction((txApp) => {
            \\        if (!txApp.isTransactional()) throw new Error("no transaction")
            \\        const other = new Record(txApp.findCollectionByNameOrId("demo2"), { title: "made in a hook" })
            \\        txApp.save(other)
            \\    })
            \\    e.next()
            \\}, "demo2")
            \\onRecordCreate((e) => { e.record.set("title", e.record.get("title") + " and seen"); e.next() }, "demo2")
        },
    });
    defer f.deinit();
    var failure: events.Failure = .{};
    f.save("demo2", "title", "changed", &failure) catch |err| {
        std.debug.print("{s}\n", .{failure.message});
        return err;
    };
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    _ = try record_query.findFirstRecordByFilter(f.t.app, arena, demo2, "title = 'changed!'", &.{});
    _ = try record_query.findFirstRecordByFilter(f.t.app, arena, demo2, "title = 'made in a hook and seen'", &.{});
}

test "a file that fails to load says which" {
    var t: TestApp = try .init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(testing.io, "pb_hooks");
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "pb_hooks/bad.pb.js", .data = "require('./nothing')" });
    var plugin: jsvm.Plugin = undefined;
    var diagnostic: Bytes = "";
    defer testing.allocator.free(diagnostic);
    const dir = try t.arena.allocator().print(".zig-cache/tmp/{s}/pb_hooks", .{t.tmp.sub_path});
    try testing.expectError(error.Script, plugin.init(testing.allocator, t.app, .{ .hooks_dir = dir, .diagnostic = &diagnostic }));
    try testing.expect(std.mem.startsWith(u8, diagnostic, "failed to execute bad.pb.js:\n - Invalid module: ./nothing"));
}
/// Saves a record of its own collection for ever, each time from far down a recursion of its own.
const endless_hook =
    \\onRecordCreate((e) => {
    \\    const down = (n, at, then) => {
    \\        if (n < at) return down(n + 1, at, then) + 1
    \\        then()
    \\        return 0
    \\    }
    \\    e.next()
    \\    down(0, 200, () => e.app.save(new Record(e.record.collection(), { title: "deeper " + $security.randomString(12) })))
    \\}, "demo2")
;

fn saveEndlessly(f: *Fixture) anyerror!void {
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    const record = try Record.init(arena, f.t.app.io(), demo2);
    try record.set("title", .{ .text = "deeper" });
    var failure: events.Failure = .{};
    try testing.expectError(error.StackOverflow, db.save(f.t.app, arena, .{ .record = record }, &failure));
    try testing.expectEqualStrings("Maximum call stack size exceeded", failure.message);
    // Each level wrote its record before it went on.
    const made = try record_query.findRecordsByFilter(f.t.app, arena, demo2, .{ .filter = "title ~ 'deeper'" });
    try testing.expect(made.len > 5);
}

test "endless saves in hooks end with an error, on a thread and on a fiber" {
    {
        var f: Fixture = undefined;
        try f.init(&.{.{ "main.pb.js", endless_hook }});
        defer f.deinit();
        try saveEndlessly(&f);
    }
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", endless_hook }});
    defer f.deinit();
    const runtime = try zio.Runtime.init(testing.allocator, .{});
    defer runtime.deinit();
    const loop = runtime.io();
    var task = try loop.concurrent(saveEndlessly, .{&f});
    try task.await(loop);
}

/// TestBindApisErrors and TestBindCoreValidationError, then ApiError through e.next() and app.save.
const api_error_hook =
    \\onRecordUpdate((e) => {
    \\    const check = (name, got, expected) => { if (got !== expected) throw new Error(name + ": expected " + expected + ", got " + got) }
    \\    const scenarios = [
    \\        [new ApiError(), 0, "", "null"],
    \\        [new ApiError(100, "test", { test: 1 }), 100, "Test.", '{"test":1}'],
    \\    ]
    \\    for (const [type, status, message] of [
    \\        [NotFoundError, 404, "The requested resource wasn't found."],
    \\        [BadRequestError, 400, "Something went wrong while processing your request."],
    \\        [ForbiddenError, 403, "You are not allowed to perform this request."],
    \\        [UnauthorizedError, 401, "Missing or invalid authentication."],
    \\        [TooManyRequestsError, 429, "Too Many Requests."],
    \\        [InternalServerError, 500, "Something went wrong while processing your request."],
    \\    ]) scenarios.push([new type(), status, message, "null"], [new type("test", { test: 1 }), status, "Test.", '{"test":1}'])
    \\    for (const [error, status, message, raw] of scenarios) {
    \\        check("instance", error instanceof ApiError, true)
    \\        check("status", error.status, status)
    \\        check("message", error.message, message)
    \\        check("raw", JSON.stringify(error.rawData()), raw)
    \\    }
    \\    for (const [args, code, message] of [[[], "", ""], [["test_code"], "test_code", ""], [["test_code", "test_message"], "test_code", "test_message"]]) {
    \\        const error = new ValidationError(...args)
    \\        check("code", error.code(), code)
    \\        check("text", error.message(), message)
    \\    }
    \\    const data = new ApiError(400, "x", { b: { c: new ValidationError("in", "inner") }, a: "plain" }).data
    \\    check("data", JSON.stringify(data), '{"a":{"code":"validation_invalid_value","message":"Invalid value."},"b":{"c":{"code":"in","message":"Inner."}}}')
    \\
    \\    // From the next handler, which is in another engine.
    \\    try {
    \\        e.next()
    \\    } catch (err) {
    \\        check("class", err instanceof ApiError, true)
    \\        check("status", err.status, 403)
    \\        check("message", err.message, "No.")
    \\        check("data", err.data.x.code, "c")
    \\        throw err
    \\    }
    \\    throw new Error("e.next did not fail")
    \\}, "demo2")
    \\onRecordUpdate((e) => {
    \\    throw new ForbiddenError("no", { x: new ValidationError("c", "m") })
    \\}, "demo2")
    \\// A save in a hook gives the ApiError of the hooks of what it saves.
    \\onRecordUpdate((e) => {
    \\    try {
    \\        e.app.save(new Record(e.app.findCollectionByNameOrId("demo3"), { title: "x" }))
    \\    } catch (err) {
    \\        if (err.status !== 429) throw new Error("status " + err.status + " " + err)
    \\        throw new Error("replaced")
    \\    }
    \\}, "users")
    \\onRecordCreate((e) => { throw new TooManyRequestsError() }, "demo3")
;

test "ApiError in both directions through e.next and save" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", api_error_hook }});
    defer f.deinit();
    var failure: events.Failure = .{};
    try testing.expectError(error.Script, f.save("demo2", "title", "changed", &failure));
    try testing.expectEqualStrings("No.", failure.message);
    failure = .{};
    try testing.expectError(error.Script, f.save("users", "name", "changed", &failure));
    try testing.expectEqualStrings("Error: replaced", failure.message);
}

const forbidding_hook =
    \\onRecordUpdate((e) => {
    \\    throw new ForbiddenError("no way", { title: new ValidationError("c", "m") })
    \\}, "demo2")
    \\onRecordAfterUpdateError((e) => { e.next(); throw new Error("and then") }, "demo2")
;

test "a ForbiddenError of a model hook reaches the caller of db.save" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", forbidding_hook }});
    defer f.deinit();
    var failure: events.Failure = .{};
    try testing.expectError(error.Script, f.save("demo2", "title", "changed", &failure));
    const api = failure.api orelse return error.NoApiError;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try api.write(f.t.arena.allocator(), &out.writer);
    try testing.expectEqualStrings("{\"data\":{\"title\":{\"code\":\"c\",\"message\":\"M.\"}},\"message\":\"No way.\",\"status\":403}", out.written());
    // The error of the hook that ran after it is joined in.
    try testing.expect(std.mem.indexOf(u8, failure.message, "and then") != null);
}

/// A hook that runs `body` once, with `check` and `$app`; what fails is in `failure`.
fn runScript(comptime body: Bytes) !void {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", "onRecordUpdate((e) => {\n" ++
        "const check = (name, got, expected) => { if (got !== expected) throw new Error(name + \": expected \" + expected + \", got \" + got) }\n" ++
        "const throws = (name, fn) => { try { fn() } catch (err) { return String(err) } throw new Error(name + \": did not throw\") }\n" ++
        "try {\n" ++ body ++ "\n} catch (err) { throw new Error(\"SCRIPT \" + err + \" \" + err.stack) }\ne.next()\n}, \"demo2\")" }});
    defer f.deinit();
    // As the program does at its start.
    try @import("../../core/settings_query.zig").reload(f.t.app, f.t.arena.allocator());
    var failure: events.Failure = .{};
    f.save("demo2", "title", "changed", &failure) catch |err| {
        std.debug.print("{s}\n", .{failure.message});
        return err;
    };
}

test "TestBindCoreUnmarshal, TestBindCoreValidationError params and ApiError.is" {
    try runScript(
        \\const data = { a: 123 }
        \\unmarshal({ b: 456 }, data)
        \\check("a", data.a, 123)
        \\check("b", data.b, 456)
        \\const issue = new ValidationError("c", "at least {{.min}}").setParams({ min: 3 })
        \\check("error", issue.error(), "at least 3")
        \\check("resolved", JSON.stringify(new BadRequestError("x", { f: issue }).data.f), '{"code":"c","message":"At least 3.","params":{"min":3}}')
        \\const cause = new ForbiddenError()
        \\const wrapped = new BadRequestError("", cause)
        \\check("is", wrapped.is(cause), true)
        \\check("is not", cause.is(wrapped), false)
    );
}

test "TestBindCoreCollection, FieldsList, Field and NamedFields" {
    try runScript(
        \\const made = new Collection({ name: "test", createRule: "@request.auth.id != ''", fields: [{ name: "title", type: "text" }] })
        \\check("name", made.name, "test")
        \\check("type", made.type, "base")
        \\check("rule", made.createRule, "@request.auth.id != ''")
        \\check("field", made.fields.getByName("title").name, "title")
        \\check("list", new FieldsList([{ name: "title", type: "text" }]).getByName("title").name, "title")
        \\const bool = new Field({ name: "test", type: "bool" })
        \\check("bool", bool instanceof BoolField, true)
        \\check("bool name", bool.getName(), "test")
        \\for (const [type, name] of [[NumberField, "number"], [BoolField, "bool"], [TextField, "text"], [URLField, "url"],
        \\    [EmailField, "email"], [EditorField, "editor"], [PasswordField, "password"], [DateField, "date"],
        \\    [AutodateField, "autodate"], [JSONField, "json"], [RelationField, "relation"], [SelectField, "select"],
        \\    [FileField, "file"], [GeoPointField, "geoPoint"]]) {
        \\    const field = new type({ name: "test" })
        \\    check(name + " type", field.type(), name)
        \\    check(name + " name", field.getName(), "test")
        \\    check(name + " instance", field instanceof Field, true)
        \\}
        \\check("default", new TextField({ name: "x" }).max, 0)
    );
}

test "collections and their fields are saved" {
    try runScript(
        \\const made = new Collection({ type: "base", name: "made", fields: [new TextField({ name: "title", required: true })] })
        \\e.app.save(made)
        \\check("saved id", made.id !== "", true)
        \\const found = e.app.findCollectionByNameOrId("made")
        \\check("name", found.name, "made")
        \\check("required", found.fields.getByName("title").required, true)
        \\found.fields.add(new NumberField({ name: "count" }))
        \\found.fields.getByName("title").max = 10
        \\found.listRule = ""
        \\e.app.save(found)
        \\const again = e.app.findCollectionByNameOrId("made")
        \\check("count", again.fields.getByName("count").type(), "number")
        \\check("max", again.fields.getByName("title").max, 10)
        \\check("rule", again.listRule, "")
        \\const record = new Record(again, { title: "hello", count: 2 })
        \\e.app.save(record)
        \\check("record", e.app.findRecordById("made", record.id).getInt("count"), 2)
        \\const invalid = throws("too long", () => e.app.save(new Record(again, { title: "much too long for it" })))
        \\check("validation", invalid.includes("title"), true)
        \\again.fields.removeByName("count")
        \\e.app.save(again)
        \\check("removed", e.app.findCollectionByNameOrId("made").fields.getByName("count"), null)
        \\check("all", e.app.findAllCollections().some((c) => c.name === "made"), true)
        \\e.app.delete(e.app.findCollectionByNameOrId("made"))
        \\check("gone", e.app.findAllCollections().some((c) => c.name === "made"), false)
    );
}

test "files of $filesystem are saved with a record" {
    try runScript(
        \\const made = new Collection({ type: "base", name: "docs", fields: [
        \\    new FileField({ name: "one", maxSelect: 1, maxSize: 100 }), new FileField({ name: "many", maxSelect: 3, maxSize: 100 }),
        \\] })
        \\e.app.save(made)
        \\const file = (name) => $filesystem.fileFromBytes([97, 98], name)
        \\const record = new Record(e.app.findCollectionByNameOrId("docs"))
        \\record.set("one", file("first.txt"))
        \\record.set("many", [file("second.txt"), file("third.txt")])
        \\e.app.save(record)
        \\const found = e.app.findRecordById("docs", record.id)
        \\check("one", /^first_\w{10}\.txt$/.test(found.getString("one")), true)
        \\check("many", found.getStringSlice("many").length, 2)
        \\found.set("many+", file("fourth.txt"))
        \\e.app.save(found)
        \\check("added", found.getStringSlice("many").map((n) => n.split("_")[0]).join(), "second,third,fourth")
    );
}

test "the record methods" {
    try runScript(
        \\const users = e.app.findCollectionByNameOrId("users")
        \\const user = e.app.findAuthRecordByEmail("users", "test@example.com")
        \\check("password", user.validatePassword("1234567890"), true)
        \\check("wrong", user.validatePassword("nope"), false)
        \\check("superuser", user.isSuperuser(), false)
        \\check("files path", user.baseFilesPath(), users.id + "/" + user.id)
        \\check("tags", user.hookTags()[1], "users")
        \\for (const token of [user.newAuthToken(), user.newStaticAuthToken(60), user.newVerificationToken(), user.newPasswordResetToken(),
        \\    user.newEmailChangeToken("a@example.com"), user.newFileToken()]) check("token", $security.parseUnverifiedJWT(token).id, user.id)
        \\const plain = user.setRandomPassword()
        \\check("random", plain.length, 30)
        \\check("new password", user.validatePassword(plain), true)
        \\check("old password", user.validatePassword("1234567890"), false)
        \\user.setEmailVisibility(true)
        \\check("visibility", user.emailVisibility(), true)
        \\check("fields", user.fieldsData().email, "test@example.com")
        \\user.set("extra", 1)
        \\check("custom", user.customData().extra, 1)
        \\check("export", user.dbExport().email, "test@example.com")
        \\const other = new Record(users, { name: "other" })
        \\user.setExpand({ rel: other })
        \\check("expand", user.expandedOne("rel").getString("name"), "other")
        \\user.mergeExpand({ more: [other] })
        \\check("merged", user.expandedAll("more").length, 1)
        \\check("kept", user.expandedOne("rel") !== null, true)
    );
}

test "TestBindDbx" {
    try runScript(
        \\check("count", Object.keys($dbx).length, 15)
        \\const db = $app.db()
        \\for (const [made, expected] of [
        \\    [$dbx.exp("a = 1"), "a = 1"],
        \\    [$dbx.hashExp({ "a": 1, b: null, c: [1, 2, 3] }), "`a`={:p0} AND `b` IS NULL AND `c` IN ({:p1}, {:p2}, {:p3})"],
        \\    [$dbx.not($dbx.exp("a = 1")), "NOT (a = 1)"],
        \\    [$dbx.and($dbx.exp("a = 1"), $dbx.exp("b = 2")), "(a = 1) AND (b = 2)"],
        \\    [$dbx.or($dbx.exp("a = 1"), $dbx.exp("b = 2")), "(a = 1) OR (b = 2)"],
        \\    [$dbx.in("a", 1, 2, 3), "`a` IN ({:p0}, {:p1}, {:p2})"],
        \\    [$dbx.notIn("a", 1, 2, 3), "`a` NOT IN ({:p0}, {:p1}, {:p2})"],
        \\    [$dbx.like("a", "test1", "test2").match(true, false), "`a` LIKE {:p0} AND `a` LIKE {:p1}"],
        \\    [$dbx.orLike("a", "test1", "test2").match(false, true), "`a` LIKE {:p0} OR `a` LIKE {:p1}"],
        \\    [$dbx.notLike("a", "test1", "test2").match(true, false), "`a` NOT LIKE {:p0} AND `a` NOT LIKE {:p1}"],
        \\    [$dbx.orNotLike("a", "test1", "test2").match(false, false), "`a` NOT LIKE {:p0} OR `a` NOT LIKE {:p1}"],
        \\    [$dbx.exists($dbx.exp("a = 1")), "EXISTS (a = 1)"],
        \\    [$dbx.notExists($dbx.exp("a = 1")), "NOT EXISTS (a = 1)"],
        \\    [$dbx.between("a", 1, 2), "`a` BETWEEN {:p0} AND {:p1}"],
        \\    [$dbx.notBetween("a", 1, 2), "`a` NOT BETWEEN {:p0} AND {:p1}"],
        \\]) check("sql", made.build(db, {}), expected)
    );
}

test "TestLoadingDynamicModel and TestDynamicModelMapFieldCaching" {
    try runScript(
        \\const result = new DynamicModel({
        \\    string: "", nullString: nullString(), nullStringEmpty: nullString(),
        \\    bool: false, nullBool: nullBool(), nullBoolEmpty: nullBool(),
        \\    int: 0, nullInt: nullInt(), nullIntEmpty: nullInt(),
        \\    float: -0, nullFloat: nullFloat(), nullFloatEmpty: nullFloat(),
        \\    array: [], nullArray: nullArray(), nullArrayEmpty: nullArray(),
        \\    object: {}, nullObject: nullObject(), nullObjectEmpty: nullObject(),
        \\})
        \\const expectations = {
        \\    string: "a", nullString: "b", nullStringEmpty: null,
        \\    bool: false, nullBool: true, nullBoolEmpty: null,
        \\    int: 1, nullInt: 2, nullIntEmpty: null,
        \\    float: 1.1, nullFloat: 1.2, nullFloatEmpty: null,
        \\    array: [1, 2], nullArray: [3, 4], nullArrayEmpty: null,
        \\    object: { a: 1 }, nullObject: { a: 2 }, nullObjectEmpty: null,
        \\}
        \\const columns = Object.entries(expectations).map(([name, value]) => (value === null ? "null"
        \\    : typeof value === "string" ? "'" + value + "'"
        \\    : typeof value === "object" ? "'" + JSON.stringify(value) + "'" : String(value)) + " as [[" + name + "]]")
        \\$app.db().newQuery("SELECT " + columns.join(", ")).one(result)
        \\for (const [name, value] of Object.entries(expectations)) check(name, JSON.stringify(result[name]), JSON.stringify(value))
        \\
        \\const shape = { int: 0, float: -0, text: "", bool: false, obj: {}, arr: [] }
        \\const m1 = new DynamicModel(shape)
        \\const m2 = new DynamicModel(shape)
        \\m1.int = 1; m1.float = 1.5; m1.text = "a"; m1.bool = true; m1.obj.set("a", 1); m1.arr.push(1)
        \\m2.int = 2; m2.float = 2.5; m2.text = "b"; m2.bool = false; m2.obj.set("b", 1); m2.arr.push(2)
        \\const sorted = (m) => JSON.stringify(m, Object.keys(m).concat("a", "b").sort())
        \\check("m1", sorted(m1), '{"arr":[1],"bool":true,"float":1.5,"int":1,"obj":{"a":1},"text":"a"}')
        \\check("m2", sorted(m2), '{"arr":[2],"bool":false,"float":2.5,"int":2,"obj":{"b":1},"text":"b"}')
    );
}

test "TestLoadingArrayOf and the query builder" {
    try runScript(
        \\const result = arrayOf(new DynamicModel({ id: "", text: "" }))
        \\$app.db().select("id", "text").from("demo1").where($dbx.exp("id='84nmscqy84lsi1t' OR id='al1h9ijdeojtsjy'"))
        \\    .limit(2).orderBy("text ASC").all(result)
        \\check("length", result.length, 2)
        \\check("0.id", result[0].id, "84nmscqy84lsi1t")
        \\check("0.text", result[0].text, "test")
        \\check("1.id", result[1].id, "al1h9ijdeojtsjy")
        \\check("1.text", result[1].text, "test2")
        \\const count = new DynamicModel({ total: 0 })
        \\e.app.db().select("count(*) as total").from("demo1").andWhere($dbx.hashExp({ id: "84nmscqy84lsi1t" }))
        \\    .orWhere($dbx.exp("id = {:id}", { id: "al1h9ijdeojtsjy" })).one(count)
        \\check("total", count.total, 2)
        \\const ids = e.app.db().select("id").from("demo1").orderBy("id").column([])
        \\check("column", ids.length, 3)
        \\const changed = e.app.db().newQuery("UPDATE demo1 SET text = {:text} WHERE id = {:id}")
        \\    .bind({ text: "new", id: "84nmscqy84lsi1t" }).execute()
        \\check("affected", changed.rowsAffected(), 1)
        \\check("no rows", throws("one", () => e.app.db().newQuery("SELECT id FROM demo1 WHERE 0").one({})).includes("sql: no rows"), true)
        \\const records = e.app.recordQuery("demo1").andWhere($dbx.exp("text = 'new'")).all(arrayOf(new Record()))
        \\check("records", records.length, 1)
        \\check("record text", records[0].getString("text"), "new")
    );
}

test "TestBindSecurityCount, crypto, random strings, JWT and encryption" {
    try runScript(
        \\check("count", Object.keys($security).length, 16)
        \\check("md5", $security.md5("123"), "202cb962ac59075b964b07152d234b70")
        \\check("sha256", $security.sha256("123"), "a665a45920422f9d417e4867efdc4fb8a04a1f3fff1fa07e998e86f7f7a27ae3")
        \\check("hs256", $security.hs256("hello", "test"), "f151ea24bda91a18e89b8bb5793ef324b2a02133cce15a28a719acbd2e58a986")
        \\check("equal", $security.equal("abc", "abc"), true)
        \\check("unequal", $security.equal("abc", "abcd"), false)
        \\for (const [value, length] of [[$security.randomString(6), 6], [$security.randomStringWithAlphabet(7, "abc"), 7],
        \\    [$security.pseudorandomString(8), 8], [$security.pseudorandomStringWithAlphabet(9, "abc"), 9],
        \\    [$security.randomStringByRegex("abc"), 3]]) check("length", value.length, length)
        \\const token = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0.aXzC7q7z1lX_hxk5P0R368xEU7H1xRwnBQQcLAmG0EY"
        \\check("unverified", $security.parseUnverifiedJWT(token).name, "John Doe")
        \\check("parsed", $security.parseJWT(token, "test").sub, "1234567890")
        \\check("created", $security.createJWT({ "exp": 123 }, "test", 0), "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHAiOjEyM30.7gbv7w672gApdBRASI6OniCtKwkKjhieSxsr6vxSrtw")
        \\const key = "abcdabcdabcdabcdabcdabcdabcdabcd"
        \\check("decrypted", $security.decrypt($security.encrypt("123", key), key), "123")
    );
}

test "TestBindCoreTimezone and TestBindCoreDateTime" {
    try runScript(
        \\check("utc", new Timezone().string(), "UTC")
        \\check("invalid", new Timezone("invalid").string(), "UTC")
        \\check("eet", new Timezone("EET").string(), "EET")
        \\const now = new DateTime()
        \\check("now", now.isZero(), false)
        \\const part = now.string().substring(0, 10)
        \\for (const [date, expected] of [
        \\    [new DateTime(""), part], [new DateTime("", "Asia/Tokyo"), part],
        \\    [new DateTime("2023-01-01 00:00:00.000Z"), "2023-01-01 00:00:00.000Z"],
        \\    [new DateTime("2025-10-26 03:00:00", "invalid"), "2025-10-26 03:00:00.000Z"],
        \\    [new DateTime("2025-10-26 03:00:00", "Europe/Amsterdam"), "2025-10-26 02:00:00.000Z"],
        \\    [new DateTime("2025-10-26 01:00:00", "Europe/Amsterdam"), "2025-10-25 23:00:00.000Z"],
        \\    [new DateTime("2025-10-26 01:00:00 +0200", "Asia/Tokyo"), "2025-10-25 23:00:00.000Z"],
        \\]) check("date " + date.string(), date.string().includes(expected), true)
        \\const day = new DateTime("2023-01-01 00:00:00.000Z")
        \\check("addDate", day.addDate(0, 1, 0).string(), "2023-02-01 00:00:00.000Z")
        \\check("sub", day.add(5e9).sub(day), 5e9)
        \\check("after", day.add(1e9).after(day), true)
    );
}

test "TestBindFilepathCount, TestBindOSCount and what they do" {
    try runScript(
        \\check("filepath", Object.keys($filepath).length, 15)
        \\check("os", Object.keys($os).length, 20)
        \\check("base", $filepath.base("/a/b/c.txt"), "c.txt")
        \\check("clean", $filepath.clean("a//b/../c/."), "a/c")
        \\check("dir", $filepath.dir("/a/b/c.txt"), "/a/b")
        \\check("ext", $filepath.ext("a.tar.gz"), ".gz")
        \\check("join", $filepath.join("a", "", "../b", "c"), "b/c")
        \\check("rel", $filepath.rel("/a/b", "/a/c/d"), "../c/d")
        \\check("match", $filepath.match("a/*.t?t", "a/x.txt"), true)
        \\check("class", $filepath.match("[^a-c]", "b"), false)
        \\check("bad", throws("pattern", () => $filepath.match("[", "a")).includes("syntax error in pattern"), true)
        \\const dir = $filepath.join($os.tempDir(), "pz-" + $security.randomString(10))
        \\$os.mkdirAll($filepath.join(dir, "sub"), 0o755)
        \\try {
        \\    $os.writeFile($filepath.join(dir, "sub/a.txt"), "hello", 0o644)
        \\    check("read", toString($os.readFile($filepath.join(dir, "sub/a.txt"))), "hello")
        \\    check("size", $os.stat($filepath.join(dir, "sub/a.txt")).size(), 5)
        \\    $os.truncate($filepath.join(dir, "sub/a.txt"), 2)
        \\    check("truncated", toString($os.readFile($filepath.join(dir, "sub/a.txt"))), "he")
        \\    $os.rename($filepath.join(dir, "sub/a.txt"), $filepath.join(dir, "sub/b.txt"))
        \\    check("list", $os.readDir($filepath.join(dir, "sub"))[0].name(), "b.txt")
        \\    check("glob", $filepath.glob(dir + "/*/*.txt").length, 1)
        \\    const seen = []
        \\    $filepath.walkDir(dir, (path, entry) => { seen.push(entry.name()) })
        \\    check("walk", seen.slice(1).join(","), "sub,b.txt")
        \\    $os.remove($filepath.join(dir, "sub/b.txt"))
        \\} finally {
        \\    $os.removeAll(dir)
        \\}
        \\check("gone", throws("stat", () => $os.stat(dir)).includes("FileNotFound"), true)
        \\check("cmd", toString($os.cmd("echo", "hi").output()), "hi\n")
        \\check("cwd", $os.getwd() !== "", true)
        \\check("env", $os.getenv("PATH") !== "", true)
    );
}

/// Each handler of a chain runs inside the one before, in the same engine.
const nested_hook =
    \\onRecordEnrich((e) => {
    \\    const title = e.record.getString("title")
    \\    const own = new Record(e.record.collection(), { title: "made " + title })
    \\    if (title === "fail at 3") throw new Error("third")
    \\    if (title === "hoard") { const all = []; for (;;) all.push(new Array(1000).fill(1)) }
    \\    if (title === "recurse") { const f = () => f(); f() }
    \\    try {
    \\        e.next()
    \\    } catch (err) {
    \\        // What the outer handler holds is good also when an inner one threw.
    \\        e.record.set("title", title + " saw " + err.message + " " + own.getString("title") + " " + (typeof $app.findRecordById))
    \\        throw err
    \\    }
    \\    e.record.set("title", title + "!" + e.record.getString("title").length + own.getString("title"))
    \\}, "demo2")
;

test "handlers inside each other share an engine" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", nested_hook }});
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    const titles = [_]Bytes{ "a", "b", "c" };
    var records: [3]*Record = undefined;
    for (&records, titles) |*record, title| {
        record.* = try Record.init(arena, f.t.app.io(), demo2);
        try record.*.set("title", .{ .text = title });
    }
    try enrichAll(&f, &records);
    for (records, titles) |record, title| try testing.expectEqualStrings(try arena.print("{s}!{d}made {s}", .{ title, title.len, title }), try record.getString("title"));
    try testing.expectEqual(1, f.plugin.pool.made);

    // A thrown error passes through every level.
    for (&records, [_]Bytes{ "a", "b", "fail at 3" }) |record, title| try record.set("title", .{ .text = title });
    try testing.expectError(error.Script, enrichAll(&f, &records));
    try testing.expectEqualStrings("a saw third made a function", try records[0].getString("title"));
    try testing.expectEqual(1, f.plugin.pool.made);

    // Out of memory and too deep a recursion end the chain, which no script stops, and the engine is dropped.
    for ([_]Bytes{ "recurse", "hoard" }, [_]anyerror{ error.StackOverflow, error.OutOfMemory }, 0..) |last, expected, i| {
        for (&records, [_]Bytes{ "a", "b", last }) |record, title| try record.set("title", .{ .text = title });
        try testing.expectError(expected, enrichAll(&f, &records));
        try testing.expectEqualStrings("a", try records[0].getString("title"));
        try testing.expectEqual(1 + i, f.plugin.pool.made);
    }
}

fn enrichAll(f: *Fixture, records: []const *Record) !void {
    var snapshot = try f.t.app.collections();
    defer snapshot.release();
    var info: RequestInfo = .{};
    try record_enrich.enrichRecords(.{ .app = f.t.app, .arena = f.t.arena.allocator(), .collections = snapshot, .request_info = &info }, records, &.{});
}

test "what an inner handler lent ends with it, and e.record is one object" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js",
        \\onRecordEnrich((e) => {
        \\    const title = e.record.getString("title")
        \\    const same = e.record === e.record
        \\    globalThis.kept = e
        \\    globalThis.keptRecord = e.record
        \\    e.next()
        \\    let said = "none"
        \\    if (title === "a") {
        \\        for (const use of [() => kept.next(), () => keptRecord.id]) {
        \\            try { use(); said = "alive" } catch (err) { if (said !== "alive") said = err.message }
        \\        }
        \\    }
        \\    e.record.set("title", title + " " + same + " " + said)
        \\}, "demo2")
    }});
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    var records: [2]*Record = undefined;
    for (&records, [_]Bytes{ "a", "b" }) |*record, title| {
        record.* = try Record.init(arena, f.t.app.io(), demo2);
        try record.*.set("title", .{ .text = title });
    }
    try enrichAll(&f, &records);
    try testing.expectEqualStrings("a true the object belongs to a hook call that has ended", try records[0].getString("title"));
    try testing.expectEqualStrings("b true none", try records[1].getString("title"));
}

test "a thousand handlers inside each other fit on the stack of a fiber" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js",
        \\onRecordEnrich((e) => {
        \\    e.record.set("title", e.record.getString("title") + " by " + e.record.getString("title"))
        \\    e.next()
        \\}, "demo2")
    }});
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    const records = try arena.alloc(*Record, 1000);
    for (records) |*record| {
        record.* = try Record.init(arena, f.t.app.io(), demo2);
        try record.*.set("title", .{ .text = "t" });
    }
    const runtime = try zio.Runtime.init(testing.allocator, .{});
    defer runtime.deinit();
    const loop = runtime.io();
    var task = try loop.concurrent(enrichAll, .{ &f, records });
    try task.await(loop);
    for (records) |record| try testing.expectEqualStrings("t by t", try record.getString("title"));
}

test "a kept or changed event object is not used for the next handler" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js",
        \\globalThis.kept = null
        \\onRecordEnrich((e) => {
        \\    const say = []
        \\    // What the handler before left: its objects are cut off and never become those of this one.
        \\    if (typeof last !== "undefined" && last) {
        \\        try { say.push(last.record.id) } catch (err) { say.push("ended") }
        \\        say.push(last === e, last.record === e.record)
        \\    }
        \\    say.push(e.mark === undefined, e.record.mark === undefined)
        \\    if (typeof seen === "undefined") globalThis.seen = new WeakMap()
        \\    say.push(seen.has(e.record), seen.has(e))
        \\    const n = globalThis.turn = (globalThis.turn || 0) + 1
        \\    globalThis.last = n == 1 ? e : null
        \\    if (n == 2) e.mark = 1
        \\    if (n == 3) e.record.mark = 1
        \\    if (n == 4) seen.set(e.record, 1)
        \\    if (n == 5) seen.set(e, 1)
        \\    if (n == 6) Object.defineProperty(e, "record", { value: { getString() { return "wrong" } } })
        \\    if (n != 6) e.record.set("title", n + ":" + say.join() + ":" + e.record.getString("title").length)
        \\    e.next()
        \\})
    }});
    defer f.deinit();
    const arena = f.t.arena.allocator();
    const demo2 = try f.t.collection("demo2");
    const want = [_]Bytes{
        "1:true,true,false,false:4", "2:ended,false,false,true,true,false,false:4", "3:true,true,false,false:4", "4:true,true,false,false:4",
        "5:true,true,false,false:4", "abcd",                                        "7:true,true,false,false:4", "8:true,true,false,false:4",
    };
    for (want) |text| {
        const record = try Record.init(arena, f.t.app.io(), demo2);
        try record.set("title", .{ .text = "abcd" });
        try enrichAll(&f, &.{record});
        try testing.expectEqualStrings(text, try record.getString("title"));
    }
}

test "TestBindCoreContext, TimeoutContext, Cookie, SubscriptionMessage, Command, RequestInfo, Middleware" {
    try runScript(
        \\const sub = new Context(new Context(null, "a", 123), "b", 456)
        \\check("a", sub.value("a"), 123)
        \\check("b", sub.value("b"), 456)
        \\const base = new TimeoutContext(10)
        \\check("cancel", typeof base.cancel, "function")
        \\const [deadline, ok] = base.deadline()
        \\check("deadline", ok, true)
        \\check("low", deadline.before(new DateTime().add(-2e9).time()), false)
        \\check("high", deadline.after(new DateTime().add(12e9).time()), false)
        \\check("inherited", new TimeoutContext(10, new Context(null, "test", "123")).value("test") == 123, true)
        \\const cookie = new Cookie({ name: "example_name", value: "example_value", path: "/example_path", domain: "example.com", maxAge: 10, secure: true, httpOnly: true, sameSite: 3 })
        \\check("cookie", cookie.string(), "example_name=example_value; Path=/example_path; Domain=example.com; Max-Age=10; HttpOnly; Secure; SameSite=Strict")
        \\const msg = new SubscriptionMessage({ name: "test", data: '{"test":123}' })
        \\check("name", msg.name, "test")
        \\check("data", String.fromCharCode(...msg.data), '{"test":123}')
        \\let calls = 0
        \\const cmd = new Command({ use: "test", run: (c, args) => { calls++ } })
        \\cmd.run(null, [])
        \\check("use", cmd.use, "test")
        \\check("calls", calls, 1)
        \\check("body", new RequestInfo({ body: { name: "test2" } }).body?.name, "test2")
        \\check("middleware", !!new Middleware(e => {}, 10, "test"), true)
    );
}

test "TestBindCoreReaderToString, TestBindCoreToBytes and rooted files" {
    try runScript(
        \\const dir = $filepath.join($os.tempDir(), "pz-" + $security.randomString(10))
        \\$os.mkdirAll(dir, 0o755)
        \\try {
        \\    $os.writeFile($filepath.join(dir, "a"), "test", 0o644)
        \\    const root = $os.openRoot(dir)
        \\    const stream = root.fs().open("a")
        \\    check("reader", readerToString(stream), "test")
        \\    stream.close()
        \\    for (const path of ["../a", "/a", "x/../a", "a/"]) throws(path, () => root.open(path))
        \\    for (const content of ["h\u00e9", [104, 195, 169], toBytes("h\u00e9"), new Uint8Array([104, 195, 169]).buffer, Buffer.from("h\u00e9")]) {
        \\        const file = $filesystem.fileFromBytes(content, "a.txt")
        \\        check("file size", file.size, 3)
        \\        check("file content", readerToString(file.reader.open()), "h\u00e9")
        \\    }
        \\    for (const content of ["", null, 5, { a: 1 }]) throws("content " + content, () => $filesystem.fileFromBytes(content, "a.txt"))
        \\    for (const file of [$filesystem.fileFromBytes("test", "a.txt"), $filesystem.fileFromPath($filepath.join(dir, "a"))]) {
        \\        for (let i = 0; i < 2; i++) {
        \\            const opened = file.reader.open()
        \\            check("file reader", readerToString(opened), "test")
        \\            opened.close()
        \\        }
        \\    }
        \\    root.close()
        \\    throws("closed", () => root.open("a"))
        \\    const reader = $os.openInRoot(dir, "a")
        \\    for (const [value, expected] of [[null, ""], ["test", "test"], [-12.4, "-12.4"], [true, "true"],
        \\        [[1,2,3], "\x01\x02\x03"], [reader, "test"], [{test:123}, '{"test":123}'], [{Name:"123"}, '{"Name":"123"}']]) {
        \\        const result = toBytes(value)
        \\        check("array", Array.isArray(result), true)
        \\        check("bytes", String.fromCharCode(...result), expected)
        \\    }
        \\    reader.close()
        \\    const file = $os.dirFS(dir).open("a")
        \\    check("prefix", readerToString(file, 2), "te")
        \\    check("rest", toString(file), "st")
        \\    file.close()
        \\} finally { $os.removeAll(dir) }
    );
}

test "TestBindForms" {
    try runScript(
        \\const forms = [AppleClientSecretCreateForm, RecordUpsertForm, TestEmailSendForm, TestS3FilesystemForm]
        \\check("bind count", forms.filter(f => typeof f === "function").length, 4)
        \\const upsert = new RecordUpsertForm($app, e.record)
        \\let dryCalls = 0
        \\upsert.drySubmit((tx, clone) => {
        \\    check("clone", clone.id, e.record.id)
        \\    check("saved", tx.findRecordById("demo2", clone.id).getString("title"), "changed")
        \\    dryCalls++
        \\})
        \\check("dryCalls", dryCalls, 1)
        \\check("default", upsert.hasManageAccess(), false)
        \\upsert.grantManagerAccess()
        \\check("manager", upsert.hasManageAccess(), true)
        \\upsert.resetAccess()
        \\check("reset", upsert.hasManageAccess(), false)
        \\const storage = new TestS3FilesystemForm($app)
        \\throws("empty", () => storage.validate())
        \\storage.filesystem = "backups"
        \\storage.validate()
    );
}

test "TestCronBindsCount and a failed job writes a log" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "cron.pb.js",
        \\if ([cronAdd, cronRemove].filter(x => typeof x === "function").length !== 2) throw new Error("loader")
        \\cronAdd("broken", "* * * * *", () => { throw new Error("broken job") })
        \\onRecordUpdate(e => {
        \\    if ([cronAdd, cronRemove].filter(x => typeof x === "function").length !== 2) throw new Error("executor")
        \\    e.next()
        \\}, "demo2")
    }});
    defer f.deinit();
    const app = f.t.app;
    const arena = f.t.arena.allocator();
    try @import("../../core/settings_query.zig").reload(app, arena);
    const writer = try @import("../../core/log_printer.zig").LogWriter.init(app, .{});
    defer writer.deinit();
    app.shared.logger = writer;
    defer app.shared.logger = null;
    var failure: events.Failure = .{};
    try f.save("demo2", "title", "changed", &failure);
    const logs = @import("../../core/log_query.zig");
    const before = try logs.count(app, arena, &.{});
    const jobs = try app.cron().list(arena);
    defer for (jobs) |job| job.release();
    for (jobs) |job| {
        if (std.mem.eql(u8, job.id, "broken")) job.run();
    }
    writer.flush();
    try testing.expectEqual(before + 1, try logs.count(app, arena, &.{}));
}

test "TestBindCoreCount and TestBindCoreMailerMessage" {
    try runScript(
        \\const names = "readerToString toBytes toString sleep arrayOf unmarshal Context TimeoutContext DynamicModel nullString nullFloat nullInt nullBool nullArray nullObject Record Collection FieldsList Field NumberField BoolField TextField URLField EmailField EditorField PasswordField DateField AutodateField JSONField RelationField SelectField FileField GeoPointField MailerMessage Command RequestInfo Middleware Timezone DateTime ValidationError Cookie SubscriptionMessage".split(" ")
        \\check("core", names.filter(name => typeof globalThis[name] === "function").length, 42)
        \\const address = name => ({ name, address: name + "@example.com" })
        \\const message = new MailerMessage({
        \\    from: address("test_from"),
        \\    to: [address("test_to1"), address("test_to2")],
        \\    bcc: [address("test_bcc1"), address("test_bcc2")],
        \\    cc: [address("test_cc1"), address("test_cc2")],
        \\    subject: "test_subject", html: "test_html", text: "test_text", headers: { header1: "a", header2: "b" }
        \\})
        \\check("mail", JSON.stringify(message), '{"from":{"Name":"test_from","Address":"test_from@example.com"},"to":[{"Name":"test_to1","Address":"test_to1@example.com"},{"Name":"test_to2","Address":"test_to2@example.com"}],"bcc":[{"Name":"test_bcc1","Address":"test_bcc1@example.com"},{"Name":"test_bcc2","Address":"test_bcc2@example.com"}],"cc":[{"Name":"test_cc1","Address":"test_cc1@example.com"},{"Name":"test_cc2","Address":"test_cc2@example.com"}],"subject":"test_subject","html":"test_html","text":"test_text","headers":{"header1":"a","header2":"b"},"attachments":{},"inlineAttachments":{}}')
    );
}

test "App configuration and shared store" {
    try runScript(
        \\check("boot", $app.isBootstrapped(), true)
        \\check("dir", $app.dataDir().length > 0, true)
        \\check("dev", typeof $app.isDev(), "boolean")
        \\check("env", $app.encryptionEnv(), "")
        \\const s = $app.store()
        \\s.reset({})
        \\for (const [key, value, expected] of [["test1",1,true],["test2",2,true],["test3",3,false],["test2",4,true]]) {
        \\    check(key, s.setIfLessThanLimit(key, value, 2), expected)
        \\    check("present", s.has(key), expected)
        \\    check("value", s.get(key), expected ? value : null)
        \\}
        \\check("length", s.length(), 2)
        \\check("values", s.values().sort().join(), "1,4")
        \\s.remove("test2")
        \\check("keys", s.keys().join(), "test1")
        \\const input = {nested: [7]}
        \\s.set("obj", input)
        \\input.nested[0] = 9
        \\s.getAll().obj.nested[0] = 11
        \\check("owned", e.app.store().get("obj").nested[0], 7)
        \\s.reset({a: false})
        \\check("reset", s.length(), 1)
        \\let n = 0
        \\check("existing", s.getOrSet("a", () => ++n), false)
        \\check("new", s.getOrSet("b", () => ++n), 1)
        \\throws("getter", () => s.reset({a: 1, get b(){throw Error("bad")}}))
        \\check("atomic", s.get("a"), false)
        \\s.removeAll()
        \\check("empty", s.length(), 0)
    );
}

test "App services from a handler" {
    try runScript(
        \\const config = $app.settings()
        \\config.meta.appName = "Test settings"
        \\$app.save(config)
        \\check("settings", $app.settings().meta.appName, "Test settings")
        \\config.smtp.password = "hidden1"; config.s3.secret = "hidden2"; config.backups.s3.secret = "hidden3"
        \\check("no secrets in JSON", JSON.stringify(config).includes("hidden"), false)
        \\$app.save(config)
        \\check("secrets kept", [$app.settings().smtp.password, $app.settings().s3.secret, $app.settings().backups.s3.secret].join(), "hidden1,hidden2,hidden3")
        \\const logger = $app.logger().with("id", e.record.id).withGroup("test")
        \\for (const level of ["info","debug","warn","error"]) logger[level]("message", "count", 1)
        \\for (const fs of [$app.newFilesystem(), $app.newBackupsFilesystem()]) {
        \\    check("missing", fs.exists("absent.txt"), false)
        \\    fs.close()
        \\}
        \\const cron = $app.cron()
        \\const initial = cron.total()
        \\cron.add("sample", "@daily", () => {})
        \\cron.mustAdd("sample", "@hourly", () => {})
        \\check("job", cron.jobs().find(j => j.id() === "sample").expression(), "0 * * * *")
        \\check("total", cron.total(), initial + 1)
        \\cron.remove("sample")
        \\check("removed", cron.total(), initial)
        \\const broker = $app.subscriptionsBroker()
        \\check("count", broker.totalClients(), 0)
        \\check("clients", broker.clients().length, 0)
        \\check("chunks", broker.chunkedClients(2).length, 0)
        \\throws("not found", () => broker.clientById("missing"))
        \\const r = e.record
        \\const info = new RequestInfo()
        \\check("locked", $app.canAccessRecord(r, info, null), false)
        \\check("open", $app.canAccessRecord(r, info, ""), true)
        \\check("expand", Object.keys($app.expandRecord(r, [])).length, 0)
        \\check("bad relation", Object.keys($app.expandRecords([r], ["missing"]))[0], "missing")
        \\const user = $app.findAuthRecordByEmail("users", "test@example.com")
        \\const token = user.newAuthToken()
        \\check("token", $app.findAuthRecordByToken(token, "auth").id, user.id)
        \\throws("type", () => $app.findAuthRecordByToken(token, "file"))
        \\check("shared", $app.unsafeWithoutHooks().dataDir(), $app.dataDir())
    );
}

test "$template loads strings and files, escapes, and calls script functions" {
    try runScript(
        \\check("string", $template.loadString("<p>{{.name}}</p>").render({ name: "<b>" }), "<p>&lt;b&gt;</p>")
        \\check("raw", $template.loadString("{{raw .html}}").render({ html: "<i>x</i>" }), "<i>x</i>")
        \\const suffix = "!"
        \\const loud = $template.addFuncs({ loud: (s) => s.toUpperCase() + suffix })
        \\check("func", loud.loadString("{{loud .a}}").render({ a: "x" }), "X!")
        \\$template.addFuncs({ fails: () => { throw new Error("no luck") } })
        \\check("thrown", throws("fails", () => $template.loadString("{{fails}}").render(null)).includes("no luck"), true)
        \\$os.writeFile(__hooks + "/layout.html", "<h1>{{template \"body\" .}}</h1>", 0o644)
        \\$os.writeFile(__hooks + "/body.html", "{{define \"body\"}}{{.title}}{{end}}", 0o644)
        \\check("files", $template.loadFiles(__hooks + "/layout.html", __hooks + "/body.html").render({ title: "t" }), "<h1>t</h1>")
        \\check("fs", $template.loadFS($os.dirFS(__hooks), "layout.html", "body.html").render({ title: "u" }), "<h1>u</h1>")
        \\throws("missing", () => $template.loadFiles(__hooks + "/absent.html").render({}))
    );
}

test "process.env, Buffer and the built in modules" {
    try runScript(
        \\check("env", typeof process.env.PATH, "string")
        \\check("same env", process.env === process.env, true)
        \\check("utf8", Buffer.from("h\u00e9").toString("hex"), "68c3a9")
        \\check("hex", Buffer.from("68c3a9zz", "hex").toString(), "h\u00e9")
        \\check("base64", Buffer.from("hello?>").toString("base64"), "aGVsbG8/Pg==")
        \\check("base64url", Buffer.from("hello?>").toString("base64url"), "aGVsbG8_Pg")
        \\check("decode", Buffer.from("aGVs\nbG8_Pg", "base64").toString(), "hello?>")
        \\check("alloc", Buffer.alloc(5, "ab").toString(), "ababa")
        \\check("concat", Buffer.concat([Buffer.from("a"), Buffer.from("bc")]).toString(), "abc")
        \\check("length", Buffer.byteLength("h\u00e9"), 3)
        \\check("is", Buffer.isBuffer(Buffer.alloc(1).slice(0)), true)
        \\check("equals", [Buffer.from("a").equals(Buffer.from("a")), Buffer.from("a").equals(Buffer.from("ab"))].join(), "true,false")
        \\check("is not", Buffer.isBuffer(new Uint8Array(1)), false)
        \\check("array", Buffer.from([104, 105]).toString(), "hi")
        \\check("require buffer", require("node:buffer").Buffer, Buffer)
        \\check("require console", require("console"), console)
        \\check("require process", require("node:process"), process)
        \\check("format", require("util").format("%s=%d", "a", 1), "a=1")
    );
}

const mail_hooks =
    \\onMailerRecordVerificationSend((e) => {
    \\    if (e.record.email() !== "test@example.com" || e.tags().indexOf("users") < 0) throw new Error("record or tags")
    \\    if (typeof e.meta.token !== "string" || !e.mailer.send) throw new Error("meta or mailer")
    \\    e.message.subject = "changed " + e.message.to[0].address
    \\    e.message.headers["X-One"] = "1"
    \\    e.next()
    \\})
    \\onMailerSend((e) => {
    \\    e.message.subject += "!"
    \\    e.message.cc.push({ address: "cc@example.com" })
    \\    if (e.message.headers["X-One"] !== "1") throw new Error("header")
    \\    e.next()
    \\})
;

test "the mail hooks send what the scripts changed" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js", mail_hooks }});
    defer f.deinit();
    const Sent = struct {
        var subject: [128]u8 = undefined;
        var length: usize = 0;
        var copies: usize = 0;
        fn take(_: ?*anyopaque, e: *events.MailerEvent, _: *events.MailerHook.Chain) anyerror!void {
            length = @min(e.message.subject.len, subject.len);
            @memcpy(subject[0..length], e.message.subject[0..length]);
            copies = e.message.cc.len;
        }
    };
    // Bound after the scripts, and without `next`: nothing leaves the test.
    _ = try f.t.app.hooks().on_mailer_send.bind(.{ .call = Sent.take });
    const arena = f.t.arena.allocator();
    const record = try record_query.findAuthRecordByEmail(f.t.app, arena, try f.t.collection("users"), "test@example.com");
    try @import("../../mails/send.zig").verification(f.t.app, arena, record);
    try testing.expectEqualStrings("changed test@example.com!", Sent.subject[0..Sent.length]);
    try testing.expectEqual(1, Sent.copies);
}

test "onRecordEnrich has the request info and the tags" {
    var f: Fixture = undefined;
    try f.init(&.{.{ "main.pb.js",
        \\onRecordEnrich((e) => {
        \\    const info = e.requestInfo
        \\    e.record.set("title", [info.context, info.auth, info.hasSuperuserAuth(), e.tags()[0]].join())
        \\    e.next()
        \\}, "demo2")
    }});
    defer f.deinit();
    const record = try Record.init(f.t.arena.allocator(), f.t.app.io(), try f.t.collection("demo2"));
    try enrichAll(&f, &.{record});
    try testing.expectEqualStrings("default,,false,demo2", try record.getString("title"));
}
