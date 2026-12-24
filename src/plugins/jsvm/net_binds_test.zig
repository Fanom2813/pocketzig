// Partial port of: plugins/jsvm/binds_test.go (only TestBindMailsCount, TestBindMails, TestBindFilesystem,
// TestBindHTTPCount and TestBindHTTPSend), plugins/jsvm/form_data_test.go
const std = @import("std");
const zio = @import("zio");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const net_binds = @import("net_binds.zig");
const TestApp = @import("../../core/test_app.zig").TestApp;
const events = @import("../../core/events.zig");
const settings_query = @import("../../core/settings_query.zig");
const http_client = @import("../../tools/net/http_client.zig");
const testing = std.testing;
const Io = std.Io;
const Bytes = []const u8;

/// The HTTP client needs the zio runtime, as the handlers of the server have it.
fn onZio(comptime body: fn (Io) anyerror!void) !void {
    const runtime = try zio.Runtime.init(testing.allocator, .{ .executors = .exact(1), .stack_pool = .{ .maximum_size = 2 << 20, .committed_size = 64 << 10 } });
    defer runtime.deinit();
    const io = runtime.io();
    var task = try io.concurrent(body, .{io});
    try task.await(io);
}

const Fixture = struct {
    t: TestApp,
    client: http_client.Client,
    engine: *Engine,
    base: bindings.State,
    net: net_binds.State,

    fn init(f: *Fixture, io: Io) !void {
        f.t = try .init();
        errdefer f.t.deinit();
        try settings_query.reload(f.t.app, f.t.arena.allocator());
        f.client = .init(testing.allocator, io, .{});
        errdefer f.client.deinit();
        f.t.app.shared.http = f.client.interface();
        f.engine = try Engine.init(testing.allocator, .{});
        errdefer f.engine.deinit();
        f.engine.enter(try f.engine.options.room(0));
        try f.base.init(f.t.app, f.t.arena.allocator(), f.engine);
        f.net = .{};
        try f.net.init(f.engine);
    }

    fn deinit(f: *Fixture) void {
        f.engine.leave();
        f.engine.deinit();
        f.client.deinit();
        f.t.deinit();
    }

    fn setText(f: *Fixture, name: Bytes, text: Bytes) !void {
        const global = f.engine.global();
        defer f.engine.free(global);
        try f.engine.set(global, name, try f.engine.newString(text));
    }

    fn run(f: *Fixture, script: Bytes) !void {
        const result = f.engine.eval(script, "test.js") catch |err| {
            if (f.engine.thrown.value.isObject()) {
                const text = try f.engine.string(f.t.arena.allocator(), f.engine.thrown.value);
                std.debug.print("{s}\n", .{text});
            }
            return err;
        };
        f.engine.free(result);
    }
};

