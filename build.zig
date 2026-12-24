const std = @import("std");
const Translator = @import("translate_c").Translator;

const version = "0.43.3";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = portable(b) });
    const optimize = b.standardOptimizeOption(.{});

    const zio = b.dependency("zio", .{ .target = target, .optimize = optimize }).module("zio");
    const dusty = b.dependency("dusty", .{
        .target = target,
        .optimize = optimize,
        .tls = .libssl,
        .compression = true,
    }).module("dusty");
    // The ztls that Dusty uses. It is a lazy dependency: when it is not downloaded yet, Zig gets it and calls this function again.
    const tls = dusty.import_table.get("tls") orelse return;
    dusty.addImport("zio", zio);

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const pocketzig = b.addModule("pocketzig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zio", .module = zio },
            .{ .name = "dusty", .module = dusty },
            .{ .name = "tls", .module = tls },
            .{ .name = "c", .module = addCLibraries(b, target, optimize) },
        },
    });
    pocketzig.addOptions("build_options", options);
    const packer = b.addExecutable(.{
        .name = "pack",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/pack.zig"), .target = b.graph.host }),
    });
    pocketzig.addAnonymousImport("jsvm_types", .{ .root_source_file = packTypes(b, packer) });

    const exe = b.addExecutable(.{
        .name = "pocketzig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = b.option(bool, "strip", "leave out the names that a profiler needs") orelse (optimize != .debug),
            .imports = &.{
                .{ .name = "pocketzig", .module = pocketzig },
                .{ .name = "zio", .module = zio },
                .{ .name = "ui_files", .module = packUi(b, packer) },
            },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run PocketZig").dependOn(&run.step);

    // Programs that compare with the real PocketBase (test/compare/README.md) or put a part under stress. Each is a build step with arguments.
    for ([_][2][]const u8{
        .{ "compare", "test/compare/compare.zig" },
        .{ "compare-sql", "test/compare/sql.zig" },
        .{ "compare-data", "test/compare/data.zig" },
        .{ "compare-fresh", "test/compare/fresh.zig" },
        .{ "compare-rules", "test/compare/rules.zig" },
        .{ "compare-save", "test/compare/save.zig" },
        .{ "stress-pool", "test/stress/pool.zig" },
        .{ "stress-js", "test/stress/js.zig" },
        .{ "stress-hostile", "test/stress/hostile.zig" },
        .{ "stress-web", "test/stress/web.zig" },
    }) |item| {
        const program = b.addRunArtifact(b.addExecutable(.{
            .name = item[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(item[1]),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "pocketzig", .module = pocketzig },
                    .{ .name = "zio", .module = zio },
                    .{ .name = "dusty", .module = dusty },
                },
            }),
        }));
        program.addPassthruArgs();
        b.step(item[0], item[1]).dependOn(&program.step);
    }

    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name contains this") orelse &.{};
    const tests = b.addTest(.{ .root_module = pocketzig, .filters = filters });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}

/// PocketBase's types of the script functions, for editors: gzip, written to the data directory when the program starts.
fn packTypes(b: *std.Build, packer: *std.Build.Step.Compile) std.Build.LazyPath {
    const pack = b.addRunArtifact(packer);
    pack.addArg("--file");
    pack.addFileArg(b.path(".reference/pocketbase/plugins/jsvm/internal/types/generated/types.d.ts"));
    return pack.addOutputFileArg("types.d.ts.gz");
}

/// The Admin UI, compressed at build time into a module with a table of its files (src/ui/pack.zig).
fn packUi(b: *std.Build, packer: *std.Build.Step.Compile) *std.Build.Module {
    const pack = b.addRunArtifact(packer);
    const dist = b.option([]const u8, "ui-dist", "The built Admin UI") orelse ".reference/pocketbase/ui/dist";
    pack.addDirectoryArg(b.path(dist));
    // The names of the assets hold their hashes, and this file names them.
    pack.addFileInput(b.path(b.fmt("{s}/index.html", .{dist})));
    const output = pack.addOutputDirectoryArg("ui");
    return b.createModule(.{ .root_source_file = output.path(b, "files.zig") });
}

