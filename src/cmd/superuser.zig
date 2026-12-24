// Ported from: cmd/superuser.go
//! `superuser`: create, update, upsert, delete, otp and ips.
const std = @import("std");
const Command = @import("Command.zig");
const App = @import("../core/App.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const collections = @import("../core/collections.zig");
const record_query = @import("../core/record_query.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const settings_query = @import("../core/settings_query.zig");
const superusers = @import("../core/record_model_superusers.zig");
const Otp = @import("../core/otp_model.zig").Otp;
const is = @import("../tools/validation/is.zig");
const random = @import("../tools/security/random.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// `app` is read when a command runs, so it may be opened after the commands are made.
pub fn new(arena: Allocator, app: *const ?App) Allocator.Error!*Command {
    const command = try Command.create(arena, .{ .arena = arena, .use = "superuser", .short = "Manage superusers" });
    const Sub = struct { Bytes, Bytes, Bytes, Command.Run };
    for ([_]Sub{
        .{ "upsert", "superuser upsert test@example.com 1234567890", "Creates, or updates if email exists, a single superuser", upsert },
        .{ "create", "superuser create test@example.com 1234567890", "Creates a new superuser", create },
        .{ "update", "superuser update test@example.com 1234567890", "Changes the password of a single superuser", update },
        .{ "delete", "superuser delete test@example.com", "Deletes an existing superuser", delete },
        .{ "otp", "superuser otp test@example.com", "Creates a new OTP for the specified superuser", otp },
        .{ "ips", "superuser ips 127.0.0.1 10.0.0.0/24", "Updates the superuser IPs whitelist setting (the IPs/subnets arguments must be space separated; leave empty to clear the whitelist restriction)", ips },
    }) |sub| {
        try command.add(try .create(arena, .{
            .arena = arena,
            .use = sub[0],
            .example = sub[1],
            .short = sub[2],
            .run = sub[3],
            .silence_usage = true,
            // Only read through.
            .context = @constCast(app),
        }));
    }
    return command;
}

fn appOf(command: *Command) !App {
    // `new` sets the context to this type.
    const app: *const ?App = @ptrCast(@alignCast(command.context.?));
    return app.* orelse command.fail("the app is not bootstrapped", .{});
}

fn requireEmail(command: *Command, args: []const Bytes) !Bytes {
    if (args.len == 0 or args[0].len == 0 or !is.emailFormat(args[0])) return command.fail("invalid or missing email address", .{});
    return args[0];
}

fn requirePair(command: *Command, args: []const Bytes) !void {
    if (args.len != 2) return command.fail("missing email and password arguments", .{});
    if (args[0].len == 0 or !is.emailFormat(args[0])) return command.fail("missing or invalid email address", .{});
}

fn collectionOf(command: *Command, app: App) !*const Collection {
    return collections.findByNameOrId(app, command.arena, superusers.collection_name) catch |err|
        command.fail("failed to fetch \"{s}\" collection: {t}", .{ superusers.collection_name, err });
}

fn save(command: *Command, app: App, record: *Record, comptime what: Bytes, args: anytype) !void {
    var failure: events.Failure = .{};
    db.save(app, command.arena, .{ .record = record }, &failure) catch |err|
        return command.fail(what ++ ": {s}", args ++ .{try db.describe(command.arena, err, failure)});
}

/// The record with the email and password given, saved.
fn store(command: *Command, app: App, record: *Record, args: []const Bytes, comptime what: Bytes) !void {
    try record.setEmail(args[0]);
    try record.setPassword(args[1]);
    try save(command, app, record, what, .{});
}

fn upsert(command: *Command, args: []const Bytes) anyerror!void {
    try requirePair(command, args);
    const app = try appOf(command);
    const collection = try collectionOf(command, app);
    // Go takes any failure of the lookup as a new one; saving fails then, on the same email.
    const record = record_query.findAuthRecordByEmail(app, command.arena, collection, args[0]) catch
        try Record.init(command.arena, app.io(), collection);
    try store(command, app, record, args, "failed to upsert superuser account");
    try command.success("Successfully saved superuser \"{s}\"!", .{try record.email()});
}

fn create(command: *Command, args: []const Bytes) anyerror!void {
    try requirePair(command, args);
    const app = try appOf(command);
    const record = try Record.init(command.arena, app.io(), try collectionOf(command, app));
    try store(command, app, record, args, "failed to create new superuser account");
    try command.success("Successfully created new superuser \"{s}\"!", .{try record.email()});
}

fn update(command: *Command, args: []const Bytes) anyerror!void {
    try requirePair(command, args);
    const app = try appOf(command);
    const record = record_query.findAuthRecordByEmail(app, command.arena, try collectionOf(command, app), args[0]) catch
        return command.fail("superuser with email \"{s}\" doesn't exist", .{args[0]});
    try record.setPassword(args[1]);
    try save(command, app, record, "failed to change superuser \"{s}\" password", .{try record.email()});
    try command.success("Successfully changed superuser \"{s}\" password!", .{try record.email()});
}

fn delete(command: *Command, args: []const Bytes) anyerror!void {
    const email = try requireEmail(command, args);
    const app = try appOf(command);
    const record = record_query.findAuthRecordByEmail(app, command.arena, try collectionOf(command, app), email) catch
        return command.colored("33", "superuser \"{s}\" is missing or already deleted", .{email});
    var failure: events.Failure = .{};
    db.delete(app, command.arena, .{ .record = record }, &failure) catch |err|
        return command.fail("failed to delete superuser \"{s}\": {s}", .{ try record.email(), try db.describe(command.arena, err, failure) });
    try command.success("Successfully deleted superuser \"{s}\"!", .{try record.email()});
}

fn otp(command: *Command, args: []const Bytes) anyerror!void {
    const email = try requireEmail(command, args);
    const app = try appOf(command);
    const record = record_query.findAuthRecordByEmail(app, command.arena, try collectionOf(command, app), email) catch
        return command.fail("superuser with email \"{s}\" doesn't exist", .{email});
    const config = record.collection.auth.otp;
    if (!config.enabled) return command.fail("OTP auth is not enabled for the _superusers collection", .{});
    const length = std.math.cast(usize, config.length) orelse return command.fail("invalid OTP length", .{});
    const pass = try command.arena.alloc(u8, length);
    try random.randomString(app.io(), pass, "1234567890");

    const model = try Otp.init(app, command.arena);
    try model.setCollectionRef(record.collection.id);
    try model.setRecordRef(record.id);
    try model.setPassword(pass);
    var failure: events.Failure = .{};
    model.save(app, command.arena, &failure) catch |err|
        return command.fail("failed to create OTP: {s}", .{try db.describe(command.arena, err, failure)});

    try command.colored("42;30", "Successfully created OTP for superuser \"{s}\":", .{try record.email()});
    try command.success("├─ Id:    {s}", .{model.record.id});
    try command.success("├─ Pass:  {s}", .{pass});
    try command.success("└─ Valid: {d}s\n", .{config.duration});
}

fn ips(command: *Command, args: []const Bytes) anyerror!void {
    const app = try appOf(command);
    var settings = try settings_query.cloneCurrent(app, command.arena);
    settings.superuser_ips = args;
    var failure: events.Failure = .{};
    settings_query.save(app, command.arena, &settings, &failure) catch |err|
        return command.fail("{s}", .{try db.describe(command.arena, err, failure)});
    if (args.len == 0) return command.success("Successfully cleared SuperuserIPs setting!", .{});
    try command.colored("42;30", "Successfully updated SuperuserIPs setting:", .{});
    const snapshot = app.settings();
    defer snapshot.release();
    const saved = snapshot.value.superuser_ips;
    for (saved, 0..) |ip, i| try command.success("{s} {s}", .{ if (i + 1 == saved.len) "└─" else "├─", ip });
}

// Ported from: cmd/superuser_test.go
const testing = std.testing;
const TestApp = @import("../core/test_app.zig").TestApp;
const bcrypt = @import("../tools/security/bcrypt.zig");

const Fixture = struct {
    t: TestApp,
    app: ?App,

    fn init(f: *Fixture) !void {
        f.t = try TestApp.init();
        f.app = f.t.app;
    }

    fn deinit(f: *Fixture) void {
        f.t.deinit();
    }

    /// Runs `superuser ...`; false when it fails.
    fn run(f: *Fixture, args: []const Bytes) !bool {
        const arena = f.t.arena.allocator();
        const command = try new(arena, &f.app);
        var out: std.Io.Writer.Allocating = .init(arena);
        command.execute(args, .{ .out = &out.writer, .err = &out.writer }) catch |err| switch (err) {
            error.CommandFailed => return false,
            else => return err,
        };
        return true;
    }

    fn find(f: *Fixture, email: Bytes) !*Record {
        const arena = f.t.arena.allocator();
        const collection = try collections.findByNameOrId(f.t.app, arena, superusers.collection_name);
        return record_query.findAuthRecordByEmail(f.t.app, arena, collection, email);
    }

    fn passwordMatches(f: *Fixture, email: Bytes, password: Bytes) !bool {
        const record = try f.find(email);
        return bcrypt.verify(f.t.app.io(), password, record.getRaw("password").password.hash);
    }
};

const Case = struct { Bytes, Bytes, bool };

fn saving(comptime sub: Bytes, cases: []const Case) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for (cases) |case| {
        errdefer std.debug.print("case {s} {s} {s}\n", .{ sub, case[0], case[1] });
        try testing.expectEqual(case[2], !try f.run(&.{ sub, case[0], case[1] }));
        if (!case[2]) try testing.expect(try f.passwordMatches(case[0], case[1]));
    }
}

test "SuperuserUpsertCommand" {
    try saving("upsert", &.{
        .{ "", "", true },
        .{ "", "1234567890", true },
        .{ "invalid", "1234567890", true },
        .{ "test@example.com", "", true },
        .{ "test_new@example.com", "1234567", true },
        .{ "test@example.com", "1234567890!", false },
        .{ "test_new@example.com", "1234567890!", false },
    });
}

test "SuperuserCreateCommand" {
    try saving("create", &.{
        .{ "", "", true },
        .{ "", "1234567890", true },
        .{ "invalid", "1234567890", true },
        .{ "test@example.com", "1234567890", true },
        .{ "test@example.com", "", true },
        .{ "test_new@example.com", "1234567", true },
        .{ "test_new@example.com", "12345678", false },
    });
}

test "SuperuserUpdateCommand" {
    try saving("update", &.{
        .{ "", "", true },
        .{ "", "1234567890", true },
        .{ "invalid", "1234567890", true },
        .{ "test_missing@example.com", "1234567890", true },
        .{ "test@example.com", "", true },
        .{ "test_new@example.com", "1234567", true },
        .{ "test@example.com", "12345678", false },
    });
}

test "SuperuserDeleteCommand" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]struct { Bytes, bool }{
        .{ "", true },
        .{ "invalid", true },
        .{ "test_missing@example.com", false },
        .{ "test@example.com", false },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case[0]});
        try testing.expectEqual(case[1], !try f.run(&.{ "delete", case[0] }));
        if (!case[1]) try testing.expectError(error.NoRows, f.find(case[0]));
    }
}

test "SuperuserOTPCommand" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const app = f.t.app;
    const arena = f.t.arena.allocator();
    const otp_query = @import("../core/otp_query.zig");
    var failure: events.Failure = .{};
    const found = try collections.findByNameOrId(app, arena, superusers.collection_name);
    for (try otp_query.findAllByCollection(app, arena, found.id)) |model| {
        try db.delete(app, arena, .{ .record = model.record }, &failure);
    }
    for ([_]struct { Bytes, bool, bool }{
        .{ "", true, true },
        .{ "invalid", true, true },
        .{ "test_missing@example.com", true, true },
        .{ "test@example.com", true, false },
        .{ "test@example.com", false, true },
    }) |case| {
        errdefer std.debug.print("case {s} {}\n", .{ case[0], case[1] });
        const collection = try collections.findByNameOrId(app, arena, superusers.collection_name);
        collection.auth.otp.enabled = case[1];
        try db.saveNoValidate(app, arena, .{ .collection = collection }, &failure);
        try testing.expectEqual(case[2], !try f.run(&.{ "otp", case[0] }));
        if (!case[2]) try testing.expectEqual(1, (try otp_query.findAllByRecord(app, arena, try f.find(case[0]))).len);
    }
}