/// Answers as the server of TestBindHTTPSend does: the request written back as JSON. "/test" and "/error" answer
/// "test" as the one of TestBindFilesystem.
const Server = struct {
    io: Io,
    listener: Io.net.Server,
    group: Io.Group = .init,

    fn start(self: *Server, io: Io) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .io = io, .listener = try address.listen(io, .{}) };
        try self.group.concurrent(io, accept, .{self});
    }

    fn stop(self: *Server) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
    }

    fn url(self: *Server, arena: std.mem.Allocator) !Bytes {
        return arena.print("http://127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
    }

    fn accept(self: *Server) Io.Cancelable!void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            self.group.concurrent(self.io, serve, .{ self, stream }) catch return stream.close(self.io);
        }
    }

    fn serve(self: *Server, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        // A client that gives up is what one case is about.
        answer(self.io, stream) catch {};
    }

    fn answer(io: Io, stream: Io.net.Stream) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var in: [8192]u8 = undefined;
        var out: [4096]u8 = undefined;
        var net_reader = stream.reader(io, &in);
        var net_writer = stream.writer(io, &out);
        const reader = &net_reader.interface;
        const writer = &net_writer.interface;

        var lines = std.mem.splitScalar(u8, try a.dupe(u8, std.mem.trimEnd(u8, try reader.takeDelimiterInclusive('\n'), "\r\n")), ' ');
        const method = lines.first();
        const target = lines.next() orelse return error.InvalidRequest;
        var headers: std.ArrayList([2]Bytes) = .empty;
        var length: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidRequest;
            const name = try a.dupe(u8, line[0..colon]);
            for (name) |*c| c.* = if (c.* == '-') '_' else std.ascii.toLower(c.*);
            const value = try a.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " "));
            if (std.mem.eql(u8, name, "content_length")) length = try std.fmt.parseInt(usize, value, 10);
            // Go keeps the host apart from the headers.
            if (!std.mem.eql(u8, name, "host")) try headers.append(a, .{ name, value });
        }
        const body = try reader.readAlloc(a, length);

        var status: u16 = 200;
        var content: Bytes = "test";
        if (std.mem.find(u8, target, "testError=") != null) {
            status = 400;
            content = "";
        } else if (std.mem.eql(u8, target, "/error")) {
            status = 500;
        } else if (!std.mem.eql(u8, target, "/test")) {
            if (std.mem.find(u8, target, "testTimeout=") != null) try io.sleep(.fromSeconds(3), .awake);
            std.mem.sort([2]Bytes, headers.items, {}, lessName);
            var json_out: std.Io.Writer.Allocating = .init(a);
            var s: std.json.Stringify = .{ .writer = &json_out.writer };
            try s.beginObject();
            try s.objectField("body");
            try s.write(body);
            try s.objectField("headers");
            try s.beginObject();
            for (headers.items) |h| {
                try s.objectField(h[0]);
                try s.write(h[1]);
            }
            try s.endObject();
            try s.objectField("method");
            try s.write(method);
            try s.endObject();
            content = json_out.written();
        }
        try writer.print("HTTP/1.1 {d} X\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ status, content.len });
        if (status == 200) try writer.writeAll("x-custom: custom_header\r\nSet-Cookie: sessionId=123456\r\n");
        try writer.writeAll("\r\n");
        try writer.writeAll(content);
        try writer.flush();
    }

    fn lessName(_: void, a: [2]Bytes, b: [2]Bytes) bool {
        return std.mem.lessThan(u8, a[0], b[0]);
    }
};

test "TestBindHTTPCount, TestBindFilesystem and TestBindMailsCount" {
    try onZio(struct {
        fn run(io: Io) !void {
            var f: Fixture = undefined;
            try f.init(io);
            defer f.deinit();
            try f.run(
                \\const count = (o, n) => { if (Object.keys(o).length !== n) throw new Error("expected " + n + " binds, got " + Object.keys(o)) }
                \\count($http, 1)
                \\count($filesystem, 6)
                \\count($mails, 5)
                \\if (typeof FormData !== "function") throw new Error("no FormData")
            );
        }
    }.run);
}

test "TestBindHTTPSend" {
    try onZio(struct {
        fn run(io: Io) !void {
            var f: Fixture = undefined;
            try f.init(io);
            defer f.deinit();
            var server: Server = undefined;
            try server.start(io);
            defer server.stop();
            try f.setText("testURL", try server.url(f.t.arena.allocator()));
            try f.run(
                \\function getNestedVal(data, path) {
                \\    let result = data || {};
                \\    for (const part of path.split(".")) {
                \\        if (result == null || typeof result !== "object" || typeof result[part] === "undefined") return null;
                \\        result = result[part];
                \\    }
                \\    return result;
                \\}
                \\for (const method of ["PROPFIND", "M-SEARCH", "X+1", ""]) {
                \\    const result = $http.send({ method, url: testURL })
                \\    if (result.json.method !== (method || "GET")) throw new Error("method " + method)
                \\}
                \\let invalid = false
                \\try { $http.send({ method: "BAD VERB", url: testURL }) } catch (_) { invalid = true }
                \\if (!invalid) throw new Error("invalid method")
                \\let testTimeout;
                \\try { $http.send({ url: testURL + "?testTimeout=3", timeout: 1 }) } catch (err) { testTimeout = err }
                \\if (!testTimeout) throw new Error("Expected timeout error");
                \\const test0 = $http.send({ url: testURL + "?testError=1" })
                \\const test1 = $http.send({ method: "post", url: testURL, headers: {"header1": "123", "header2": "456"}, body: '789' })
                \\const test2 = $http.send({ url: testURL, headers: {"content-type": "text/plain"} })
                \\const formData = new FormData()
                \\formData.append("title", "123")
                \\const test3 = $http.send({ url: testURL, body: formData, headers: {"content-type": "text/plain"} })
                \\const test4 = $http.send({ method: "post", url: testURL, body: 'test' })
                \\const common = { "statusCode": "200", "headers.X-Custom.0": "custom_header", "cookies.sessionId.value": "123456" }
                \\const scenarios = [
                \\    [test0, { "statusCode": "400" }],
                \\    [test1, { ...common, "json.method": "POST", "json.headers.header1": "123", "json.headers.header2": "456", "json.body": "789" }],
                \\    [test2, { ...common, "json.method": "GET", "json.headers.content_type": "text/plain" }],
                \\    [test3, { ...common, "json.method": "GET",
                \\        "json.body": ["\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n123\r\n--"],
                \\        "json.headers.content_type": ["multipart/form-data; boundary="] }],
                \\    [test4, { ...common,
                \\        "body": [123,34,98,111,100,121,34,58,34,116,101,115,116,34,44,34,104,101,97,100,101,114,115,34,58,123,34,97,99,99,101,112,116,95,101,110,99,111,100,105,110,103,34,58,34,103,122,105,112,34,44,34,99,111,110,116,101,110,116,95,108,101,110,103,116,104,34,58,34,52,34,44,34,117,115,101,114,95,97,103,101,110,116,34,58,34,71,111,45,104,116,116,112,45,99,108,105,101,110,116,47,49,46,49,34,125,44,34,109,101,116,104,111,100,34,58,34,80,79,83,84,34,125] }],
                \\]
                \\for (let [result, expectations] of scenarios) {
                \\    for (let key in expectations) {
                \\        const value = getNestedVal(result, key);
                \\        const expectation = expectations[key]
                \\        if (Array.isArray(expectation)) {
                \\            for (let exp of expectation) {
                \\                if (!value.includes(exp)) throw new Error('Expected ' + key + ' to contain ' + exp + ', got: ' + toString(result.body));
                \\            }
                \\        } else if (value != expectation) {
                \\            throw new Error('Expected ' + key + ' ' + expectation + ', got: ' + toString(result.body));
                \\        }
                \\    }
                \\}
            );
        }
    }.run);
}