/// On Linux the program is built for all processors of the last ten years, not for the one of this computer, and for older
/// systems too. SHA instructions, which many of them lack, are looked for when it runs (src/c/cpu.c).
fn portable(b: *std.Build) std.Target.Query {
    const host = b.graph.host.result;
    if (host.os.tag != .linux or host.cpu.arch != .x86_64 or !host.abi.isGnu()) return .{};
    return .{
        .cpu_arch = .x86_64,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
        .cpu_features_add = std.Target.x86.featureSet(&.{ .aes, .pclmul }),
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 36, .patch = 0 },
    };
}

/// Compiles the C libraries and translates their headers into one module.
fn addCLibraries(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const sqlite = b.dependency("sqlite", .{});
    const quickjs = b.dependency("quickjs", .{});
    const yyjson = b.dependency("yyjson", .{});
    const mimalloc = b.dependency("mimalloc", .{});
    const wuffs = b.dependency("wuffs", .{});
    const stb = b.dependency("stb", .{});

    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/c/headers.h"),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(sqlite.path("."));
    translator.addIncludePath(quickjs.path("."));
    translator.addIncludePath(yyjson.path("src"));
    translator.addIncludePath(mimalloc.path("include"));
    translator.addIncludePath(wuffs.path("release/c"));
    translator.addIncludePath(stb.path("."));

    const module = translator.mod;
    const script_flags: []const []const u8 = if (optimize == .debug) &quickjs_flags else &(quickjs_flags ++ [_][]const u8{ "-O3", "-DNDEBUG" });
    module.link_libc = true;
    module.addCSourceFile(.{ .file = sqlite.path("sqlite3.c"), .flags = &sqlite_flags });
    module.addCSourceFiles(.{
        .root = quickjs.path("."),
        .files = &.{ "dtoa.c", "libregexp.c", "libunicode.c" },
        .flags = script_flags,
    });
    // quickjs.c itself, with an addition.
    module.addIncludePath(quickjs.path("."));
    module.addCSourceFile(.{ .file = b.path("src/c/engine.c"), .flags = script_flags });
    module.addCSourceFile(.{ .file = b.path("src/c/cpu.c"), .flags = &c_flags });
    module.addCSourceFile(.{ .file = yyjson.path("src/yyjson.c"), .flags = if (optimize == .debug) &c_flags else &release_flags });
    module.addIncludePath(mimalloc.path("include"));
    module.addCSourceFile(.{ .file = mimalloc.path("src/static.c"), .flags = if (optimize == .debug) &(c_flags ++ mimalloc_flags) else &(release_flags ++ mimalloc_flags) });
    module.addIncludePath(wuffs.path("release/c"));
    module.addIncludePath(stb.path("."));
    module.addCSourceFile(.{ .file = b.path("src/c/images.c"), .flags = if (optimize == .debug) &c_flags else &release_flags });
    return module;
}

const c_flags = [_][]const u8{ "-O2", "-fno-sanitize=undefined" };
/// ReleaseSafe does not say it to C: without it mimalloc checks and fills every block, and QuickJS asks before every
/// step of a script whether to print it and keeps lists of all strings to find leaks. SQLite sets it itself.
const release_flags = c_flags ++ [_][]const u8{"-DNDEBUG"};
/// Without huge pages: Linux gives them 2 MB at a time, which were 8 of the 20 MB of an idle server.
const mimalloc_flags = [_][]const u8{"-DMI_DEFAULT_ALLOW_THP=0"};
const quickjs_flags = c_flags ++ [_][]const u8{ "-D_GNU_SOURCE", "-funsigned-char" };

const sqlite_flags = c_flags ++ [_][]const u8{
    // Our own: LIKE looks for a letter 32 bytes at a time (src/c/cpu.c).
    "-Dstrcspn=pz_strcspn",
    "-DSQLITE_THREADSAFE=2",
    "-DSQLITE_DEFAULT_MEMSTATUS=0",
    "-DSQLITE_OMIT_SHARED_CACHE",
    "-DSQLITE_OMIT_AUTOINIT",
    "-DSQLITE_OMIT_DEPRECATED",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_USE_ALLOCA",
    "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS",
    "-DSQLITE_ENABLE_STAT4",
    "-DSQLITE_ENABLE_FTS5",
    "-DSQLITE_ENABLE_RTREE",
    "-DSQLITE_ENABLE_GEOPOLY",
    "-DSQLITE_ENABLE_MATH_FUNCTIONS",
    "-DSQLITE_ENABLE_DBSTAT_VTAB",
    "-DSQLITE_ENABLE_OFFSET_SQL_FUNC",
    "-DSQLITE_SOUNDEX",
};
