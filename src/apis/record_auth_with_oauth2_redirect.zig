// Ported from: apis/record_auth_with_oauth2_redirect.go, apis/internal/systemui
//! Where the provider sends the browser back to: it hands the code to the realtime client that started.
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const Router = @import("../tools/router/Router.zig");
const ApiEvent = @import("ApiEvent.zig");
const auth = @import("record_auth.zig");
const middlewares = @import("middlewares.zig");
const realtime = @import("realtime.zig");
const Client = @import("../tools/subscriptions/Client.zig");
const Message = @import("../tools/subscriptions/Message.zig");
const random = @import("../tools/security/random.zig");
const escapeHtml = @import("../tools/template/escapers.zig").htmlEscapeText;
const json = @import("../tools/json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.apis);

const topic = "@oauth2";
const apple_name_prefix = "@redirect_name_";

pub fn bind(api: *Router) !void {
    try (try api.get("/oauth2-redirect", redirect)).bind(middlewares.skipSuccessActivityLog);
    // For response_mode=form_post.
    try (try api.post("/oauth2-redirect", redirect)).bind(middlewares.skipSuccessActivityLog);
    _ = try api.post("/oauth2-redirect/confirm", confirm);
}

pub const Data = struct {
    state: Bytes = "",
    code: Bytes = "",
    @"error": Bytes = "",
    /// Sent by Apple only.
    user: Bytes = "",
};

/// The redirect data while the user is asked to confirm it; a value of the client.
pub const Held = struct {
    /// State, code and error in one allocation.
    text: []u8,
    code: usize,
    failure: usize,

    pub fn deinit(held: *Held, gpa: Allocator) void {
        gpa.free(held.text);
    }

    pub fn data(held: *const Held) Data {
        return .{ .state = held.text[0..held.code], .code = held.text[held.code..held.failure], .@"error" = held.text[held.failure..] };
    }
};

/// The client that waits for the code; the caller releases it.
fn waiting(a: *ApiEvent, state: Bytes) ?*Client {
    const client = a.app.shared.subscriptions.clientById(state) catch return null;
    if (client.isDiscarded() or !client.hasSubscription(topic)) {
        client.release();
        return null;
    }
    return client;
}

fn redirect(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    var data: Data = .{};
    if (std.mem.eql(u8, e.method, "POST")) {
        e.bindInto(&data) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            e.failure = null;
            log.warn("failed to read OAuth2 redirect data: {t}", .{err});
            return failurePage(e);
        };
    } else {
        data.state = try e.queryFirst("state");
        data.code = try e.queryFirst("code");
        data.@"error" = try e.queryFirst("error");
    }
    if (data.state.len == 0) {
        log.warn("missing OAuth2 state parameter", .{});
        return failurePage(e);
    }
    const client = waiting(a, data.state) orelse {
        log.warn("missing or invalid OAuth2 subscription client", .{});
        return failurePage(e);
    };
    defer client.release();

    if (data.code.len != 0 and data.@"error".len == 0) {
        // Apple gives the name of the user here only; auth-with-oauth2 takes it from here.
        if (data.user.len != 0) rememberAppleName(a, data.code, data.user) catch |err|
            log.warn("failed to load the Apple redirect name: {t}", .{err});

        // Another address than the one that started is confirmed by hand, against cross site requests.
        // Clients without the address (registered by the program itself) are not asked.
        const started = try realtime.ipOf(client, e.arena) orelse "";
        const here = try a.realIP();
        if (started.len != 0 and !std.mem.eql(u8, here, started)) {
            const key = try e.arena.alloc(u8, 50);
            random.randomString(a.app.io(), key, random.default_alphabet) catch return error.Internal;
            hold(client, key, data) catch return error.OutOfMemory;
            return confirmPage(e, data.state, key, started, here);
        }
    }
    try finish(e, client, data);
}

pub fn hold(client: *Client, key: Bytes, data: Data) !void {
    const gpa = client.gpa;
    const text = try std.mem.concat(gpa, u8, &.{ data.state, data.code, data.@"error" });
    const value = Client.Value.box(gpa, Held, .{ .text = text, .code = data.state.len, .failure = data.state.len + data.code.len }) catch |err| {
        gpa.free(text);
        return err;
    };
    defer value.release();
    try client.set(key, value);
}

fn confirm(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    var form: struct { state: Bytes = "", key: Bytes = "" } = .{};
    e.bindInto(&form) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        e.failure = null;
        log.warn("failed to read OAuth2 redirect confirm data: {t}", .{err});
        return failurePage(e);
    };
    const client = waiting(a, form.state) orelse {
        log.warn("missing or invalid OAuth2 subscription client", .{});
        return failurePage(e);
    };
    defer client.release();

    var data: Data = .{ .state = form.state };
    const limit = try std.mem.concat(e.arena, u8, &.{ "@pb_oauth2_confirm_", form.state });
    auth.consumeRate(a, a.states, limit, 3, 180) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        e.failure = null;
        data.@"error" = "Too many attempts, please try again later.";
        log.warn("OAuth2 redirect confirm: internal rate limit reached", .{});
        return finish(e, client, data);
    };

    if (form.key.len == 0) {
        data.@"error" = "Cancelled authentication.";
        return finish(e, client, data);
    }
    const value = client.get(form.key);
    defer if (value) |found| found.release();
    const held = if (value) |found| found.cast(Held) else null;
    if (held) |found| data = found.data() else data.@"error" = "Missing or invalid OAuth2 client data.";
    try finish(e, client, data);
}

