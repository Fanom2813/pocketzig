// Partial port of: pocketbase.go (missing: DBConnect, the idle connection options, the check of modernc
// dependencies; the query timeout applies to the whole app as one option of the pool)
// Partial port of: apis/serve.go (the start of the server around `apis/serve.zig`: addresses, start banner,
// installer. Missing: HTTPS and certificates, the www redirects)
//! The program: configuration, the life of the app around one command, and `serve`.
//!
//! The arguments and environment are given to `init`, which the program calls once. Hooks and routes that have
//! no argument of their own find the running program in the variables at the end.
const std = @import("std");
const zio = @import("zio");
const libc = @import("c");
const dusty = @import("dusty");
pub const Command = @import("cmd/Command.zig");
const serve_command = @import("cmd/serve.zig");
const superuser_command = @import("cmd/superuser.zig");
pub const ui = @import("ui/ui.zig");
pub const ghupdate = @import("plugins/ghupdate/ghupdate.zig");
pub const migratecmd = @import("plugins/migratecmd/migratecmd.zig");
const installer = @import("apis/installer.zig");
const http_client = @import("tools/net/http_client.zig");
const isPublic = @import("tools/net/address.zig").isPublic;
const request_hooks = @import("apis/request_hooks.zig");
const system = @import("migrations/system.zig");
const api_base = @import("apis/base.zig");
const api_serve = @import("apis/serve.zig");
const bootstrapping = @import("core/bootstrap.zig");
const events = @import("core/events.zig");
const App = @import("core/App.zig");
const DateTime = @import("tools/types/DateTime.zig");
const Router = @import("tools/router/Router.zig");
const Event = @import("tools/router/Event.zig");
const version = @import("build_options").version;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const Config = struct {
    hide_start_banner: bool = false,
    default_dev: bool = false,
    /// When empty, `pb_data` beside the program.
    default_data_dir: Bytes = "",
    default_encryption_env: Bytes = "",
    /// Seconds.
    default_query_timeout: i64 = 30,
    data_max_readers: u32 = 120,
    /// The Admin UI, from `ui.handler`.
    admin_ui: ?Router.Handler = null,
    /// `ui.stylesheet` of the same files.
    ui_stylesheet: Bytes = "",
};

/// What adds hooks to the app. `bind` runs once the databases are open and before OnBootstrap.
pub const Plugin = struct {
    context: *anyopaque,
    bind: *const fn (context: *anyopaque, app: App) anyerror!void,
    /// Adds routes, after PocketBase's own and before OnServe.
    routes: ?*const fn (context: *anyopaque, router: *Router) anyerror!void = null,
};

/// mimalloc as the program's allocator. It is thread safe.
pub const mimalloc: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = mimallocAlloc,
    .resize = mimallocResize,
    .remap = mimallocRemap,
    .free = mimallocFree,
} };

fn returnMemory() void {
    libc.mi_collect(true);
}

fn mimallocAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    return @ptrCast(libc.mi_malloc_aligned(len, alignment.toByteUnits()));
}

fn mimallocResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
    return libc.mi_expand(memory.ptr, len) != null;
}

fn mimallocRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, _: usize) ?[*]u8 {
    return @ptrCast(libc.mi_realloc_aligned(memory.ptr, len, alignment.toByteUnits()));
}

fn mimallocFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    libc.mi_free(memory.ptr);
}

/// The files served at `/`.
pub const Public = struct { dir: Bytes, index_fallback: bool = true };

