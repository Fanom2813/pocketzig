// Ported from: core/migrations_list.go (only SystemMigrations)
// Ported from: core/base.go (RunSystemMigrations, RunAllMigrations)
//! The system migrations and what they get to work with.
const std = @import("std");
const migrations = @import("../core/migrations.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const App = @import("../core/App.zig");
const Collection = @import("../core/Collection.zig");
const Connection = @import("../db/sqlite.zig").Connection;
const Allocator = std.mem.Allocator;

/// One run: the app is bound to a transaction of each database.
pub const Tx = struct {
    app: App,
    arena: Allocator,

    pub fn connection(tx: *Tx) *Connection {
        return tx.app.tx.?.connection();
    }

    pub fn exec(tx: *Tx, sql: []const u8) !void {
        try tx.connection().exec(sql, &.{});
    }

    pub fn save(tx: *Tx, c: *Collection) !void {
        var failure: events.Failure = .{};
        db.save(tx.app, tx.arena, .{ .collection = c }, &failure) catch |err| return tx.report(c, err, failure);
    }

    pub fn saveNoValidate(tx: *Tx, c: *Collection) !void {
        var failure: events.Failure = .{};
        db.saveNoValidate(tx.app, tx.arena, .{ .collection = c }, &failure) catch |err| return tx.report(c, err, failure);
    }

    fn report(tx: *Tx, c: *Collection, err: anyerror, failure: events.Failure) anyerror {
        std.log.warn("migration failed to save {s}: {s}", .{ c.name, db.describe(tx.arena, err, failure) catch @errorName(err) });
        return err;
    }
};

pub const Migrations = migrations.Migrations(Tx);

/// In the order of their names.
pub const list = [_]Migrations.Migration{
    @import("1640988000_aux_init.zig").migration,
    @import("1640988000_init.zig").migration,
    @import("1717233556_v0.23_migrate.zig").migration,
    @import("1717233557_v0.23_migrate2.zig").migration,
    @import("1717233558_v0.23_migrate3.zig").migration,
    @import("1717233559_v0.23_migrate4.zig").migration,
    @import("1763020353_update_default_auth_alert_templates.zig").migration,
    @import("1778828400_normalize_indexes.zig").migration,
};

/// Applies the system migrations and then `app_migrations` that are not applied yet, all in one
/// transaction of each database. The names of the applied ones are in `arena`.
pub fn run(app: App, arena: Allocator, app_migrations: []const Migrations.Migration) ![]const []const u8 {
    var all: Migrations.List = .{};
    for (list) |m| try all.add(arena, m);
    for (app_migrations) |m| try all.add(arena, m);

    const Run = struct {
        arena: Allocator,
        list: *const Migrations.List,
        applied: []const []const u8 = &.{},

        fn aux(r: *@This(), outer: App) anyerror!void {
            try outer.runInTransaction(r, main);
        }
        fn main(r: *@This(), inner: App) anyerror!void {
            var runner: Migrations.Runner = .{ .list = r.list };
            var tx: Tx = .{ .app = inner, .arena = r.arena };
            r.applied = runner.up(r.arena, &tx) catch |err| {
                if (runner.failed) |file| std.log.warn("failed to apply migration {s}: {t}", .{ file, err });
                return err;
            };
        }
    };
    var state: Run = .{ .arena = arena, .list = &all };
    try app.auxRunInTransaction(&state, Run.aux);
    return state.applied;
}
