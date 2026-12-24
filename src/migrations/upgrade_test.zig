// Ported from: migrations/1717233556_v0.23_migrate.go (its expectations; upstream has no test)
const std = @import("std");
const bootstrap = @import("../core/bootstrap.zig").bootstrap;
const collections = @import("../core/collections.zig");
const App = @import("../core/App.zig");
const Connection = @import("../db/sqlite.zig").Connection;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The first column of the first row.
fn one(arena: Allocator, app: App, sql: Bytes) !Bytes {
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(sql);
    defer statement.finish();
    if (!try statement.step()) return error.NoRows;
    return switch (statement.column(0)) {
        .text, .blob => |x| arena.dupe(u8, x),
        .integer => |x| arena.print("{d}", .{x}),
        else => "",
    };
}

test "data of v0.22 is upgraded: collections, admins, settings and external auths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const path = try std.fs.path.join(arena, &.{ dir, "data.db" });
        const old = try Connection.open(testing.allocator, testing.io, path, .{});
        defer old.close();
        try old.exec(@embedFile("v022_test.sql"), &.{});
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs.db", .data = "" });

    const b = try bootstrap(testing.allocator, testing.io, dir, .{ .pool = .{ .max_readers = 2 } });
    defer b.deinit();
    const app = b.app;

    const expected = [_][2]Bytes{
        .{ "SELECT count(*) FROM _migrations", "8" },
        .{ "SELECT group_concat(name, ',') FROM (SELECT name FROM sqlite_master WHERE type='table' AND name LIKE '\\_%' ESCAPE '\\' ORDER BY name)", "_authOrigins,_collections,_externalAuths,_mfas,_migrations,_otps,_params,_superusers" },
        // admins
        .{ "SELECT id || ' ' || email || ' ' || verified || ' ' || created FROM _superusers", "admin0000000001 admin@example.com 1 2023-01-01 10:00:00.000Z" },
        .{ "SELECT password FROM _superusers", "$2a$12$abcdefghijklmnopqrstuuO4jXcR1m3lYb0w6k7Qh2Jm8n9pQrStu" },
        .{ "SELECT password || ' ' || username FROM users", "$2a$12$abcdefghijklmnopqrstuuO4jXcR1m3lYb0w6k7Qh2Jm8n9pQrStu users123456" },
        .{ "SELECT count(*) FROM pragma_table_info('users') WHERE name IN ('passwordHash','lastResetSentAt','lastVerificationSentAt')", "0" },
        // external auths
        .{ "SELECT id || ' ' || collectionRef || ' ' || recordRef || ' ' || provider || ' ' || providerId FROM _externalAuths", "external0000001 _pb_users_auth_ user00000000001 google 12345" },
        .{ "SELECT count(*) FROM _params", "1" },
        .{ "SELECT title FROM post_titles", "Hello" },
    };
    for (expected) |case| try testing.expectEqualStrings(case[1], try one(arena, app, case[0]));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "logs.db", .{}));

    const snapshot = app.settings();
    defer snapshot.release();
    const s = &snapshot.value;
    try testing.expectEqualStrings("Old app", s.meta.app_name);
    try testing.expectEqualStrings("https://old.example.com", s.meta.app_url);
    try testing.expect(s.meta.hide_controls);
    try testing.expectEqual(7, s.logs.max_days);
    try testing.expectEqual(4, s.logs.min_level);
    try testing.expect(!s.logs.log_ip);
    try testing.expectEqualStrings("p", s.smtp.password);
    try testing.expectEqual(2525, s.smtp.port);
    try testing.expectEqualStrings("0 1 * * *", s.backups.cron);
    try testing.expectEqualStrings("s", s.backups.s3.secret);
    try testing.expectEqualStrings("files", s.s3.bucket);

    const superusers = try collections.findByNameOrId(app, arena, "_superusers");
    try testing.expectEqualStrings("adminAuthSecret_0000000000000000000000000000000001", superusers.auth.auth_token.secret);
    try testing.expectEqual(1000, superusers.auth.auth_token.duration);
    try testing.expectEqual(1800, superusers.auth.password_reset_token.duration);
    try testing.expectEqual(200, superusers.auth.file_token.duration);

    const users = try collections.findByNameOrId(app, arena, "users");
    try testing.expectEqualStrings("verified=true", users.auth.auth_rule.?);
    try testing.expectEqualStrings("@request.body.name = 'boss'", users.auth.manage_rule.?);
    try testing.expectEqualStrings("id = @request.auth.id && @request.body.name != 'x'", users.update_rule.?);
    try testing.expectEqual(2000, users.auth.auth_token.duration);
    try testing.expectEqual(2, users.auth.password_auth.identity_fields.len);
    try testing.expect(users.auth.oauth2.enabled);
    try testing.expectEqualStrings("gsecret", users.auth.oauth2.getProviderConfig("google").?.client_secret);
    try testing.expect(users.auth.oauth2.getProviderConfig("github") == null);
    try testing.expectEqualStrings("<a href=\"{APP_URL}/verify/{TOKEN}\">go</a>", users.auth.verification_template.body);
    try testing.expectEqual(9, users.fields.getByName("password").?.password.min);
    try testing.expectEqualStrings("blocked.com", users.fields.getByName("email").?.email.except_domains[0]);

    const posts = try collections.findByNameOrId(app, arena, "posts");
    try testing.expectEqualStrings("@request.body.title:isset = false", posts.view_rule.?);
    try testing.expectEqual(2147483647, posts.fields.getByName("authors").?.relation.max_select);
    try testing.expectEqual(10.5, posts.fields.getByName("rank").?.number.max.?);
    try testing.expect(posts.fields.getByName("body").?.editor.convert_urls);
    try testing.expect(posts.fields.getByName("docs").?.file.protected);
    try testing.expectEqual(14, posts.fields.items().len);

    const titles = try collections.findByNameOrId(app, arena, "post_titles");
    try testing.expectEqualStrings("SELECT id, title, created FROM posts", titles.view.view_query);
}

test "encrypted settings of v0.22 are read with the key, and refused without it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = "abcdefghijklmnopqrstuvwxyz012345";
    {
        const path = try std.fs.path.join(arena, &.{ dir, "data.db" });
        const old = try Connection.open(testing.allocator, testing.io, path, .{});
        defer old.close();
        try old.exec(@embedFile("v022_test.sql"), &.{});
        const plain =
            \\{"meta":{"appName":"Secret app","appUrl":"https://x.example.com","senderName":"S","senderAddress":"s@example.com"},"logs":{"maxDays":1}}
        ;
        const encrypted = try @import("../tools/security/encrypt.zig").encrypt(arena, testing.io, plain, key);
        try old.exec("UPDATE `_params` SET `value`=?", &.{.{ .text = encrypted }});
    }
    const options: @import("../core/bootstrap.zig").Options = .{ .pool = .{ .max_readers = 2 } };
    try testing.expectError(error.InvalidSettingsOrMissingEncryptionKey, bootstrap(testing.allocator, testing.io, dir, options));

    // The failed run changed nothing, so it can run again.
    const b = try bootstrap(testing.allocator, testing.io, dir, .{ .pool = .{ .max_readers = 2 }, .encryption_key = key });
    defer b.deinit();
    const snapshot = b.app.settings();
    defer snapshot.release();
    try testing.expectEqualStrings("Secret app", snapshot.value.meta.app_name);
}
