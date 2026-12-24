// Ported from: examples/base/main.go
const std = @import("std");
const zio = @import("zio");
const pocketzig = @import("pocketzig");
const ui_files = @import("ui_files");

const program = pocketzig.program;
const jsvm = pocketzig.plugins.jsvm;

/// Go prints none of the info lines of the server.
pub const std_options: std.Options = .{ .log_level = .warn };

/// The repository whose releases `update` installs. There is none yet, so the program has no `update`.
const releases: ?struct { owner: []const u8, repo: []const u8 } = null;

/// PocketBase's flags of the plugins, and what they are for.
const Plugins = struct {
    pb: *program.PocketBase,
    hooks_dir: []const u8 = "",
    hooks_watch: bool = true,
    hooks_pool: i64 = 15,
    migrations_dir: []const u8 = "",
    automigrate: bool = true,
    public_dir: []const u8 = "",
    index_fallback: bool = true,
    /// Loaded until the process ends.
    scripts: jsvm.Plugin = undefined,
    migrations: program.migratecmd.Plugin = undefined,
    /// The files of pb_migrations. Their engines are freed when the server starts, after the migrations ran.
    js_migrations: jsvm.migrations.Migrations = undefined,

    fn declare(p: *Plugins) !void {
        const root = p.pb.root;
        try root.flag("hooksDir", .{ .string = &p.hooks_dir }, "the directory with the JS app hooks");
        try root.flag("hooksWatch", .{ .boolean = &p.hooks_watch }, "auto restart the app on pb_hooks file change; it has no effect on Windows");
        try root.flag("hooksPool", .{ .int = &p.hooks_pool }, "the total prewarm goja.Runtime instances for the JS app hooks execution");
        try root.flag("migrationsDir", .{ .string = &p.migrations_dir }, "the directory with the user defined migrations");
        try root.flag("automigrate", .{ .boolean = &p.automigrate }, "enable/disable auto migrations");
        try root.flag("publicDir", .{ .string = &p.public_dir }, "the directory to serve static files");
        try root.flag("indexFallback", .{ .boolean = &p.index_fallback }, "fallback the request to index.html on missing static path, e.g. when pretty urls are used with SPA");
    }

    fn bindScripts(context: *anyopaque, app: pocketzig.core.App) anyerror!void {
        // `main` registers the plugin with this type.
        const p: *Plugins = @ptrCast(@alignCast(context));
        const arena = p.pb.arena;
        const hooks_dir = if (p.hooks_dir.len != 0)
            p.hooks_dir
        else
            try std.fs.path.resolveAlloc(arena, &.{ app.shared.data_dir, "../pb_hooks" });
        var diagnostic: []const u8 = "";
        var config: jsvm.Config = .{ .hooks_dir = hooks_dir, .diagnostic = &diagnostic, .skip_broken = p.hooks_watch };
        // Go's pool of prewarmed runtimes: the engines that are kept.
        config.pool.idle = std.math.cast(u32, @max(p.hooks_pool, 0)) orelse std.math.maxInt(u32);
        // Go has no limit. Here scripts wait for each other only when their engines, which start at half a megabyte,
        // would take a quarter of the memory of the computer.
        const memory = std.process.totalSystemMemory() catch 2 << 30;
        config.pool.max = @max(config.pool.max, config.pool.idle, std.math.lossyCast(u32, memory / 4 / (512 << 10)));
        p.scripts.init(app.shared.gpa, app, config) catch |err| {
            if (diagnostic.len == 0) return err;
            defer app.shared.gpa.free(diagnostic);
            return p.pb.root.fail("{s}", .{diagnostic});
        };
        if (p.hooks_watch) p.pb.watch_hooks = hooks_dir;
        try jsvm.http_binds.bindRequestHooks(&p.scripts, &p.pb.requests);
    }

    fn scriptRoutes(context: *anyopaque, router: *pocketzig.tools.router.Router) anyerror!void {
        // `main` registers the plugin with this type.
        const p: *Plugins = @ptrCast(@alignCast(context));
        try jsvm.http_binds.bind(&p.scripts, router);
    }

    fn releaseMigrations(context: ?*anyopaque, e: *pocketzig.core.events.ServeEvent, chain: *pocketzig.core.events.ServeHook.Chain) anyerror!void {
        // `bindMigrations` binds it with this type.
        const p: *Plugins = @ptrCast(@alignCast(context.?));
        _ = e;
        p.js_migrations.release();
        try chain.next();
    }

    fn bindMigrations(context: *anyopaque, app: pocketzig.core.App) anyerror!void {
        // `main` registers the plugin with this type.
        const p: *Plugins = @ptrCast(@alignCast(context));
        const dir = if (p.migrations_dir.len != 0)
            p.migrations_dir
        else
            try std.fs.path.resolveAlloc(p.pb.arena, &.{ p.pb.data_dir, "../pb_migrations" });
        p.migrations.config = .{ .automigrate = p.automigrate, .dir = dir };
        const hooks_dir = if (p.hooks_dir.len != 0)
            p.hooks_dir
        else
            try std.fs.path.resolveAlloc(p.pb.arena, &.{ app.shared.data_dir, "../pb_hooks" });
        var diagnostic: []const u8 = "";
        p.js_migrations.init(app.shared.gpa, app, .{ .dir = dir, .hooks_dir = hooks_dir, .diagnostic = &diagnostic }) catch |err| {
            if (diagnostic.len == 0) return err;
            defer app.shared.gpa.free(diagnostic);
            return p.pb.root.fail("{s}", .{diagnostic});
        };
        try p.pb.migrations.appendSlice(p.pb.arena, p.js_migrations.list.items);
        _ = try app.hooks().on_serve.bind(.{ .ctx = p, .call = releaseMigrations });
        try p.migrations.bind(&p.pb.requests);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = pocketzig.program.mimalloc;
    const runtime = try zio.Runtime.init(gpa, .{ .executors = .auto, .thread_pool = .{ .max_threads = 64 } });
    defer runtime.deinit();
    const io = runtime.io();
    const arena = init.arena.allocator();

    const given = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, given.len);
    for (args, given) |*to, from| to.* = from;

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var err = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    var in_buffer: [256]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    const color = init.environ_map.get("NO_COLOR") == null and
        !std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb") and
        try std.Io.File.stdout().isTty(io);

    var pb: program.PocketBase = undefined;
    try pb.init(gpa, io, arena, init.environ_map, args, .{
        .admin_ui = program.ui.handler(ui_files.files),
        .ui_stylesheet = program.ui.stylesheet(ui_files.files),
    });

    var plugins: Plugins = .{ .pb = &pb, .public_dir = try pb.beside(arena, args, "pb_public") };
    try plugins.declare();
    pb.parseFlags();
    try pb.use(.{ .context = &plugins, .bind = Plugins.bindScripts, .routes = Plugins.scriptRoutes });
    plugins.migrations = .{ .config = .{ .dir = "" }, .app = &pb.app, .migrations = &pb.migrations };
    try pb.use(.{ .context = &plugins, .bind = Plugins.bindMigrations });
    try pb.root.add(try plugins.migrations.command(arena));
    var updates: program.ghupdate.Plugin = undefined;
    if (releases) |from| {
        updates = .{ .config = .{ .owner = from.owner, .repo = from.repo }, .app = &pb.app, .current_version = pocketzig.version };
        try pb.root.add(try updates.command(arena));
    }
    pb.public = .{ .dir = plugins.public_dir, .index_fallback = plugins.index_fallback };

    // A restart runs this program again, with the same arguments.
    if (args.len > 0) {
        const again = try arena.dupe([]const u8, args);
        again[0] = try std.process.executablePathAlloc(io, arena);
        program.setRestartArgv(again);
    }

    pb.start(.{ .out = &out.interface, .err = &err.interface, .in = &in.interface, .color = color }) catch |failure| {
        const message = if (failure == error.CommandFailed) pb.root.message else @errorName(failure);
        try out.interface.flush();
        try err.interface.print("{s} {s}\n", .{ try program.logTime(arena, io, init.environ_map), message });
        try err.interface.flush();
        return 1;
    };
    try out.interface.flush();
    return 0;
}