test "TestBindFilesystem" {
    try onZio(struct {
        fn run(io: Io) !void {
            var f: Fixture = undefined;
            try f.init(io);
            defer f.deinit();
            var server: Server = undefined;
            try server.start(io);
            defer server.stop();
            const arena = f.t.arena.allocator();
            try f.setText("baseURL", try server.url(arena));
            try f.setText("tmpDir", try arena.print(".zig-cache/tmp/{s}/fs", .{f.t.tmp.sub_path}));
            const global = f.engine.global();
            defer f.engine.free(global);
            try f.engine.set(global, "rawBytes", try bindings.fromStored(f.engine, arena, .{ .json = "\x01\x02\x03" }));
            try f.setText("testFile", try arena.print(".zig-cache/tmp/{s}/data.db", .{f.t.tmp.sub_path}));
            try f.run(
                \\const check = (file, name, label) => {
                \\    if (file?.originalName !== name) throw new Error("[" + label + "] expected file " + name + ", got " + file?.originalName)
                \\}
                \\const s3 = $filesystem.s3("bucketName", "region", "endpoint", "accessKey", "secretKey", true)
                \\if (typeof s3.getReuploadableFile !== "function") throw new Error("[s3] expected a filesystem")
                \\s3.close()
                \\const raw = toBytes(rawBytes)
                \\if (!Array.isArray(raw) || raw.join() !== "1,2,3") throw new Error("JSONRaw")
                \\const local = $filesystem.local(tmpDir)
                \\check($filesystem.fileFromPath(testFile), "data.db", "fileFromPath")
                \\check($filesystem.fileFromBytes([1, 2, 3], "test"), "test", "fileFromBytes")
                \\check($filesystem.fileFromMultipart({ filename: "test" }), "test", "fileFromMultipart")
                \\check($filesystem.fileFromURL(baseURL + "/test"), "test", "fileFromURL")
                \\let failed = false
                \\try { $filesystem.fileFromURL(baseURL + "/error") } catch (err) { failed = true }
                \\if (!failed) throw new Error("Expected url fetch error")
                \\// Not in Go: what a filesystem does with a file.
                \\const file = $filesystem.fileFromBytes([97, 98], "a.txt")
                \\local.uploadFile(file, "x/" + file.name)
                \\local.upload(new Uint8Array([1]), "x/b")
                \\if (!local.exists("x/" + file.name)) throw new Error("not uploaded")
                \\check(local.getReuploadableFile("x/" + file.name, false), "a.txt", "getReuploadableFile")
                \\const reader = local.getReader("x/" + file.name)
                \\if (readerToString(reader) !== "ab") throw new Error("getReader")
                \\const other = $filesystem.local(tmpDir)
                \\const kept = other.getReader("x/" + file.name)
                \\other.close()
                \\if (readerToString(kept) !== "ab") throw new Error("reader lost after storage close")
                \\kept.close()
                \\reader.close()
                \\if (local.list("x/").length !== 2) throw new Error("list")
                \\local.deletePrefix("x/")
                \\local.close()
            );
            // Not in Go: what `record.set` takes from a script.
            const list = try f.engine.eval("[file, 'old.txt']", "test.js");
            defer f.engine.free(list);
            const items = (try f.net.fileItems(f.engine, arena, list)).?;
            try testing.expectEqualStrings("a.txt", items[0].file.original_name);
            try testing.expectEqualStrings("old.txt", items[1].name);
        }
    }.run);
}