pub const PocketBase = struct {
    gpa: Allocator,
    io: Io,
    /// Lives as long as the program.
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    /// The arguments, the program's name first.
    args: []const Bytes,
    config: Config,
    root: *Command,
    plugins: std.ArrayList(Plugin) = .empty,
    public: ?Public = null,
    watch_hooks: ?Bytes = null,
    /// The hooks of the requests, bound from `Plugin.bind` and dropped with the app.
    requests: request_hooks.Hooks,
    /// What the app sends requests with: S3, sign-in providers, `$http`.
    http: http_client.Client,
    /// For addresses that a user chose: only public ones.
    safe_http: http_client.Client,
    /// The migrations of the program. `serve` applies them after the system ones.
    migrations: std.ArrayList(system.Migrations.Migration) = .empty,

    dev: bool,
    data_dir: Bytes,
    encryption_env: Bytes,
    query_timeout: i64,

    booted: ?bootstrapping.Bootstrapped = null,
    /// Set while the app is bootstrapped; the commands read it.
    app: ?App = null,

    /// `pb` must not move afterwards. `gpa` must be thread safe.
    pub fn init(
        pb: *PocketBase,
        gpa: Allocator,
        io: Io,
        arena: Allocator,
        environ: *const std.process.Environ.Map,
        args: []const Bytes,
        config: Config,
    ) !void {
        const name = if (args.len > 0) std.fs.path.basename(args[0]) else "pocketzig";
        const root = try Command.create(arena, .{
            .arena = arena,
            .use = name,
            .short = try arena.print("{s} CLI", .{name}),
            .version = version,
            .ignore_unknown = true,
        });
        pb.* = .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .environ = environ,
            .args = args,
            .config = config,
            .root = root,
            .requests = .init(gpa, io),
            .http = .init(gpa, io, .{}),
            .safe_http = .init(gpa, io, .{ .allow = isPublic }),
            .dev = config.default_dev,
            .data_dir = if (config.default_data_dir.len != 0) config.default_data_dir else try pb.beside(arena, args, "pb_data"),
            .encryption_env = config.default_encryption_env,
            .query_timeout = config.default_query_timeout,
        };
        try root.flag("dir", .{ .string = &pb.data_dir }, "the PocketBase data directory");
        try root.flag("encryptionEnv", .{ .string = &pb.encryption_env }, "the env variable whose value of 32 characters will be used \nas encryption key for the app settings (default none)");
        try root.flag("dev", .{ .boolean = &pb.dev }, "enable dev mode, aka. printing logs and sql statements to the console");
        try root.flag("queryTimeout", .{ .int = &pb.query_timeout }, "the default SELECT queries timeout in seconds");
        pb.parseFlags();
    }

    /// A path beside the program, as Go's defaults are.
    pub fn beside(_: *const PocketBase, arena: Allocator, args: []const Bytes, name: Bytes) Allocator.Error!Bytes {
        const program = if (args.len > 0) args[0] else "";
        return std.fs.path.resolveAlloc(arena, &.{ std.fs.path.dirname(program) orelse ".", name });
    }

    /// Reads the flags declared so far, so that they are known before the bootstrap. What is wrong with them
    /// is said by the command.
    pub fn parseFlags(pb: *PocketBase) void {
        if (pb.args.len == 0) return;
        _ = pb.root.parse(pb.args[1..]) catch {};
        pb.root.message = "";
    }

    pub fn use(pb: *PocketBase, plugin: Plugin) Allocator.Error!void {
        try pb.plugins.append(pb.arena, plugin);
    }

    /// Adds `superuser` and `serve`, then `execute`.
    pub fn start(pb: *PocketBase, streams: Command.Streams) !void {
        try pb.root.add(try superuser_command.new(pb.arena, &pb.app));
        try pb.root.add(try serve_command.new(pb.arena, .{
            .show_start_banner = !pb.config.hide_start_banner,
            .context = pb,
            .serve = serve,
        }));
        try pb.execute(streams);
    }

    /// Bootstraps the app unless the arguments need none, runs the command until it ends or the program is
    /// told to stop, and terminates the app. On `error.CommandFailed` `root.message` says why.
    pub fn execute(pb: *PocketBase, streams: Command.Streams) !void {
        if (!pb.skipBootstrap()) pb.bootstrap() catch |err| {
            if (err == error.CommandFailed) return err;
            return pb.root.fail("{t}", .{err});
        };
        defer pb.terminate();
        var watcher: ?@import("plugins/jsvm/watch.zig").Watch = if (pb.watch_hooks) |path|
            if (pb.app) |app| @import("plugins/jsvm/watch.zig").start(app, path) else null
        else
            null;
        defer if (watcher) |*task| task.stop(pb.io);
        try pb.runUntilStopped(streams);
    }

    fn skipBootstrap(pb: *PocketBase) bool {
        if (pb.booted != null) return true;
        const args = if (pb.args.len > 0) pb.args[1..] else pb.args;
        _ = pb.root.find(args) catch return true;
        for (args) |arg| {
            // No command declares a flag of these names.
            for ([_]Bytes{ "-h", "--help", "-v", "--version" }) |flag| if (std.mem.eql(u8, arg, flag)) return true;
        }
        return false;
    }

    pub fn bootstrap(pb: *PocketBase) !void {
        const key = if (pb.encryption_env.len == 0) "" else pb.environ.get(pb.encryption_env) orelse "";
        binding = pb;
        defer binding = null;
        pb.booted = try bootstrapping.bootstrap(pb.gpa, pb.io, pb.data_dir, .{
            .pool = .{
                .max_readers = pb.config.data_max_readers,
                .query_timeout = if (pb.query_timeout > 0) .fromSeconds(pb.query_timeout) else null,
            },
            .encryption_key = key,
            .dev = pb.dev,
            .restart = restart,
            .http = pb.http.interface(),
            .bind = bindPlugins,
        });
        pb.app = pb.booted.?.app;
        pb.app.?.shared.dev = pb.dev;
    }

    fn bindPlugins(app: App) anyerror!void {
        const pb = binding.?; // set by `bootstrap` around the call
        app.shared.dev = pb.dev;
        app.shared.encryption_env = pb.encryption_env;
        app.shared.return_memory = returnMemory;
        app.shared.safe_http = pb.safe_http.interface();
        app.shared.ui_stylesheet = pb.config.ui_stylesheet;
        for (pb.plugins.items) |plugin| try plugin.bind(plugin.context, app);
    }

    pub fn terminate(pb: *PocketBase) void {
        defer {
            pb.requests.deinit();
            pb.requests = .init(pb.gpa, pb.io);
            inline for (.{ &pb.http, &pb.safe_http }) |client| {
                client.deinit();
                client.* = .init(pb.gpa, pb.io, client.config);
            }
        }
        const booted = pb.booted orelse return;
        pb.booted = null;
        pb.app = null;
        booted.terminate();
    }

    fn command(pb: *PocketBase, streams: Command.Streams, done: *Io.Event) anyerror!void {
        defer done.set(pb.io);
        return pb.root.execute(if (pb.args.len > 0) pb.args[1..] else pb.args, streams);
    }

    /// SIGINT and SIGTERM cancel the command, which stops the server. Without zio there are no signals.
    fn runUntilStopped(pb: *PocketBase, streams: Command.Streams) !void {
        var done: Io.Event = .unset;
        if (zio.Runtime.fromIo(pb.io) == null) return pb.command(streams, &done);
        var interrupt = try zio.Signal.init(.interrupt);
        defer interrupt.deinit();
        var terminated = try zio.Signal.init(.terminate);
        defer terminated.deinit();
        var stopped: std.atomic.Value(bool) = .init(false);
        const Watch = struct {
            fn run(signal: *zio.Signal, io: Io, told: *std.atomic.Value(bool), wake: *Io.Event) void {
                signal.wait() catch return;
                told.store(true, .release);
                wake.set(io);
            }
        };
        var first = try pb.io.concurrent(Watch.run, .{ &interrupt, pb.io, &stopped, &done });
        defer first.cancel(pb.io);
        var second = try pb.io.concurrent(Watch.run, .{ &terminated, pb.io, &stopped, &done });
        defer second.cancel(pb.io);
        var task = try pb.io.concurrent(PocketBase.command, .{ pb, streams, &done });
        done.waitUncancelable(pb.io);
        // Waits for a command that ended by itself and stops one that did not.
        task.cancel(pb.io) catch |err| if (!stopped.load(.acquire)) return err;
    }
};

