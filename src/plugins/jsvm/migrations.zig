// Partial port of: plugins/jsvm/jsvm.go (registerMigrations, filesContent; missing: OnInit)
//! The migrations of `pb_migrations`. Each file runs once in an engine of its own, which stays for the `up` and
//! `down` that it registers with `migrate`, until `release`.
const std = @import("std");
const jsvm = @import("jsvm.zig");
const bindings = @import("bindings.zig");
const Engine = @import("engine.zig");
const system = @import("../../migrations/system.zig");
const App = @import("../../core/App.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.jsvm);

pub const Config = struct {
    dir: Bytes,
    hooks_dir: Bytes,
    engine: Engine.Options = .{ .error_text = bindings.errorText, .stack_size = 8 << 20 },
    /// Gets why `init` failed to run a file, in `gpa`; the caller frees it.
    diagnostic: ?*Bytes = null,
};

/// A file and its engine.
pub const File = struct {
    owner: *Migrations,
    name: Bytes,
    /// Null once released.
    engine: ?*Engine = null,
    state: jsvm.HookState = undefined,
};

/// One call of `migrate`.
const Registration = struct { file: *File, up: Value, down: Value };

pub const Migrations = struct {
    gpa: Allocator,
    app: App,
    /// Owns the names, the files and the registrations.
    arena: std.heap.ArenaAllocator,
    context: jsvm.Context,
    options: Engine.Options,
    registrations: std.ArrayList(*Registration) = .empty,
    files: std.ArrayList(*File) = .empty,
    /// For the runner, sorted by file name; borrows from here.
    list: std.ArrayList(system.Migrations.Migration) = .empty,

    /// Runs the files of the dir, in the order of their names. A missing dir has none. `m` must not move until
    /// `deinit`.
    pub fn init(m: *Migrations, gpa: Allocator, app: App, config: Config) !void {
        m.* = .{ .gpa = gpa, .app = app, .arena = .init(gpa), .context = undefined, .options = config.engine };
        errdefer m.deinit();
        const arena = m.arena.allocator();
        const io = app.io();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = try arena.dupe(u8, buffer[0..try std.process.currentPath(io, &buffer)]);
        m.context = .{ .app = app, .cwd = cwd, .hooks_dir = try std.fs.path.resolveAlloc(arena, &.{ cwd, config.hooks_dir }) };

        var dir = std.Io.Dir.cwd().openDir(io, config.dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        var names: std.ArrayList(Bytes) = .empty;
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, ".js") and !std.mem.endsWith(u8, entry.name, ".ts")) continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
        std.mem.sort(Bytes, names.items, {}, lessThan);

        for (names.items) |name| {
            const source = try dir.readFileAlloc(io, name, gpa, .limited(16 << 20));
            defer gpa.free(source);
            try m.load(name, source, config.diagnostic);
        }
    }

    fn load(m: *Migrations, name: Bytes, source: Bytes, diagnostic: ?*Bytes) !void {
        const arena = m.arena.allocator();
        const file = try arena.create(File);
        file.* = .{ .owner = m, .name = name };
        try m.files.ensureUnusedCapacity(arena, 1);
        const engine = try Engine.init(m.gpa, m.options);
        {
            errdefer engine.deinit();
            engine.enter(try engine.options.room(0));
            try file.state.init(&m.context, engine);
        }
        // `release` frees both from here on.
        file.engine = engine;
        m.files.appendAssumeCapacity(file);
        defer engine.leave();
        file.state.migrating = file;
        const global = engine.global();
        defer engine.free(global);
        try engine.setFunction(global, "migrate", migrate);
        const value = engine.eval(source, try arena.dupeSentinel(u8, name, 0)) catch |err| {
            if (diagnostic) |to| to.* = try m.gpa.print("failed to run migration {s}: {s}", .{
                name, if (err == error.Script) engine.thrown.message else @errorName(err),
            });
            return err;
        };
        engine.free(value);
    }

    fn migrate(call: *Call, up: Value, down: Value) !void {
        const file = jsvm.HookState.of(call.engine).migrating orelse return error.MigrationsAreRegisteredAtTheStart;
        const m = file.owner;
        for ([_]Value{ up, down }) |function| {
            if (!function.isNil() and !call.engine.isFunction(function)) return error.NotAFunction;
        }
        const arena = m.arena.allocator();
        const registration = try arena.create(Registration);
        try m.registrations.ensureUnusedCapacity(arena, 1);
        try m.list.ensureUnusedCapacity(arena, 1);
        registration.* = .{ .file = file, .up = call.engine.dup(up), .down = call.engine.dup(down) };
        m.registrations.appendAssumeCapacity(registration);
        m.list.appendAssumeCapacity(.{ .file = file.name, .up = Direction(.up).run, .down = Direction(.down).run, .context = registration });
    }

    fn Direction(comptime direction: enum { up, down }) type {
        return struct {
            fn run(tx: *system.Tx, context: ?*anyopaque) anyerror!void {
                const registration: *const Registration = @ptrCast(@alignCast(context.?)); // set by `migrate`
                const function = @field(registration, @tagName(direction));
                const file = registration.file;
                const engine = file.engine orelse return error.MigrationUnloaded;
                if (function.isNil()) return;
                engine.enter(try engine.options.room(0));
                defer engine.leave();
                const state = &file.state;
                state.base.app = tx.app;
                state.base.global_app = tx.app;
                state.base.arena = tx.arena;
                state.base.failure = .{};
                defer {
                    state.base.app = file.owner.app;
                    state.base.global_app = file.owner.app;
                    state.base.arena = state.arena.allocator();
                }
                call(engine, state, tx, function) catch |err| {
                    log.warn("failed to run migration {s}: {s}", .{
                        file.name, if (err == error.Script) engine.thrown.message else @errorName(err),
                    });
                    return err;
                };
            }

            fn call(engine: *Engine, state: *jsvm.HookState, tx: *system.Tx, function: Value) !void {
                const app = try tx.arena.create(App);
                app.* = tx.app;
                const object = try engine.wrap(state.base.classes.app, app);
                defer engine.free(object);
                const result = try engine.call(function, .undef, &.{object});
                defer engine.free(result);
                try engine.rejection(result);
            }
        };
    }

    fn releaseFile(m: *Migrations, file: *File) void {
        const engine = file.engine orelse return;
        var i = m.registrations.items.len;
        while (i > 0) {
            i -= 1;
            const registration = m.registrations.items[i];
            if (registration.file != file) continue;
            engine.free(registration.up);
            engine.free(registration.down);
            registration.up = .undef;
            registration.down = .undef;
        }
        file.state.deinit(engine);
        engine.deinit();
        file.engine = null;
    }

    /// Frees the engines. The migrations of the list can not run afterwards. No migration may be running.
    pub fn release(m: *Migrations) void {
        for (m.files.items) |file| m.releaseFile(file);
    }

    pub fn deinit(m: *Migrations) void {
        m.release();
        m.arena.deinit();
    }
};

fn lessThan(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}