test "TestBindMails" {
    try onZio(struct {
        fn run(io: Io) !void {
            var f: Fixture = undefined;
            try f.init(io);
            defer f.deinit();
            const Mail = struct {
                engine: *Engine,

                fn capture(ptr: ?*anyopaque, e: *events.MailerEvent, _: *events.MailerHook.Chain) anyerror!void {
                    // Set by the `bind` below. Not calling the chain keeps the mail from being sent.
                    const mail: *@This() = @ptrCast(@alignCast(ptr orelse return error.MissingMailer));
                    const global = mail.engine.global();
                    defer mail.engine.free(global);
                    try mail.engine.set(global, "lastHtml", try mail.engine.newString(e.message.html));
                }
            };
            var mail: Mail = .{ .engine = f.engine };
            _ = try f.t.app.hooks().on_mailer_send.bind(.{ .ctx = &mail, .call = Mail.capture });
            try f.run(
                \\const record = $app.findAuthRecordByEmail("users", "test@example.com")
                \\const expect = (part) => { if (!lastHtml.includes(part)) throw new Error("Expected " + part + " in " + lastHtml) }
                \\$app.newMailClient().send(new MailerMessage({html: "direct message", to: [{address:"test@example.com"}]}))
                \\expect("direct message")
                \\$mails.sendRecordPasswordReset($app, record); expect("/_/#/auth/confirm-password-reset/")
                \\$mails.sendRecordVerification($app, record); expect("/_/#/auth/confirm-verification/")
                \\$mails.sendRecordChangeEmail($app, record, "new@example.com"); expect("/_/#/auth/confirm-email-change/")
                \\$mails.sendRecordOTP($app, record, "test_otp_id", "test_otp_pass"); expect("test_otp_pass")
                \\$mails.sendRecordAuthAlert($app, record, "test_alert_info"); expect("test_alert_info")
            );
        }
    }.run);
}

test "TestFormData" {
    try onZio(struct {
        fn run(io: Io) !void {
            var f: Fixture = undefined;
            try f.init(io);
            defer f.deinit();
            try f.run(
                \\const same = (got, want, label) => {
                \\    if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error(label + ": " + JSON.stringify(got))
                \\}
                \\let data = new FormData() // TestFormDataAppendAndSet
                \\data.append("a", 1); data.append("a", 2); data.append("b", 3); data.append("b", 4); data.set("b", 5)
                \\data.set("c", 6); data.set("c", 7)
                \\same([data.getAll("a"), data.getAll("b"), data.getAll("c")], [[1, 2], [5], [7]], "append and set")
                \\data = new FormData() // TestFormDataDelete
                \\data.append("a", 1); data.append("a", 2); data.append("b", 3); data.delete("missing"); data.delete("a")
                \\same([data.keys(), data.get("b")], [["b"], 3], "delete")
                \\data = new FormData() // TestFormDataGet, GetAll, Has
                \\data.append("a", 1); data.append("a", 2)
                \\same([data.get("missing"), data.get("a"), data.getAll("missing"), data.getAll("a")], [null, 1, [], [1, 2]], "get")
                \\same([data.has("missing"), data.has("a")], [false, true], "has")
                \\data = new FormData() // TestFormDataKeys
                \\for (const k of ["a", "b", "c", "a"]) data.append(k, 1)
                \\same(data.keys(), ["a", "b", "c"], "keys")
                \\data = new FormData() // TestFormDataValues, Entries
                \\data.append("a", 1); data.append("b", 2); data.append("c", 3); data.append("a", 4)
                \\same(data.values().sort(), [1, 2, 3, 4], "values")
                \\same(data.entries(), [["a", 1], ["a", 4], ["b", 2], ["c", 3]], "entries")
            );
        }
    }.run);
}