fn serve(context: ?*anyopaque, command: *Command, config: serve_command.Config) anyerror!void {
    // `start` sets the context to this type.
    const pb: *PocketBase = @ptrCast(@alignCast(context.?));
    const booted = pb.booted orelse return command.fail("the app is not bootstrapped", .{});
    if (config.https_addr.len != 0) return command.fail("HTTPS is not supported yet", .{});
    const address = parseAddress(pb.io, config.http_addr) catch |err|
        return command.fail("listen tcp {s}: {t}", .{ config.http_addr, err });
    try probe(pb.io, command, address, config.http_addr);

    var arena: std.heap.ArenaAllocator = .init(pb.gpa);
    defer arena.deinit();
    // The migrations of the program, as Go's Serve runs them before the server starts.
    if (pb.migrations.items.len != 0) _ = try system.run(booted.app, arena.allocator(), pb.migrations.items);
    const router = try api_base.newRouter(arena.allocator());
    for (pb.plugins.items) |plugin| {
        if (plugin.routes) |add| try add(plugin.context, router);
    }
    if (pb.config.admin_ui) |handler| _ = try router.get(ui.route, handler);

    var files: ?Io.Dir = null;
    defer if (files) |dir| dir.close(pb.io);
    if (pb.public) |public| if (!router.hasRoute("GET", "/{path...}")) {
        // A directory that is not there has no files.
        files = Io.Dir.cwd().openDir(pb.io, public.dir, .{}) catch null;
        public_files = .{ .dir = files, .index_fallback = public.index_fallback };
        _ = try router.get("/{path...}", publicFile);
    };

    // Uploads that do not fit in memory.
    const temp_path = try std.fs.path.join(arena.allocator(), &.{ booted.app.shared.data_dir, bootstrapping.temp_dir_name });
    var temp = try Io.Dir.cwd().createDirPathOpen(pb.io, temp_path, .{});
    defer temp.close(pb.io);

    var started: Started = .{
        .pb = pb,
        .command = command,
        .url = try arena.allocator().print("http://{s}", .{config.http_addr}),
        .banner = config.show_start_banner,
    };
    // After the handlers of the program.
    const hook_id = try booted.app.hooks().on_serve.bind(.{ .priority = 1 << 20, .ctx = &started, .call = Started.call });
    const id = try arena.allocator().dupe(u8, hook_id);
    defer booted.app.hooks().on_serve.unbind(&.{id});

    const options: api_serve.Options = .{
        .config = .{
            .listeners = &.{.{ .address = .{ .ip = address } }},
            // The limit of each route is the body limit middleware's.
            .request = .{ .max_body_size = std.math.maxInt(u32), .decompress = false },
        },
        .origins = config.allowed_origins,
        .hooks = &pb.requests,
        .tmp = temp,
    };
    try api_serve.run(booted, router, options);
}

