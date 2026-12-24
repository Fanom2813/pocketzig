// Partial port of: plugins/jsvm/binds.go ($template), tools/template/registry.go (AddFuncs with script functions)
//! `$template`. The engines of a plugin share one registry and so one cache, as the VMs of Go do. A function that a
//! script adds lives in the engine that added it; another engine makes it again from its text, without the variables
//! around it, as a handler is made.
const std = @import("std");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const Registry = @import("../../tools/template/Registry.zig");
const Renderer = @import("../../tools/template/Renderer.zig");
const Template = @import("../../tools/template/Template.zig");
const worker = @import("../../tools/worker.zig");
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// What the engines share.
pub const Shared = struct {
    registry: Registry,
    /// The text of each function that a script added, by name. Guarded by `mutex`. Both are owned.
    sources: std.StringArrayHashMapUnmanaged(Bytes) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn init(gpa: Allocator, io: std.Io) !Shared {
        return .{ .registry = try .init(gpa, io) };
    }

    pub fn deinit(shared: *Shared) void {
        const gpa = shared.registry.gpa;
        for (shared.sources.keys(), shared.sources.values()) |name, source| {
            gpa.free(name);
            gpa.free(source);
        }
        shared.sources.deinit(gpa);
        shared.registry.deinit();
    }

    fn keep(shared: *Shared, name: Bytes, source: Bytes) !void {
        const gpa = shared.registry.gpa;
        const io = shared.registry.io;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        const copy = try gpa.dupe(u8, source);
        errdefer gpa.free(copy);
        if (shared.sources.getPtr(name)) |found| {
            gpa.free(found.*);
            found.* = copy;
            return;
        }
        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        try shared.sources.put(gpa, owned, copy);
    }

    fn sourceOf(shared: *Shared, arena: Allocator, name: Bytes) !?Bytes {
        const io = shared.registry.io;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        return try arena.dupe(u8, shared.sources.get(name) orelse return null);
    }
};

/// What one engine has.
pub const State = struct {
    /// The plugin's. An engine without one, as of a migration, makes its own.
    shared: ?*Shared = null,
    owned: ?*Shared = null,
    /// The functions that this engine has, by name.
    functions: std.StringArrayHashMapUnmanaged(Value) = .empty,

    pub fn deinit(state: *State, engine: *Engine) void {
        for (state.functions.keys(), state.functions.values()) |name, function| {
            engine.gpa.free(name);
            engine.free(function);
        }
        state.functions.deinit(engine.gpa);
        if (state.owned) |shared| {
            shared.deinit();
            engine.gpa.destroy(shared);
        }
    }

    fn registry(state: *State, engine: *Engine) !*Shared {
        if (state.shared) |shared| return shared;
        const made = try engine.gpa.create(Shared);
        errdefer engine.gpa.destroy(made);
        made.* = try .init(engine.gpa, bindings.State.of(engine).io);
        state.owned = made;
        state.shared = made;
        return made;
    }

    /// Takes over nothing: `function` is lent.
    fn keep(state: *State, engine: *Engine, name: Bytes, function: Value) !void {
        if (state.functions.getPtr(name)) |found| {
            const old = found.*;
            found.* = engine.dup(function);
            engine.free(old);
            return;
        }
        const owned = try engine.gpa.dupe(u8, name);
        errdefer engine.gpa.free(owned);
        try state.functions.put(engine.gpa, owned, function);
        _ = engine.dup(function);
    }
};

pub const Classes = struct {
    registry: Engine.Class(State),
    renderer: Engine.Class(Renderer),
};

pub fn bind(engine: *Engine) !Classes {
    const registry = try engine.defineClass(State, "TemplateRegistry");
    inline for (.{ .{ "loadFiles", loadFiles }, .{ "loadString", loadString }, .{ "loadFS", loadFs }, .{ "addFuncs", addFuncs } }) |item|
        try engine.method(registry, item[0], item[1]);
    const renderer = try engine.defineClass(Renderer, "TemplateRenderer");
    try engine.method(renderer, "render", render);
    return .{ .registry = registry, .renderer = renderer };
}

/// Takes the caller's reference, which ends with the handler.
fn wrap(call: *Call, renderer: *Renderer) !Value {
    errdefer renderer.release();
    return call.engine.wrapResource(bindings.State.of(call.engine).classes.templates.renderer, renderer);
}

fn texts(call: *Call, values: []const Value) ![]const Bytes {
    const result = try call.arena.alloc(Bytes, values.len);
    for (result, values) |*to, value| to.* = try call.engine.string(call.arena, value);
    return result;
}

fn loadString(state: *State, call: *Call, text: Bytes) !Value {
    const shared = try state.registry(call.engine);
    return wrap(call, try shared.registry.loadString(text));
}

fn loadFiles(state: *State, call: *Call, args: []const Value) !Value {
    const shared = try state.registry(call.engine);
    const paths = try texts(call, args);
    const pool = worker.io(bindings.State.of(call.engine).io);
    var task = try pool.concurrent(Registry.loadFiles, .{ &shared.registry, paths });
    return wrap(call, try task.await(pool));
}