/// Sends the outcome to the client and shows the page of it.
fn finish(e: *Event, client: *Client, data: Data) Event.Error!void {
    defer client.unsubscribe(&.{topic});
    var out: std.Io.Writer.Allocating = .init(e.arena);
    write(&out.writer, data) catch return error.OutOfMemory;
    const message = try Message.create(client.gpa, topic, out.written());
    defer message.release();
    client.send(message);

    if (data.@"error".len != 0 or data.code.len == 0) {
        log.warn("failed OAuth2 redirect: an error or a missing code parameter", .{});
        return failurePage(e);
    }
    return page(e, 200, "Authentication completed", "        <p>You can close this window and go back to the app.</p>\n");
}

fn write(w: *std.Io.Writer, data: Data) !void {
    try w.writeAll("{\"state\":");
    try json.writeString(w, data.state);
    try w.writeAll(",\"code\":");
    try json.writeString(w, data.code);
    if (data.@"error".len != 0) {
        try w.writeAll(",\"error\":");
        try json.writeString(w, data.@"error");
    }
    try w.writeByte('}');
}

const head = "<!DOCTYPE html>\n<html>\n<head>\n    <meta charset=\"utf-8\">\n" ++
    "    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n    <title>{0s}</title>\n{1s}</head>\n<body>\n" ++
    "<div class=\"wrapper p-base txt-center\">\n    <h3>{0s}</h3>\n";

/// The link to the stylesheet of the Admin UI, if the program has it.
fn stylesheet(e: *Event) Event.Error!Bytes {
    const path = (try auth.apiOf(e)).app.shared.ui_stylesheet;
    if (path.len == 0) return "";
    return e.arena.print("    <link rel=\"stylesheet\" type=\"text/css\" href=\"/_/{s}\">\n", .{path});
}

/// `title` and `text` are constants of this file.
fn page(e: *Event, code: u10, comptime title: Bytes, comptime text: Bytes) Event.Error!void {
    const html = try e.arena.print(head ++ "    <main class=\"m-t-base txt-lg\">\n" ++ text ++
        "    </main>\n    <script>window.close()</script>\n</div>\n</body>\n</html>\n", .{ title, try stylesheet(e) });
    try e.html(code, html);
}

fn failurePage(e: *Event) Event.Error!void {
    return page(e, 400, "Authentication failed", "        <p>You can close this window and go back to the app to try again.</p>\n");
}

fn confirmPage(e: *Event, state: Bytes, key: Bytes, started: Bytes, here: Bytes) Event.Error!void {
    const html = try e.arena.print(head ++
        \\    <main class="m-t-base txt-lg">
        \\        <p>We need an extra confirmation to ensure that it was you who initiated the request.</p>
        \\        <p>The client IP (<strong>{2s}</strong>) that started the authentication is different from the one that was just authorized (<strong>{3s}</strong>).</p>
        \\        <p><strong>If you don't recognize the above IP addresses, please cancel the authentication.</strong></p>
        \\    </main>
        \\    <form action="/api/oauth2-redirect/confirm" method="POST" class="wrapper sm m-t-base">
        \\        <input type="hidden" name="state" value="{4s}">
        \\        <div><button type="submit" name="key" value="{5s}" class="btn lg block">Confirm authentication</button></div>
        \\        <br>
        \\        <div><button type="submit" class="btn lg block transparent danger">Cancel authentication</button></div>
        \\    </form>
        \\</div>
        \\</body>
        \\</html>
        \\
    , .{
        @as(Bytes, "Confirm authentication"),
        try stylesheet(e),
        try escapeHtml(e.arena, started),
        try escapeHtml(e.arena, here),
        try escapeHtml(e.arena, state),
        try escapeHtml(e.arena, key),
    });
    try e.html(200, html);
}

fn rememberAppleName(a: *ApiEvent, code: Bytes, serialized: Bytes) !void {
    const arena = a.event.arena;
    // Nothing large is kept.
    if (code.len > 1000 - apple_name_prefix.len) return error.NameKeyTooLarge;
    const parsed = try json.parse(arena, serialized, .{});
    if (parsed != .object) return error.InvalidName;
    const name = parsed.object.get("name") orelse return;
    if (name != .object) return;
    var parts: [2]Bytes = .{ "", "" };
    for (&parts, [_]Bytes{ "firstName", "lastName" }) |*part, field| {
        if (name.object.get(field)) |v| {
            if (v == .string) part.* = v.string;
        }
    }
    var full: Bytes = try std.mem.concat(arena, u8, &.{ parts[0], " ", parts[1] });
    if (full.len > 150) full = full[0..150];
    full = std.mem.trim(u8, full, " \t\r\n");
    if (full.len == 0) return;
    const shared = a.app.shared;
    const now = auth.nowNanos(a);
    try shared.marks.put(shared.gpa, a.app.io(), try std.mem.concat(arena, u8, &.{ apple_name_prefix, code }), full, now, now + std.time.ns_per_min);
}

/// The name that came with the redirect of `code`, once.
pub fn takeAppleName(a: *ApiEvent, code: Bytes) !?Bytes {
    const shared = a.app.shared;
    const key = try std.mem.concat(a.event.arena, u8, &.{ apple_name_prefix, code });
    const name = try shared.marks.get(a.app.io(), a.event.arena, key, auth.nowNanos(a)) orelse return null;
    shared.marks.remove(shared.gpa, a.app.io(), key);
    return name;
}