/// "host:port". No host is every address.
fn parseAddress(io: Io, text: Bytes) !Io.net.IpAddress {
    const colon = std.mem.findScalarLast(u8, text, ':') orelse return error.MissingPort;
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return error.InvalidPort;
    var host = text[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    if (host.len == 0) return .{ .ip6 = .unspecified(port) };
    if (std.mem.eql(u8, host, "localhost")) return .{ .ip4 = .loopback(port) };
    return Io.net.IpAddress.resolve(io, host, port);
}

/// Fails as Go's listener does, before anything says that the server started. Dusty listens with SO_REUSEPORT,
/// which would also let a second server share the port of a running one.
fn probe(io: Io, command: *Command, address: Io.net.IpAddress, text: Bytes) !void {
    var target = address;
    switch (target) {
        .ip4 => |*ip| if (std.mem.allEqual(u8, &ip.bytes, 0)) {
            ip.* = .loopback(ip.port);
        },
        .ip6 => |*ip| if (std.mem.allEqual(u8, &ip.bytes, 0)) {
            target = .{ .ip4 = .loopback(ip.port) };
        },
    }
    // Linux closes the port of a killed server a moment after its process is gone (io_uring), and whoever starts it
    // again may be faster: 20 ms, seen up to a second under load.
    for (0..40) |_| {
        const stream = target.connect(io, .{ .mode = .stream }) catch break;
        stream.close(io);
        try io.sleep(.fromMilliseconds(25), .awake);
    } else return command.fail("listen tcp {s}: bind: address already in use", .{text});
    var server = address.listen(io, .{ .reuse_address = true }) catch |err|
        return command.fail("listen tcp {s}: bind: {t}", .{ text, err });
    server.deinit(io);
}

const Started = struct {
    pb: *PocketBase,
    command: *Command,
    url: Bytes,
    banner: bool,

    fn call(context: ?*anyopaque, e: *events.ServeEvent, chain: *events.ServeHook.Chain) anyerror!void {
        // `serve` sets the context to this type and unbinds before it ends.
        const started: *Started = @ptrCast(@alignCast(context.?));
        if (started.banner) try started.print(e.arena);
        started.install(e) catch |err| std.log.warn("Failed to initialize installer: {t}", .{err});
        try chain.next();
    }

    fn print(started: *Started, arena: Allocator) !void {
        const c = started.command;
        const streams = c.root().streams.?; // `execute` runs the command
        const io = started.pb.io;
        const date = try logTime(arena, io, started.pb.environ);
        try c.colored("1;32", "{s} Server started at {s}", .{ date, started.url });
        if (started.pb.config.admin_ui != null) try streams.out.print("├─ Dashboard: {s}/_/\n", .{started.url});
        try streams.out.print("└─ REST API:  {s}/api/\n", .{started.url});
        try streams.out.flush();
    }

    fn install(started: *Started, e: *events.ServeEvent) !void {
        const token = try installer.superuserToken(e.app, e.arena) orelse return;
        const c = started.command;
        const program = if (started.pb.args.len > 0) started.pb.args[0] else "pocketzig";
        if (started.pb.config.admin_ui == null)
            return c.colored("35", "You can create your first superuser by running: {s} superuser upsert EMAIL PASS", .{program});
        const url = try installer.link(e.arena, started.url, token);
        installer.launch(started.pb.io, url);
        try c.colored("35", "\n(!) Launch the URL below in the browser if it hasn't been open already to create your first superuser account:", .{});
        try c.colored("1;36", "{s}", .{url});
        try c.colored("3;90", "(you can also create your first superuser by running: {s} superuser upsert EMAIL PASS)\n", .{program});
    }
};

/// The time as Go's log prints it, in the local zone.
pub fn logTime(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) !Bytes {
    var seconds: i64 = @intCast(@divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s)); // until the year 292e9
    seconds +|= zoneOffset(arena, io, environ, seconds) catch 0;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) }; // not negative
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return arena.print("{d}/{d:0>2}/{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        day.year,                month.month.numeric(),      month.day_index + 1,
        clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
}

