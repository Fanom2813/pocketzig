// Ported from: apis/installer.go
//! The first superuser: with none, a temporary one is made, and its link to the Admin UI is shown.
const std = @import("std");
const builtin = @import("builtin");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const collections = @import("../core/collections.zig");
const record_query = @import("../core/record_query.zig");
const record_tokens = @import("../core/record_tokens.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const expression = @import("../db/expression.zig");
const superusers = @import("../core/record_model_superusers.zig");
const random = @import("../tools/security/random.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Shows the way to the installer; `auth_token` signs the temporary superuser in for 30 minutes.
pub fn link(arena: Allocator, base_url: Bytes, auth_token: Bytes) Allocator.Error!Bytes {
    return arena.print("{s}/_/#/pbinstall/{s}", .{ std.mem.trimEnd(u8, base_url, "/"), auth_token });
}

/// The token of the temporary superuser, or null when a real one exists.
pub fn superuserToken(app: App, arena: Allocator) !?Bytes {
    const collection = try collections.findByNameOrId(app, arena, superusers.collection_name);
    const installer: expression.Expression = .{ .hash = try arena.dupe(expression.Field, &.{
        expression.field("email", superusers.default_installer_email),
    }) };
    const others: expression.Expression = .{ .not = &installer };
    const total = record_query.countRecords(app, arena, collection, &.{others}) catch return null;
    if (total != 0) return null;

    const record = record_query.findFirstRecordByData(app, arena, collection, "email", .{ .text = superusers.default_installer_email }) catch |err| switch (err) {
        error.NoRows => blk: {
            const new = try Record.init(arena, app.io(), collection);
            try new.setEmail(superusers.default_installer_email);
            // Go's SetRandomPassword. Nobody signs in with it.
            var password: [30]u8 = undefined;
            try random.randomString(app.io(), &password, random.default_alphabet);
            try new.setPassword(try arena.dupe(u8, &password));
            var failure: events.Failure = .{};
            try db.save(app, arena, .{ .record = new }, &failure);
            break :blk new;
        },
        else => return err,
    };
    const now = std.Io.Timestamp.now(app.io(), .real);
    return try record_tokens.newStaticAuthToken(record, now.nanoseconds, 30 * std.time.ns_per_min);
}

/// Opens a browser. That it is not there is no failure; the link is printed as well.
pub fn launch(io: std.Io, url: Bytes) void {
    const argv: []const Bytes = switch (builtin.os.tag) {
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    // Not waited for: some of them only return with the browser.
    _ = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch {};
}

const testing = std.testing;
const TestApp = @import("../core/test_app.zig").TestApp;

test "the installer superuser is only made while there is no other" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try testing.expectEqual(null, try superuserToken(t.app, arena));

    const collection = try collections.findByNameOrId(t.app, arena, superusers.collection_name);
    try t.app.exec("DELETE FROM _superusers", &.{}, null);
    for (0..2) |_| {
        try testing.expect((try superuserToken(t.app, arena)).?.len > 0);
        try testing.expectEqual(1, try record_query.countRecords(t.app, arena, collection, &.{}));
    }
    try testing.expectEqualStrings("http://a/_/#/pbinstall/x", try link(arena, "http://a/", "x"));
}
