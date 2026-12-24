// Ported from: github.com/dop251/goja_nodejs require/resolve.go, require/module.go (the parts PocketBase uses)
// Ported from: github.com/dop251/goja_nodejs console/module.go, console/std_printer.go, util/module.go (format)
//! `require` with CommonJS modules, and `console`, for one engine.
const std = @import("std");
const builtin = @import("builtin");
const Engine = @import("engine.zig");
const json = @import("../../tools/json.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const max_file = 16 << 20;

/// `util.format`, then a line as Go's log writes it, to stdout or stderr.
const console_script =
    \\() => {
    \\    const print = globalThis.__pbPrint
    \\    delete globalThis.__pbPrint
    \\    const stringify = JSON.stringify
    \\    const format = (first, ...args) => {
    \\        let used = 0
    \\        const text = (first === undefined ? "" : String(first)).replace(/%([^])/gu, (all, c) => {
    \\            if (used === args.length) return all
    \\            switch (c) {
    \\                case "s": return String(args[used++])
    \\                case "d": return String(Number(args[used++]))
    \\                case "j": return String(stringify(args[used++]))
    \\                case "%": return "%"
    \\            }
    \\            return all
    \\        })
    \\        return [text, ...args.slice(used).map(String)].join(" ")
    \\    }
    \\    const two = (n) => String(n).padStart(2, "0")
    \\    const line = (isError) => (...args) => {
    \\        const text = format(...args)
    \\        const d = new Date()
    \\        const date = [d.getFullYear(), two(d.getMonth() + 1), two(d.getDate())].join("/")
    \\        const time = [d.getHours(), d.getMinutes(), d.getSeconds()].map(two).join(":")
    \\        print(isError, date + " " + time + " " + text + (text.endsWith("\n") ? "" : "\n"))
    \\    }
    \\    return { console: { log: line(false), error: line(true), warn: line(true), info: line(false), debug: line(false) }, format }
    \\}
;

/// What an engine has loaded. `of` of the engine's owner gives it to the functions here.
pub const Modules = struct {
    io: std.Io,
    /// By path; each value is the `module` object, so that a cycle of requires sees what is exported so far.
    loaded: std.StringArrayHashMapUnmanaged(Value) = .empty,
    /// `(dir) => require`, for the files of a directory.
    factory: Value = .undef,
    /// The modules `console` and `util.format`, for `require`.
    console: Value = .undef,
    format: Value = .undef,
    /// `process.env`, made when a script first reads it.
    env: Value = .undef,

    pub fn deinit(modules: *Modules, engine: *Engine) void {
        for (modules.loaded.keys(), modules.loaded.values()) |path, module| {
            engine.gpa.free(path);
            engine.free(module);
        }
        modules.loaded.deinit(engine.gpa);
        engine.free(modules.factory);
        engine.free(modules.console);
        engine.free(modules.format);
        engine.free(modules.env);
    }

    /// The globals `require`, for paths relative to `cwd` as in PocketBase, `console`, `process` and `__hooks`.
    pub fn bind(modules: *Modules, engine: *Engine, comptime Owner: type, cwd: Bytes, hooks_dir: Bytes) !void {
        const F = Functions(Owner);
        const global = engine.global();
        defer engine.free(global);
        try engine.setFunction(global, "__pbRequire", F.require);
        modules.factory = try engine.compileFunction("(dir) => (id) => __pbRequire(dir, id)", "require.js");
        const require = try modules.requireFor(engine, cwd);
        try engine.set(global, "require", require);
        try engine.set(global, "__hooks", try engine.newString(hooks_dir));
        try engine.setFunction(global, "__pbPrint", F.print);
        const make_console = try engine.compileFunction(console_script, "console.js");
        defer engine.free(make_console);
        const made = try engine.call(make_console, .undef, &.{});
        defer engine.free(made);
        modules.console = try engine.get(made, "console");
        modules.format = try engine.get(made, "format");
        try engine.set(global, "console", engine.dup(modules.console));
        const process = try engine.defineClass(Modules, "process");
        try engine.property(process, "env", environment, null);
        try engine.set(global, "process", try engine.wrapPermanent(process, modules));
    }

    /// The environment of the program as it is when a script of this engine first asks.
    fn environment(modules: *Modules, call: *Call) !Value {
        const engine = call.engine;
        if (modules.env.isUndefined()) {
            const env = try engine.newObject();
            errdefer engine.free(env);
            // The environment of the process is only reachable through libc here.
            var i: usize = 0;
            while (std.c.environ[i]) |entry| : (i += 1) {
                const line = std.mem.span(entry);
                const equals = std.mem.findScalar(u8, line, '=') orelse continue;
                try engine.defineField(env, line[0..equals], try engine.newString(line[equals + 1 ..]));
            }
            modules.env = env;
        }
        return engine.dup(modules.env);
    }

    /// The exports of a module of Node that is built in, or null if `id` names none.
    fn builtinModule(modules: *Modules, engine: *Engine, id: Bytes) !?Value {
        const name = if (std.mem.startsWith(u8, id, "node:")) id["node:".len..] else id;
        const Name = enum { buffer, console, process, util };
        const found = std.meta.stringToEnum(Name, name) orelse return null;
        // Under the name, which no path of a file is.
        if (modules.loaded.get(name)) |module| return try engine.get(module, "exports");
        const global = engine.global();
        defer engine.free(global);
        const exports = switch (found) {
            .console => engine.dup(modules.console),
            .process => try engine.get(global, "process"),
            .buffer, .util => try engine.newObject(),
        };
        {
            errdefer engine.free(exports);
            switch (found) {
                .buffer => try engine.set(exports, "Buffer", try engine.get(global, "Buffer")),
                .util => try engine.set(exports, "format", engine.dup(modules.format)),
                .console, .process => {},
            }
        }
        const module = try engine.newObject();
        errdefer engine.free(module);
        try engine.set(module, "exports", exports);
        const key = try engine.gpa.dupe(u8, name);
        errdefer engine.gpa.free(key);
        try modules.loaded.put(engine.gpa, key, module);
        return try engine.get(module, "exports");
    }

    fn requireFor(modules: *Modules, engine: *Engine, dir: Bytes) !Value {
        const text = try engine.newString(dir);
        defer engine.free(text);
        return engine.call(modules.factory, .undef, &.{text});
    }

    /// The exports of the module at `path`, or null if there is no such file.
    fn loadFile(modules: *Modules, engine: *Engine, arena: Allocator, path: Bytes) anyerror!?Value {
        if (modules.loaded.get(path)) |module| return try engine.get(module, "exports");
        const source = std.Io.Dir.cwd().readFileAlloc(modules.io, path, arena, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound, error.IsDir, error.NotDir => return null,
            else => return err,
        };
        const module = try engine.newObject();
        errdefer engine.free(module);
        try engine.set(module, "exports", try engine.newObject());
        const key = try engine.gpa.dupe(u8, path);
        {
            errdefer engine.gpa.free(key);
            try modules.loaded.put(engine.gpa, key, module);
        }
        errdefer if (modules.loaded.fetchOrderedRemove(path)) |entry| engine.gpa.free(entry.key);
        if (std.mem.endsWith(u8, path, ".json")) {
            const parsed = try json.parse(arena, source, .{});
            try engine.set(module, "exports", try engine.fromJson(parsed));
        } else try modules.run(engine, arena, path, source, module);
        return try engine.get(module, "exports");
    }

    fn run(modules: *Modules, engine: *Engine, arena: Allocator, path: Bytes, source: Bytes, module: Value) anyerror!void {
        const wrapped = try std.mem.concat(arena, u8, &.{ "function(exports, require, module, __filename, __dirname) {", source, "\n}" });
        const function = try engine.compileFunction(wrapped, try arena.dupeSentinel(u8, path, 0));
        defer engine.free(function);
        const dir = std.fs.path.dirname(path) orelse ".";
        const exports = try engine.get(module, "exports");
        defer engine.free(exports);
        const require = try modules.requireFor(engine, dir);
        defer engine.free(require);
        const filename = try engine.newString(path);
        defer engine.free(filename);
        const directory = try engine.newString(dir);
        defer engine.free(directory);
        const result = try engine.call(function, exports, &.{ exports, require, module, filename, directory });
        engine.free(result);
    }

    fn loadAsFile(modules: *Modules, engine: *Engine, arena: Allocator, path: Bytes) anyerror!?Value {
        for ([_]Bytes{ "", ".js", ".json" }) |extension| {
            const name = try std.mem.concat(arena, u8, &.{ path, extension });
            if (try modules.loadFile(engine, arena, name)) |exports| return exports;
        }
        return null;
    }

    fn loadIndex(modules: *Modules, engine: *Engine, arena: Allocator, dir: Bytes) anyerror!?Value {
        for ([_]Bytes{ "index.js", "index.json" }) |name| {
            const path = try std.fs.path.join(arena, &.{ dir, name });
            if (try modules.loadFile(engine, arena, path)) |exports| return exports;
        }
        return null;
    }

    fn loadAsFileOrDirectory(modules: *Modules, engine: *Engine, arena: Allocator, path: Bytes) anyerror!?Value {
        if (try modules.loadAsFile(engine, arena, path)) |exports| return exports;
        const manifest = try std.fs.path.join(arena, &.{ path, "package.json" });
        if (std.Io.Dir.cwd().readFileAlloc(modules.io, manifest, arena, .limited(max_file))) |source| {
            const package = json.parse(arena, source, .{}) catch json.Value.null;
            if (package.get("main")) |main| if (main == .string and main.string.len > 0) {
                const target = try std.fs.path.resolveAlloc(arena, &.{ path, main.string });
                if (try modules.loadAsFile(engine, arena, target)) |exports| return exports;
                return modules.loadIndex(engine, arena, target);
            };
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return err,
        }
        return modules.loadIndex(engine, arena, path);
    }

    /// Node's search: a path from `dir`, else a name in the `node_modules` of `dir` and of the directories above.
    fn resolve(modules: *Modules, engine: *Engine, arena: Allocator, dir: Bytes, id: Bytes) anyerror!?Value {
        for ([_]Bytes{ "/", "./", "../" }) |prefix| {
            if (std.mem.startsWith(u8, id, prefix)) break;
        } else if (!std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..")) {
            var start: ?Bytes = dir;
            while (start) |from| : (start = std.fs.path.dirname(from)) {
                const inside = std.mem.eql(u8, std.fs.path.basename(from), "node_modules");
                const path = try std.fs.path.resolveAlloc(arena, &.{ from, if (inside) "." else "node_modules", id });
                if (try modules.loadAsFileOrDirectory(engine, arena, path)) |exports| return exports;
            }
            return null;
        }
        return modules.loadAsFileOrDirectory(engine, arena, try std.fs.path.resolveAlloc(arena, &.{ dir, id }));
    }
};

fn Functions(comptime Owner: type) type {
    return struct {
        fn require(call: *Call, dir: Bytes, id: Bytes) !Value {
            const engine = call.engine;
            const modules = Owner.modulesOf(engine);
            if (try modules.builtinModule(engine, id)) |exports| return exports;
            return try modules.resolve(engine, call.arena, dir, id) orelse {
                const message = try call.arena.print("Invalid module: {s}", .{id});
                return engine.throw(try engine.newString(message));
            };
        }

        fn print(call: *Call, is_error: bool, text: Bytes) void {
            const file: std.Io.File = if (is_error) .stderr() else .stdout();
            // The build runner talks to the tests over their stdout.
            if (builtin.is_test and !is_error) return;
            // As Go's log, which has nobody to tell.
            file.writeStreamingAll(Owner.modulesOf(call.engine).io, text) catch {};
        }
    };
}