/// From the zone file of TZ or of the system; the last change before `seconds` counts.
fn zoneOffset(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, seconds: i64) !i64 {
    const path = if (environ.get("TZ")) |zone|
        if (zone.len == 0) return 0 else try std.fs.path.resolveAlloc(arena, &.{ "/usr/share/zoneinfo", std.mem.trimStart(u8, zone, ":") })
    else
        "/etc/localtime";
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var reader: Io.Reader = .fixed(bytes);
    var zone = try std.tz.Tz.parse(arena, &reader);
    defer zone.deinit();
    if (zone.transitions.len == 0) return if (zone.timetypes.len > 0) zone.timetypes[0].offset else 0;
    var offset: i64 = 0;
    for (zone.transitions) |transition| {
        if (transition.ts > seconds) break;
        offset = transition.timetype.offset;
    }
    return offset;
}

// The state that callbacks without an argument read. Each is set by one thread before the server's fibers run.
var binding: ?*PocketBase = null;
var public_files: struct { dir: ?Io.Dir = null, index_fallback: bool = true } = .{};
var restart_argv: []const Bytes = &.{};

fn publicFile(e: *Event) Event.Error!void {
    const dir = public_files.dir orelse return e.notFoundError("File not found", .none);
    return api_base.static(e, dir, try e.pathValue("path"), public_files.index_fallback);
}