/// The first argument is an fs.FS of Go: here the object of `$os.dirFS`.
fn loadFs(state: *State, call: *Call, root: Value, args: []const Value) !Value {
    if (!root.isObject()) return error.ExpectedDirFs;
    const dir = try call.engine.get(root, "__dir");
    defer call.engine.free(dir);
    if (!dir.isString()) return error.ExpectedDirFs;
    const shared = try state.registry(call.engine);
    const path = try call.engine.string(call.arena, dir);
    const patterns = try texts(call, args);
    const pool = worker.io(bindings.State.of(call.engine).io);
    var task = try pool.concurrent(Registry.loadFs, .{ &shared.registry, path, patterns });
    return wrap(call, try task.await(pool));
}

fn addFuncs(state: *State, call: *Call, funcs: Value) !Value {
    const engine = call.engine;
    const shared = try state.registry(engine);
    for (try engine.ownKeys(call.arena, funcs)) |name| {
        const function = try engine.get(funcs, name);
        defer engine.free(function);
        if (!engine.isFunction(function)) return error.NotAFunction;
        try shared.keep(name, try engine.string(call.arena, function));
        try state.keep(engine, name, function);
        try shared.registry.addFunc(name, .{ .call = unbound });
    }
    return engine.dup(call.this);
}

/// Stands in a set for a script function, which `render` puts in its place.
fn unbound(_: ?*anyopaque, _: Allocator, _: []const Template.Value) anyerror!Template.Value {
    return error.NoScriptEngine;
}

/// A script function during one rendering.
const Bound = struct {
    engine: *Engine,
    state: *State,
    name: Bytes,
    /// What the function threw.
    thrown: *Bytes,

    fn function(bound: *Bound, arena: Allocator) !Value {
        if (bound.state.functions.get(bound.name)) |found| return bound.engine.dup(found);
        const shared = bound.state.shared orelse return error.NoScriptEngine;
        const source = try shared.sourceOf(arena, bound.name) orelse return error.NoScriptEngine;
        const made = try bound.engine.compileFunction(source, "template.js");
        defer bound.engine.free(made);
        try bound.state.keep(bound.engine, bound.name, made);
        return bound.engine.dup(made);
    }

    fn call(ptr: ?*anyopaque, arena: Allocator, args: []const Template.Value) anyerror!Template.Value {
        const bound: *Bound = @ptrCast(@alignCast(ptr orelse return error.NoScriptEngine)); // set by `render`
        const engine = bound.engine;
        const callee = try bound.function(arena);
        defer engine.free(callee);
        const values = try arena.alloc(Value, args.len);
        var made: usize = 0;
        defer for (values[0..made]) |value| engine.free(value);
        for (values, args) |*to, arg| {
            to.* = try toScript(engine, arg);
            made += 1;
        }
        const result = engine.call(callee, .undef, values) catch |err| {
            if (err == error.Script) bound.thrown.* = try arena.dupe(u8, engine.thrown.message);
            return err;
        };
        defer engine.free(result);
        if (result.isString()) return .{ .string = try engine.string(arena, result) };
        return .from(try engine.toJson(arena, result));
    }
};

fn toScript(engine: *Engine, value: Template.Value) anyerror!Value {
    return switch (value) {
        .missing => .undef,
        .nil => .nil,
        .bool => |x| .boolean(x),
        .int => |x| .integer(x),
        .float => |x| .number(x),
        .string => |x| engine.newString(x),
        .safe => |x| engine.newString(x.text),
        .array => |x| engine.fromJson(.{ .array = x }),
        .object => |x| engine.fromJson(.{ .object = x }),
        .map => |fields| {
            const result = try engine.newObject();
            errdefer engine.free(result);
            for (fields) |field| try engine.defineField(result, field.name, try toScript(engine, field.value));
            return result;
        },
    };
}

fn render(renderer: *Renderer, call: *Call, data: Value) !Bytes {
    const engine = call.engine;
    const state = bindings.State.of(engine);
    const value: Template.Value = if (data.isUndefined()) .nil else .from(try engine.toJson(call.arena, data));
    var thrown: Bytes = "";
    var funcs: ?Template.Funcs = null;
    if (renderer.template) |template| for (template.funcs.keys(), template.funcs.values(), 0..) |name, found, i| {
        if (found.call != &unbound) continue;
        if (funcs == null) funcs = try template.funcs.clone(call.arena);
        const bound = try call.arena.create(Bound);
        bound.* = .{ .engine = engine, .state = &state.templates, .name = name, .thrown = &thrown };
        // A clone keeps the order.
        if (funcs) |*own| own.values()[i] = .{ .ctx = bound, .call = Bound.call };
    };
    var diag: Template.Diagnostic = .{};
    return renderer.renderWith(call.arena, value, if (funcs) |*own| own else null, &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var message = diag.message;
        // The template only knows the name of the Zig error.
        if (thrown.len > 0 and std.mem.endsWith(u8, message, "Script"))
            message = try std.mem.concat(call.arena, u8, &.{ message[0 .. message.len - "Script".len], thrown });
        return bindings.raise(engine, err, message, null);
    };
}
