// Ported from: plugins/ghupdate/ghupdate.go, release.go. Added: the download is checked against its SHA-256
//! `update`: replaces the program with the one of the latest release on GitHub.
const std = @import("std");
const builtin = @import("builtin");
const Command = @import("../../cmd/Command.zig");
const App = @import("../../core/App.zig");
const bootstrapping = @import("../../core/bootstrap.zig");
const backup_create = @import("../../core/backup_create.zig");
const archive = @import("../../tools/archive/extract.zig");
const json = @import("../../tools/json.zig");
const http = @import("../../tools/net/client.zig");
const http_client = @import("../../tools/net/http_client.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Bytes = []const u8;

/// The most a release description or a list of checksums may be.
const max_text = 4 << 20;

pub const Config = struct {
    /// The account and the repository that have the releases. There is no default.
    owner: Bytes,
    repo: Bytes,
    /// The file in the release archive; also tried with ".exe".
    archive_executable: Bytes = "pocketzig",
    /// The GitHub API, or one like it.
    base_url: Bytes = "https://api.github.com",
    /// Null: a client of its own.
    client: ?http.Client = null,
    /// The file to replace; empty for the running program.
    executable: Bytes = "",
};

pub const Asset = struct { name: Bytes, url: Bytes, digest: Bytes = "" };

pub const Release = struct {
    tag: Bytes,
    body: Bytes = "",
    assets: []const Asset = &.{},

    /// The first asset whose name ends in `suffix`.
    pub fn findAssetBySuffix(r: Release, suffix: Bytes) ?Asset {
        if (suffix.len != 0) for (r.assets) |asset| if (std.mem.endsWith(u8, asset.name, suffix)) return asset;
        return null;
    }
};

pub const Plugin = struct {
    config: Config,
    /// The app of the running program, read when the command runs.
    app: *const ?App,
    current_version: Bytes,
    backup: bool = true,

    /// The `update` command. `p` must not move while it is used.
    pub fn command(p: *Plugin, arena: Allocator) Allocator.Error!*Command {
        const c = try Command.create(arena, .{
            .arena = arena,
            .use = "update",
            .short = "Automatically updates the current app executable with the latest available version",
            .silence_usage = true,
            .context = p,
            .run = run,
        });
        try c.flag("backup", .{ .boolean = &p.backup }, "Creates a pb_data backup at the end of the update process");
        return c;
    }

    fn run(c: *Command, _: []const Bytes) anyerror!void {
        // `command` sets the context to this type.
        const p: *Plugin = @ptrCast(@alignCast(c.context.?));
        const app = p.app.* orelse return c.fail("the app is not bootstrapped", .{});
        const io = app.io();
        // Not completely reliable, but it warns in the common cases.
        const warning: ?[2]Bytes = if (exists(io, "/.dockerenv")) .{
            "NB! It seems that you are in a Docker container.",
            "The update command may not work as expected in this context because usually the version of the app is managed by the container image itself.",
        } else if (exists(io, "/etc/NIXOS")) .{
            "NB! It seems that you are in a NixOS.",
            "Due to the non-standard filesystem implementation of the environment, the update command may not work as expected.",
        } else null;
        if (warning) |lines| {
            for (lines) |line| try c.colored("33", "{s}", .{line});
            if (!try c.confirm("Do you want to proceed with the update?")) {
                return c.colored("0", "The command has been cancelled.", .{});
            }
        }
        if (p.config.client) |client| return p.update(c, app, client);
        var own: http_client.Client = .init(app.shared.gpa, io, .{});
        defer own.deinit();
        try p.update(c, app, own.interface());
    }

    fn update(p: *Plugin, c: *Command, app: App, client: http.Client) !void {
        const arena = c.arena;
        const io = app.io();
        try c.colored("33", "Fetching release information...", .{});
        const url = try arena.print("{s}/repos/{s}/{s}/releases/latest", .{
            std.mem.trimEnd(u8, p.config.base_url, "/"), p.config.owner, p.config.repo,
        });
        const latest = try fetchLatestRelease(c, client, url);
        if (compareVersions(withoutV(p.current_version), withoutV(latest.tag)) <= 0) {
            return c.colored("32", "You already have the latest version {s}.", .{p.current_version});
        }

        const suffix = archiveSuffix(builtin.os.tag, builtin.cpu.arch) orelse return c.fail("unsupported platform", .{});
        const asset = latest.findAssetBySuffix(suffix) orelse return c.fail("missing asset containing {s}", .{suffix});
        // The name becomes a file name.
        if (std.mem.findAny(u8, asset.name, "/\\") != null) return c.fail("invalid asset name {s}", .{asset.name});
        const expected = try checksum(c, client, latest, asset);

        const release_dir = try std.fs.path.join(arena, &.{ app.shared.data_dir, bootstrapping.temp_dir_name });
        defer Dir.cwd().deleteTree(io, release_dir) catch {};

        try c.colored("33", "Downloading {s}...", .{asset.name});
        const zip = try std.fs.path.join(arena, &.{ release_dir, asset.name });
        const actual = try downloadFile(c, client, asset.url, release_dir, zip);
        if (!std.mem.eql(u8, &actual, &expected)) return c.fail("the checksum of {s} does not match", .{asset.name});

        try c.colored("33", "Extracting {s}...", .{asset.name});
        const extracted = try arena.print("{s}/extracted_{s}", .{ release_dir, asset.name });
        defer Dir.cwd().deleteTree(io, extracted) catch {};
        try archive.extract(app.shared.gpa, io, zip, extracted);

        try c.colored("33", "Replacing the executable...", .{});
        const old = if (p.config.executable.len != 0) p.config.executable else try std.process.executablePathAlloc(io, arena);
        const renamed = try arena.print("{s}.old", .{old});
        defer Dir.cwd().deleteFile(io, renamed) catch {};

        var new = try std.fs.path.join(arena, &.{ extracted, p.config.archive_executable });
        if (!exists(io, new)) {
            new = try arena.print("{s}.exe", .{new});
            if (!exists(io, new)) return c.fail("the executable in the extracted path is missing or it is inaccessible", .{});
        }
        Dir.rename(.cwd(), old, .cwd(), renamed, io) catch |err|
            return c.fail("failed to rename the current executable: {t}", .{err});
        // From here the old program comes back when something fails.
        errdefer Dir.rename(.cwd(), renamed, .cwd(), old, io) catch |err|
            std.log.debug("failed to revert executable {s} from {s}: {t}", .{ old, renamed, err });
        Dir.rename(.cwd(), new, .cwd(), old, io) catch |err|
            return c.fail("failed replacing the executable: {t}", .{err});

        if (p.backup) {
            try c.colored("33", "Creating pb_data backup...", .{});
            try backup_create.createBackup(app, arena, try arena.print("@update_{s}.zip", .{latest.tag}));
        }

        try c.colored("90", "---", .{});
        try c.colored("32", "Update completed successfully! You can start the executable as usual.", .{});
        if (latest.body.len != 0) {
            try c.colored("36", "\nHere is a list with some of the {s} changes:", .{latest.tag});
            // Without the note about this command.
            const note = try arena.print("> _To update the prebuilt executable you can run `./{s} update`._", .{p.config.archive_executable});
            var notes = latest.body;
            if (std.mem.find(u8, notes, note)) |at| notes = try std.mem.concat(arena, u8, &.{ notes[0..at], notes[at + note.len ..] });
            try c.colored("36", "{s}\n", .{std.mem.trim(u8, notes, " \t\r\n")});
        }
    }
};

fn exists(io: Io, path: Bytes) bool {
    _ = Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn withoutV(version: Bytes) Bytes {
    return if (std.mem.startsWith(u8, version, "v")) version[1..] else version;
}

fn get(c: *Command, client: http.Client, url: Bytes) !http.Response {
    return client.send(client.ctx, c.arena, .{
        .method = .GET,
        .url = url,
        .headers = &.{.{ .name = "User-Agent", .value = "pocketzig" }},
    });
}

fn fetchLatestRelease(c: *Command, client: http.Client, url: Bytes) !Release {
    const response = try get(c, client, url);
    defer response.close();
    const body = try response.readHead(c.arena, max_text);
    if (response.status >= 400) return c.fail("({d}) failed to fetch latest releases:\n{s}", .{ response.status, body });
    return parseRelease(c.arena, body) catch |err| c.fail("invalid release information: {t}", .{err});
}

fn parseRelease(arena: Allocator, body: Bytes) !Release {
    const source = try json.parse(arena, body, .{});
    const tag = text(source, "tag_name");
    if (tag.len == 0) return error.MissingTag;
    var assets: std.ArrayList(Asset) = .empty;
    if (source.get("assets")) |list| if (list == .array) for (list.array) |item| {
        try assets.append(arena, .{
            .name = text(item, "name"),
            .url = text(item, "browser_download_url"),
            .digest = text(item, "digest"),
        });
    };
    return .{ .tag = tag, .body = text(source, "body"), .assets = assets.items };
}

/// The string member of an object, or "".
fn text(value: json.Value, key: Bytes) Bytes {
    if (value != .object) return "";
    const member = value.get(key) orelse return "";
    return if (member == .string) member.string else "";
}

/// The SHA-256 that the asset must have: the digest that GitHub gives for it, else its line in the
/// release's `checksums.txt`.
fn checksum(c: *Command, client: http.Client, release: Release, asset: Asset) ![32]u8 {
    var out: [32]u8 = undefined;
    const hex: Bytes = if (std.mem.startsWith(u8, asset.digest, "sha256:"))
        asset.digest["sha256:".len..]
    else line: {
        const list = release.findAssetBySuffix("checksums.txt") orelse return c.fail("the release has no checksum for {s}", .{asset.name});
        const response = try get(c, client, list.url);
        defer response.close();
        if (response.status >= 400) return c.fail("({d}) failed to fetch the checksums", .{response.status});
        var lines = std.mem.tokenizeScalar(u8, try response.readHead(c.arena, max_text), '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const sum = words.next() orelse continue;
            const name = words.next() orelse continue;
            if (std.mem.eql(u8, std.mem.trimStart(u8, name, "*"), asset.name)) break :line sum;
        }
        return c.fail("the release has no checksum for {s}", .{asset.name});
    };
    if (hex.len != 64) return c.fail("invalid checksum of {s}", .{asset.name});
    _ = std.fmt.hexToBytes(&out, hex) catch return c.fail("invalid checksum of {s}", .{asset.name});
    return out;
}

/// Writes the answer to `path` and gives its SHA-256.
fn downloadFile(c: *Command, client: http.Client, url: Bytes, dir: Bytes, path: Bytes) ![32]u8 {
    // `run` checked that the app is there.
    const p: *Plugin = @ptrCast(@alignCast(c.context.?));
    const io = p.app.*.?.io();
    const response = try get(c, client, url);
    defer response.close();
    if (response.status >= 400) return c.fail("({d}) failed to send download file request", .{response.status});
    try Dir.cwd().createDirPath(io, dir);
    const file = try Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var hasher: Sha256 = .init(.{});
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = try response.body.readSliceShort(&buffer);
        if (n == 0) break;
        hasher.update(buffer[0..n]);
        try file.writeStreamingAll(io, buffer[0..n]);
    }
    return hasher.finalResult();
}

/// "_linux_amd64.zip" and the like; null when no release is built for the platform.
fn archiveSuffix(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?Bytes {
    return switch (os) {
        .linux => switch (arch) {
            .x86_64 => "_linux_amd64.zip",
            .aarch64 => "_linux_arm64.zip",
            .arm => "_linux_armv7.zip",
            else => null,
        },
        .macos => switch (arch) {
            .x86_64 => "_darwin_amd64.zip",
            .aarch64 => "_darwin_arm64.zip",
            else => null,
        },
        .windows => switch (arch) {
            .x86_64 => "_windows_amd64.zip",
            .aarch64 => "_windows_arm64.zip",
            else => null,
        },
        else => null,
    };
}

/// 1 when `b` is newer, -1 when `a` is, 0 when they are the same.
fn compareVersions(a: Bytes, b: Bytes) i8 {
    var left = std.mem.splitScalar(u8, a, '.');
    var right = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = left.next();
        const y = right.next();
        if (x == null and y == null) return 0;
        // What is missing or not a number is 0.
        const m = std.fmt.parseInt(i64, x orelse "", 10) catch 0;
        const n = std.fmt.parseInt(i64, y orelse "", 10) catch 0;
        if (m != n) return if (m < n) 1 else -1;
    }
}

// Ported from: plugins/ghupdate/ghupdate_test.go, release_test.go
const testing = std.testing;
const TestApp = @import("../../core/test_app.zig").TestApp;
const events = @import("../../core/events.zig");
const Writer = @import("../../tools/archive/Writer.zig");

test "CompareVersions" {
    const Case = struct { Bytes, Bytes, i8 };
    for ([_]Case{
        .{ "", "", 0 },           .{ "0", "", 0 },             .{ "1", "1.0.0", 0 },       .{ "1.1", "1.1.0", 0 },
        .{ "1.1", "1.1.1", 1 },   .{ "1.1", "1.0.1", -1 },     .{ "1.0", "1.0.1", 1 },     .{ "1.10", "1.9", -1 },
        .{ "1.2", "1.12", 1 },    .{ "3.2", "1.6", -1 },       .{ "0.0.2", "0.0.1", -1 },  .{ "0.16.2", "0.17.0", 1 },
        .{ "1.15.0", "0.16.1", -1 }, .{ "1.2.9", "1.2.10", 1 }, .{ "3.2", "4.0", 1 },      .{ "3.2.4", "3.2.3", -1 },
    }) |case| {
        errdefer std.debug.print("{s} VS {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], compareVersions(case[0], case[1]));
    }
}

test "ReleaseFindAssetBySuffix" {
    const release: Release = .{ .tag = "v1", .assets = &.{
        .{ .name = "test1.zip", .url = "1" },  .{ .name = "test2.zip", .url = "2" },
        .{ .name = "test22.zip", .url = "22" }, .{ .name = "test3.zip", .url = "3" },
    } };
    try testing.expectEqualStrings("2", release.findAssetBySuffix("2.zip").?.url);
    try testing.expectEqual(null, release.findAssetBySuffix("4.zip"));
    try testing.expectEqual(null, release.findAssetBySuffix(""));
}

/// A GitHub with one release.
const Fake = struct {
    release: Bytes,
    archive: Bytes,
    sums: Bytes = "",
    reader: Io.Reader = undefined,

    fn client(f: *Fake) http.Client {
        return .{ .ctx = f, .send = send };
    }

    fn send(context: *anyopaque, _: Allocator, request: http.Request) anyerror!http.Response {
        // `client` sets the context to this type.
        const f: *Fake = @ptrCast(@alignCast(context));
        const body = if (std.mem.endsWith(u8, request.url, "/repos/o/r/releases/latest"))
            f.release
        else if (std.mem.eql(u8, request.url, "asset"))
            f.archive
        else if (std.mem.eql(u8, request.url, "sums"))
            f.sums
        else
            return .{ .status = 404, .body = Io.Reader.ending };
        f.reader = .fixed(body);
        return .{ .body = &f.reader };
    }
};

fn zipWith(arena: Allocator, dir: Dir, name: Bytes, content: Bytes) !Bytes {
    const file = try dir.createFile(testing.io, "release.zip", .{});
    {
        defer file.close(testing.io);
        var buffer: [1024]u8 = undefined;
        var out = file.writer(testing.io, &buffer);
        var zip: Writer = .init(testing.allocator, &out);
        defer zip.deinit();
        var source: Io.Reader = .fixed(content);
        try zip.add(name, 0o100755, 0, &source);
        try zip.finish();
        try out.interface.flush();
    }
    return dir.readFileAlloc(testing.io, "release.zip", arena, .limited(1 << 20));
}

fn failBackup(_: ?*anyopaque, _: *events.BackupEvent, _: *events.BackupHook.Chain) anyerror!void {
    return error.NoBackup;
}

test "update replaces the program only with a checked download, and puts it back when the backup fails" {
    const suffix = archiveSuffix(builtin.os.tag, builtin.cpu.arch) orelse return error.SkipZigTest;
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const program = try arena.print(".zig-cache/tmp/{s}/program", .{tmp.sub_path});
    const zip = try zipWith(arena, tmp.dir, "pocketzig", "new program");
    var digest: [32]u8 = undefined;
    Sha256.hash(zip, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const zeros: [64]u8 = @splat('0');
    const name = try arena.print("pocketzig_1{s}", .{suffix});

    const Case = struct {
        name: Bytes,
        tag: Bytes = "v9.0.0",
        digest: Bytes = "",
        sums: Bytes = "",
        backup: bool = false,
        fails: Bytes = "",
        replaced: bool = false,
    };
    const good = try arena.print("sha256:{s}", .{hex});
    for ([_]Case{
        .{ .name = "latest already", .tag = "v0.43.3" },
        .{ .name = "no checksum", .fails = "the release has no checksum for" },
        .{ .name = "other digest", .digest = "sha256:" ++ zeros, .fails = "does not match" },
        .{ .name = "other line in the list", .sums = try arena.print("{s}  other.zip\n", .{hex}), .fails = "the release has no checksum for" },
        .{ .name = "failed backup", .digest = good, .backup = true, .fails = "NoBackup" },
        .{ .name = "digest", .digest = good, .replaced = true },
        .{ .name = "list of checksums", .sums = try arena.print("{s}  other.zip\n{s}  {s}\n", .{ zeros, hex, name }), .replaced = true },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "program", .data = "old program" });
        const list: Bytes = if (case.sums.len != 0) ",{\"name\":\"checksums.txt\",\"browser_download_url\":\"sums\"}" else "";
        var fake: Fake = .{
            .archive = zip,
            .sums = case.sums,
            .release = try arena.print(
                "{{\"tag_name\":\"{s}\",\"body\":\"notes\",\"assets\":[{{\"name\":\"{s}\",\"browser_download_url\":\"asset\",\"digest\":\"{s}\"}}{s}]}}",
                .{ case.tag, name, case.digest, list },
            ),
        };
        const app: ?App = t.app;
        var plugin: Plugin = .{
            .config = .{ .owner = "o", .repo = "r", .base_url = "http://test/", .client = fake.client(), .executable = program },
            .app = &app,
            .current_version = "0.43.3",
        };
        const command = try plugin.command(arena);
        var hook_id: Bytes = "";
        if (case.backup) hook_id = try arena.dupe(u8, try t.app.hooks().on_backup_create.bind(.{ .priority = -10_000, .call = failBackup }));
        defer if (case.backup) t.app.hooks().on_backup_create.unbind(&.{hook_id});
        var out: Io.Writer.Allocating = .init(arena);
        const result = command.execute(&.{if (case.backup) "--backup=true" else "--backup=false"}, .{ .out = &out.writer, .err = &out.writer });
        if (case.fails.len == 0) {
            try result;
        } else if (std.mem.eql(u8, case.fails, "NoBackup")) {
            try testing.expectError(error.NoBackup, result);
        } else {
            try testing.expectError(error.CommandFailed, result);
            try testing.expect(std.mem.find(u8, command.message, case.fails) != null);
        }
        const content = try tmp.dir.readFileAlloc(testing.io, "program", arena, .limited(100));
        try testing.expectEqualStrings(if (case.replaced) "new program" else "old program", content);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "program.old", .{}));
    }
}