/// What `restart` runs: the program's own file and its arguments. Kept by the caller as long as the program.
pub fn setRestartArgv(argv: []const Bytes) void {
    restart_argv = argv;
}

fn restart(io: Io) anyerror!void {
    if (restart_argv.len == 0) return error.RestartUnsupported;
    return std.process.replace(io, .{ .argv = restart_argv });
}

const testing = std.testing;

test "mimalloc as an allocator" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(mimalloc);
    for (0..10_000) |i| try list.append(mimalloc, @truncate(i)); // any byte will do
    try testing.expectEqual(10_000, list.items.len);
    const page = try mimalloc.alignedAlloc(u8, .@"64", 100);
    defer mimalloc.free(page);
    try testing.expect(std.mem.isAligned(@intFromPtr(page.ptr), 64));
}

test "addresses" {
    try testing.expectEqual(8090, (try parseAddress(testing.io, "127.0.0.1:8090")).ip4.port);
    try testing.expectEqual(80, (try parseAddress(testing.io, ":80")).ip6.port);
    try testing.expectEqual(1, (try parseAddress(testing.io, "[::1]:1")).ip6.port);
    try testing.expectError(error.MissingPort, parseAddress(testing.io, "localhost"));
}

test "a command runs on a bootstrapped app, which is terminated after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try a.print(".zig-cache/tmp/{s}/pb_data", .{tmp.sub_path});
    var environ: std.process.Environ.Map = .init(a);
    var out: std.Io.Writer.Allocating = .init(a);
    const streams: Command.Streams = .{ .out = &out.writer, .err = &out.writer };
    for ([_]struct { []const Bytes, bool, Bytes }{
        .{ &.{"--version"}, false, "pz version " ++ version ++ "\n" },
        .{ &.{ "superuser", "create", "a@example.com", "1234567890" }, true, "Successfully created new superuser \"a@example.com\"!\n" },
    }) |case| {
        out.clearRetainingCapacity();
        // After `--version` cobra, and so this program, takes the value of `--dir` for a command.
        const args = try std.mem.concat(a, Bytes, &.{ &.{ "pz", "--dir", dir }, case[0] });
        var pb: PocketBase = undefined;
        try pb.init(testing.allocator, testing.io, a, &environ, args, .{ .data_max_readers = 2 });
        try testing.expectEqualStrings(dir, pb.data_dir);
        try testing.expectEqual(!case[1], pb.skipBootstrap());
        try pb.start(streams);
        try testing.expect(pb.booted == null);
        try testing.expectEqualStrings(case[2], out.written());
    }
}

test "an unknown command" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var out: std.Io.Writer.Allocating = .init(a);
    var pb: PocketBase = undefined;
    try pb.init(testing.allocator, testing.io, a, &environ, &.{ "pz", "serv" }, .{});
    try testing.expectError(error.CommandFailed, pb.start(.{ .out = &out.writer, .err = &out.writer }));
    try testing.expectEqualStrings("unknown command \"serv\" for \"pz\"\n\nDid you mean this?\n\tserve\n", pb.root.message);
}
