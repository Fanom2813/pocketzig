// Ported from: cmd/serve.go
//! `serve`: the flags and the addresses that follow from them. The server itself is given by the caller.
const std = @import("std");
const Command = @import("Command.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Config = struct {
    show_start_banner: bool,
    /// Empty only for HTTPS without a redirect server.
    http_addr: Bytes,
    https_addr: Bytes,
    certificate_domains: []const Bytes,
    allowed_origins: []const Bytes,
};

/// Serves until the task is canceled. `command.fail` words what goes wrong.
pub const Server = *const fn (context: ?*anyopaque, command: *Command, config: Config) anyerror!void;

pub const Options = struct {
    show_start_banner: bool = true,
    context: ?*anyopaque = null,
    serve: Server,
};

const State = struct {
    options: Options,
    origins: Command.Strings = .{ .items = &.{"*"} },
    http: Bytes = "",
    https: Bytes = "",
};

pub fn new(arena: Allocator, options: Options) Allocator.Error!*Command {
    const state = try arena.create(State);
    state.* = .{ .options = options };
    const command = try Command.create(arena, .{
        .arena = arena,
        .use = "serve [domain(s)]",
        .short = "Starts the web server (default to 127.0.0.1:8090 if no domain is specified)",
        .silence_usage = true,
        .context = state,
        .run = run,
    });
    try command.flag("origins", .{ .strings = &state.origins }, "CORS allowed domain origins list");
    try command.flag("http", .{ .string = &state.http }, "TCP address to listen for the HTTP server\n(if domain args are specified - default to 0.0.0.0:80, otherwise - default to 127.0.0.1:8090)");
    try command.flag("https", .{ .string = &state.https }, "TCP address to listen for the HTTPS server\n(if domain args are specified - default to 0.0.0.0:443, otherwise - default to empty string, aka. no TLS)\nThe incoming HTTP traffic also will be auto redirected to the HTTPS version");
    return command;
}

fn run(command: *Command, args: []const Bytes) anyerror!void {
    // `new` sets the context to this type.
    const state: *State = @ptrCast(@alignCast(command.context.?));
    var http = state.http;
    var https = state.https;
    if (args.len > 0) {
        if (http.len == 0) http = "0.0.0.0:80";
        if (https.len == 0) https = "0.0.0.0:443";
    } else if (http.len == 0) http = "127.0.0.1:8090";
    try state.options.serve(state.options.context, command, .{
        .show_start_banner = state.options.show_start_banner,
        .http_addr = http,
        .https_addr = https,
        .certificate_domains = args,
        .allowed_origins = state.origins.items,
    });
}

const testing = std.testing;

const Seen = struct {
    config: Config = undefined,

    fn serve(context: ?*anyopaque, _: *Command, config: Config) anyerror!void {
        // The test sets the context to this type.
        const seen: *Seen = @ptrCast(@alignCast(context.?));
        seen.config = config;
    }
};

test "serve: the addresses that follow from the flags and domains" {
    for ([_]struct { []const Bytes, Bytes, Bytes, usize }{
        .{ &.{}, "127.0.0.1:8090", "", 1 },
        .{ &.{"example.com"}, "0.0.0.0:80", "0.0.0.0:443", 1 },
        .{ &.{ "--http=:1", "--https", ":2", "a.com" }, ":1", ":2", 1 },
        .{ &.{ "--origins", "a,b", "--origins=\"c,d\"" }, "127.0.0.1:8090", "", 3 },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var seen: Seen = .{};
        const command = try new(arena.allocator(), .{ .context = &seen, .serve = Seen.serve });
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try command.execute(case[0], .{ .out = &out.writer, .err = &out.writer });
        try testing.expectEqualStrings(case[1], seen.config.http_addr);
        try testing.expectEqualStrings(case[2], seen.config.https_addr);
        try testing.expectEqual(case[3], seen.config.allowed_origins.len);
    }
}
