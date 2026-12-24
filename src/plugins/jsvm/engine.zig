// Ported from: plugins/jsvm/mapper.go
// Partial port of: plugins/jsvm/binds.go (missing here: the bindings; this is what they are built on)
//! One QuickJS-ng runtime with one context. All of QuickJS stays in this file.
//!
//! Who gets a `Value` from a function here owns it and frees it with `free`, unless that function says that it
//! lends it. Arguments of `call`, `get` and the like are lent to them; `set` and `setIndex` take the value.
//!
//! Objects of a `Class` point to Zig memory of one call: `leave` cuts them off, and a method on such an object
//! then throws.
const std = @import("std");
const zio = @import("zio");
const c = @import("c");
const json = @import("../../tools/json.zig");
const DateTime = @import("../../tools/types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Engine = @This();

pub const Options = struct {
    memory_limit: usize = 256 << 20,
    /// The most script stack a lease gets. It gets less when the native stack has less left.
    stack_size: usize = 512 << 10,
    /// What stays of the native stack below the script's part, for Zig and SQLite.
    native_reserve: usize = 256 << 10,
    /// Below this much script stack there is no lease.
    min_stack: usize = 96 << 10,
    /// The stack of a thread that runs no fiber, which can not be asked for. Scripts and the handlers inside each
    /// other get half of it.
    thread_stack: usize = 8 << 20,
    /// The text of a Zig error as scripts see it. Without one it is the name of the error.
    error_text: ?*const fn (anyerror) ?Bytes = null,

    /// The script stack for a lease that starts here, at `depth` handlers inside each other.
    pub fn room(options: Options, depth: u8) error{StackOverflow}!usize {
        const left = stackLeft() orelse options.thread_stack / 2 -| @as(usize, depth) * (options.native_reserve + options.min_stack);
        const for_script = left -| options.native_reserve;
        if (for_script < options.min_stack) return error.StackOverflow;
        return @min(for_script, options.stack_size);
    }
};

/// What tells one fiber, or thread without fibers, from the others.
pub fn fiber() usize {
    if (zio.coro.Coroutine.getCurrent()) |coroutine| {
        if (coroutine.context.stack_info.base != 0) return @intFromPtr(coroutine);
    }
    return std.Thread.getCurrentId();
}

/// The native stack below the caller, down to the guard page, or null on a thread that runs no fiber.
pub fn stackLeft() ?usize {
    const coroutine = zio.coro.Coroutine.getCurrent() orelse return null;
    const stack = &coroutine.context.stack_info;
    // Zero for the task that stands for a thread itself.
    if (stack.base == 0) return null;
    // zio commits a stack as it is used, half as much again each time, and aborts when that step does not fit: of
    // 8 MiB only 6.75 could be used. Committing the rest at once (address space, not memory) avoids it; later calls
    // return without a system call.
    zio.coro.stackExtend(stack, .full) catch return @frameAddress() -| stack.limit;
    return @frameAddress() -| (@intFromPtr(stack.allocation_ptr) + std.heap.pageSize());
}

pub const Value = struct {
    raw: c.JSValue,

    pub const undef: Value = special(c.JS_TAG_UNDEFINED, 0);
    pub const nil: Value = special(c.JS_TAG_NULL, 0);
    const exception: Value = special(c.JS_TAG_EXCEPTION, 0);

    fn special(tag: i64, payload: u32) Value {
        return .{ .raw = .{ .u = .{ .uint64 = payload }, .tag = tag } };
    }
    pub fn boolean(x: bool) Value {
        return special(c.JS_TAG_BOOL, @intFromBool(x));
    }
    pub fn number(x: f64) Value {
        return .{ .raw = .{ .u = .{ .float64 = x }, .tag = c.JS_TAG_FLOAT64 } };
    }
    pub fn integer(x: i64) Value {
        const small = std.math.cast(i32, x) orelse return number(@floatFromInt(x));
        return special(c.JS_TAG_INT, @bitCast(small));
    }

    pub fn isUndefined(v: Value) bool {
        return v.raw.tag == c.JS_TAG_UNDEFINED;
    }
    pub fn isNull(v: Value) bool {
        return v.raw.tag == c.JS_TAG_NULL;
    }
    /// null or undefined.
    pub fn isNil(v: Value) bool {
        return v.isNull() or v.isUndefined();
    }
    pub fn isBool(v: Value) bool {
        return v.raw.tag == c.JS_TAG_BOOL;
    }
    pub fn isNumber(v: Value) bool {
        return v.raw.tag == c.JS_TAG_INT or v.raw.tag == c.JS_TAG_FLOAT64;
    }
    pub fn isString(v: Value) bool {
        return v.raw.tag == c.JS_TAG_STRING or v.raw.tag == c.JS_TAG_STRING_ROPE;
    }
    pub fn isObject(v: Value) bool {
        return v.raw.tag == c.JS_TAG_OBJECT;
    }
    pub fn isArray(v: Value) bool {
        return c.JS_IsArray(v.raw);
    }
    pub fn isDate(v: Value) bool {
        return c.JS_IsDate(v.raw);
    }
    fn isException(v: Value) bool {
        return v.raw.tag == c.JS_TAG_EXCEPTION;
    }
};

/// The objects of one Zig type. Its id is good for the engine that made it.
pub fn Class(comptime T: type) type {
    return struct {
        id: c.JSClassID,
        pub const Target = T;
    };
}

const max_spare = 64;

/// What a wrapper object points to. It belongs to the object and is in `cells` while the call lasts.
const Cell = struct {
    engine: *Engine,
    target: ?*anyopaque,
    /// Not in `cells` and never cut off.
    permanent: bool = false,
    cleanup: ?*const fn (*anyopaque) void = null,
    /// The handler that made it: 0 for the outer one of a lease.
    level: u32 = 0,
    previous: ?*Cell = null,
    next: ?*Cell = null,

    fn release(cell: *Cell) void {
        if (cell.cleanup) |cleanup| {
            if (cell.target) |target| cleanup(target);
        }
    }
};

/// What a script threw, from the last call that failed. Good until the next failure or `leave`.
pub const Thrown = struct {
    /// "Error: text", as `String(error)` gives it.
    message: Bytes = "",
    stack: Bytes = "",
    /// Lent. Read `status` and `data` of an ApiError from it.
    value: Value = .undef,
    /// An InternalError, which a script can not catch: interrupted or out of memory.
    uncatchable: bool = false,
};

/// The arguments of a Zig function that a script calls.
pub const Call = struct {
    engine: *Engine,
    /// For what lives until the function returns.
    arena: Allocator,
    /// Lent.
    this: Value,
    /// Lent.
    args: []const Value,

    pub fn arg(self: *const Call, index: usize) Value {
        return if (index < self.args.len) self.args[index] else .undef;
    }
};

gpa: Allocator,
options: Options,
runtime: *c.JSRuntime,
context: *c.JSContext,
/// The wrappers of the current call.
cells: ?*Cell = null,
/// Cells of dropped wrappers for the next ones, `max_spare` at most.
spare: ?*Cell = null,
spare_count: u8 = 0,
/// Atoms of names that the code has as literals, so there is a fixed number of them.
atoms: std.StringHashMapUnmanaged(c.JSAtom) = .empty,
/// The property of an error object that holds the Zig error it was made from. Scripts can not see it.
error_atom: c.JSAtom = 0,
thrown: Thrown = .{},
thrown_arena: std.heap.ArenaAllocator,
/// Set for a lease: the script stops soon after it becomes true.
interrupt: ?*const std.atomic.Value(bool) = null,
/// The interrupt flag stopped the running script.
was_interrupted: bool = false,
/// The bytes that QuickJS holds from `gpa`.
allocated: usize = 0,
/// The allocator, not the memory limit, refused memory.
allocator_failed: bool = false,
/// Memory ran out at least once. What scripts built can be half done, so a pool does not use the engine again.
broken: bool = false,
/// How many handlers run in this engine inside the outer one.
level: u32 = 0,
/// Where the native stack was when the lease started.
stack_base: usize = 0,
/// The lowest address of the native stack of the fiber that has the lease; null on a thread without fibers.
stack_floor: ?usize = null,
/// Set when a handler inside another failed in a way that ends all of them: scripts can not catch it.
fatal: ?anyerror = null,
/// Of the one who made the engine.
user: ?*anyopaque = null,

/// `gpa` must be thread safe. The engine does not move, so it can be used by another thread later.
pub fn init(gpa: Allocator, options: Options) Allocator.Error!*Engine {
    const engine = try gpa.create(Engine);
    errdefer gpa.destroy(engine);
    engine.* = .{ .gpa = gpa, .options = options, .runtime = undefined, .context = undefined, .thrown_arena = .init(gpa) };
    const functions: c.JSMallocFunctions = .{
        .js_calloc = calloc,
        .js_malloc = malloc,
        .js_free = freeMemory,
        .js_realloc = realloc,
        .js_malloc_usable_size = usableSize,
    };
    engine.runtime = c.JS_NewRuntime2(&functions, engine) orelse return error.OutOfMemory;
    errdefer c.JS_FreeRuntime(engine.runtime);
    c.JS_SetMaxStackSize(engine.runtime, options.stack_size);
    c.JS_SetInterruptHandler(engine.runtime, interrupted, engine);
    engine.context = c.JS_NewContext(engine.runtime) orelse return error.OutOfMemory;
    errdefer c.JS_FreeContext(engine.context);
    c.JS_SetContextOpaque(engine.context, engine);
    if (!c.pz_add_methods(engine.context)) return error.OutOfMemory;
    const symbol: Value = .{ .raw = c.JS_NewPrivateSymbol(engine.context, "zig") };
    if (symbol.isException()) return engine.outOfMemory();
    defer engine.free(symbol);
    engine.error_atom = c.JS_ValueToAtom(engine.context, symbol.raw);
    if (engine.error_atom == c.JS_ATOM_NULL) return engine.outOfMemory();
    return engine;
}

pub fn deinit(engine: *Engine) void {
    engine.leave();
    var atoms = engine.atoms.valueIterator();
    while (atoms.next()) |a| c.JS_FreeAtom(engine.context, a.*);
    engine.atoms.deinit(engine.gpa);
    c.JS_FreeAtom(engine.context, engine.error_atom);
    c.JS_FreeContext(engine.context);
    // Stops the program if a value was not freed.
    c.JS_FreeRuntime(engine.runtime);
    while (engine.spare) |cell| {
        engine.spare = cell.next;
        engine.gpa.destroy(cell);
    }
    engine.thrown_arena.deinit();
    engine.gpa.destroy(engine);
}

/// The start of a lease, on the fiber that will run the scripts.
pub fn enter(engine: *Engine, room: usize) void {
    c.JS_SetMaxStackSize(engine.runtime, room);
    c.JS_UpdateStackTop(engine.runtime);
    engine.stack_base = @frameAddress();
    engine.stack_floor = if (stackLeft()) |left| @frameAddress() -| left else null;
}

/// The start of a handler inside another one that runs in this engine. It goes on with the script stack of the lease.
pub fn nest(engine: *Engine) error{StackOverflow}!void {
    const left = if (engine.stack_floor) |floor|
        @frameAddress() -| floor
    else
        engine.options.thread_stack / 2 -| (engine.stack_base -| @frameAddress());
    if (left < engine.options.native_reserve + engine.options.min_stack) {
        engine.fail(error.StackOverflow);
        return error.StackOverflow;
    }
    engine.level += 1;
}

/// The end of a handler inside another: the wrappers it made lose their targets, the others stay.
pub fn unnest(engine: *Engine) void {
    // The list has the newest first, and what is newer than this level is gone.
    while (engine.cells) |cell| {
        if (cell.level < engine.level) break;
        engine.cells = cell.next;
        if (cell.next) |next| next.previous = null;
        cell.release();
        cell.* = .{ .engine = engine, .target = null };
    }
    engine.level -= 1;
}

/// Ends every handler that runs in the engine, which is not used again.
fn fail(engine: *Engine, err: anyerror) void {
    engine.fatal = err;
    engine.broken = true;
}

fn releaseCells(engine: *Engine) void {
    var next = engine.cells;
    while (next) |cell| {
        next = cell.next;
        cell.release();
        cell.* = .{ .engine = engine, .target = null };
    }
    engine.cells = null;
}

/// Release wrappers before their arena ends, including any created by pending jobs.
pub fn leave(engine: *Engine) void {
    engine.releaseCells();
    // A failed call can leave reactions of promises behind; they must not run in the next lease.
    engine.forgetThrown();
    while (true) {
        var context: ?*c.JSContext = null;
        const status = c.JS_ExecutePendingJob(engine.runtime, &context);
        if (status == 0) break;
        if (status < 0) engine.clearException();
    }
    engine.releaseCells();
    engine.interrupt = null;
    engine.was_interrupted = false;
    engine.allocator_failed = false;
    engine.fatal = null;
    engine.level = 0;
}

/// The bytes of all objects, also of those that only the garbage collector would find. Slow, for tests.
pub fn used(engine: *Engine) i64 {
    var usage: c.JSMemoryUsage = undefined;
    c.JS_ComputeMemoryUsage(engine.runtime, &usage);
    return usage.malloc_size;
}

pub fn collectGarbage(engine: *Engine) void {
    c.JS_RunGC(engine.runtime);
}

// Memory: every block has its size in front of it.

const header = 16;
const Block = []align(header) u8;

fn engineOf(ptr: ?*anyopaque) *Engine {
    return @ptrCast(@alignCast(ptr.?)); // `init` passes the engine
}

/// The size that `userPointer` wrote, `header` bytes before the memory that QuickJS has.
fn sizeOf(ptr: *const anyopaque) usize {
    const start: [*]const u8 = @ptrCast(ptr);
    const size: *const usize = @ptrCast(@alignCast(start - header));
    return size.*;
}

fn blockOf(ptr: *anyopaque) Block {
    const start: [*]u8 = @ptrCast(ptr);
    const base: [*]align(header) u8 = @alignCast(start - header);
    return base[0 .. sizeOf(ptr) + header];
}

fn userPointer(engine: *Engine, block: Allocator.Error!Block) ?*anyopaque {
    const memory = block catch {
        engine.allocator_failed = true;
        engine.broken = true;
        return null;
    };
    const size: *usize = @ptrCast(memory.ptr);
    size.* = memory.len - header;
    engine.allocated += memory.len - header;
    return memory.ptr + header;
}

/// The limit is kept here and not by QuickJS, so that reaching it marks the engine.
fn allocate(engine: *Engine, size: usize) Allocator.Error!Block {
    if (size > engine.options.memory_limit -| engine.allocated) return error.OutOfMemory;
    const total = std.math.add(usize, size, header) catch return error.OutOfMemory;
    // The raw calls do not fill memory with a pattern, which a safe build otherwise does for each block.
    const memory = engine.gpa.rawAlloc(total, .fromByteUnits(header), @returnAddress()) orelse return error.OutOfMemory;
    return @alignCast(memory[0..total]);
}

fn malloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const engine = engineOf(ptr);
    return userPointer(engine, allocate(engine, size));
}

fn calloc(ptr: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, count, size) catch return null;
    const memory: [*]u8 = @ptrCast(malloc(ptr, total) orelse return null);
    @memset(memory[0..total], 0);
    return memory;
}

fn freeMemory(ptr: ?*anyopaque, memory: ?*anyopaque) callconv(.c) void {
    const engine = engineOf(ptr);
    const block = blockOf(memory orelse return);
    engine.allocated -= block.len - header;
    engine.gpa.rawFree(block, .fromByteUnits(header), @returnAddress());
}

fn realloc(ptr: ?*anyopaque, memory: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const engine = engineOf(ptr);
    const old = memory orelse return malloc(ptr, size);
    const total = std.math.add(usize, size, header) catch return null;
    const block = blockOf(old);
    const before = block.len - header;
    const fits = size <= before or size - before <= engine.options.memory_limit -| engine.allocated;
    const moved = userPointer(engine, if (fits) engine.gpa.realloc(block, total) else error.OutOfMemory);
    if (moved != null) engine.allocated -= before;
    return moved;
}

fn usableSize(memory: ?*const anyopaque) callconv(.c) usize {
    return sizeOf(memory orelse return 0);
}

fn interrupted(_: ?*c.JSContext, ptr: ?*anyopaque) callconv(.c) c_int {
    const engine = engineOf(ptr);
    const flag = engine.interrupt orelse return 0;
    if (!flag.load(.monotonic)) return 0;
    engine.was_interrupted = true;
    return 1;
}

// Errors.

pub const Error = error{ Script, Interrupted, OutOfMemory };

/// The pending exception of QuickJS as a Zig error: the one it was made from, `Interrupted`, or `Script`.
fn takeException(engine: *Engine) anyerror {
    const context = engine.context;
    const value: Value = .{ .raw = c.JS_GetException(context) };
    if (engine.allocator_failed) {
        engine.free(value);
        engine.forgetThrown();
        engine.allocator_failed = false;
        if (engine.level > 0) engine.fail(error.OutOfMemory);
        return error.OutOfMemory;
    }
    engine.forgetThrown();
    const arena = engine.thrown_arena.allocator();
    engine.thrown.value = value;
    if (c.JS_IsUncatchableError(value.raw)) {
        c.JS_ClearUncatchableError(context, value.raw);
        engine.thrown.uncatchable = true;
    }
    if (engine.fatal) |err| return err;
    if (engine.was_interrupted) {
        engine.was_interrupted = false;
        engine.thrown.message = "InternalError: interrupted";
        return error.Interrupted;
    }
    // At the memory limit there may be none left even for the error object.
    if (value.isNull()) {
        engine.thrown.message = "InternalError: out of memory";
        return error.Script;
    }
    // None of what follows may call `takeException` again: near the stack limit each step can throw.
    engine.thrown.message = engine.textOf(arena, value);
    if (engine.level > 0 and std.mem.startsWith(u8, engine.thrown.message, "RangeError: Maximum call stack")) {
        engine.fail(error.StackOverflow);
        return error.StackOverflow;
    }
    if (!value.isObject()) return error.Script;
    var code: ?anyerror = null;
    const held: Value = .{ .raw = c.JS_GetProperty(context, value.raw, engine.error_atom) };
    if (held.raw.tag == c.JS_TAG_INT) {
        if (std.math.cast(@Int(.unsigned, @bitSizeOf(anyerror)), held.raw.u.uint64)) |small| {
            if (small != 0) code = @errorFromInt(small);
        }
    }
    if (held.isException()) engine.clearException() else engine.free(held);
    const stack: Value = .{ .raw = c.JS_GetPropertyStr(context, value.raw, "stack") };
    if (stack.isString()) engine.thrown.stack = engine.textOf(arena, stack);
    if (stack.isException()) engine.clearException() else engine.free(stack);
    return code orelse error.Script;
}

/// `String(value)`, or "" if that fails too.
fn textOf(engine: *Engine, arena: Allocator, value: Value) Bytes {
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen2(engine.context, &len, value.raw, false) orelse {
        engine.clearException();
        return "";
    };
    defer c.JS_FreeCString(engine.context, ptr);
    return arena.dupe(u8, ptr[0..len]) catch "";
}

fn forgetThrown(engine: *Engine) void {
    engine.free(engine.thrown.value);
    engine.thrown = .{};
    _ = engine.thrown_arena.reset(.retain_capacity);
}

/// Drops an exception that the caller turns into something else.
pub fn clearException(engine: *Engine) void {
    engine.free(.{ .raw = c.JS_GetException(engine.context) });
}

fn outOfMemory(engine: *Engine) error{OutOfMemory} {
    engine.clearException();
    return error.OutOfMemory;
}

fn checked(engine: *Engine, raw: c.JSValue) anyerror!Value {
    const value: Value = .{ .raw = raw };
    if (value.isException()) return engine.takeException();
    return value;
}

fn check(engine: *Engine, status: c_int) anyerror!void {
    if (status < 0) return engine.takeException();
}

/// Makes `value`, which it takes, the exception of the running Zig function.
pub fn throw(engine: *Engine, value: Value) error{Thrown} {
    _ = c.JS_Throw(engine.context, value.raw);
    return error.Thrown;
}

/// Throws the pending exception again after a failed call inside a Zig function, or the error as Go's GoError.
fn throwError(engine: *Engine, err: anyerror) Value {
    const context = engine.context;
    // An InternalError, which no script catches.
    if (engine.fatal) |fatal| return .{ .raw = c.JS_ThrowInternalError(context, "%s", @errorName(fatal).ptr) };
    if (err == error.Thrown) return .exception;
    if (err == error.OutOfMemory) return .{ .raw = c.JS_ThrowOutOfMemory(context) };
    if (err == error.Interrupted) {
        engine.was_interrupted = true;
        return .{ .raw = c.JS_ThrowInternalError(context, "interrupted") };
    }
    // A script error that comes back through Zig keeps its value and so its status, data and stack.
    if (err == error.Script and engine.thrown.value.isObject()) {
        if (engine.thrown.uncatchable) c.JS_SetUncatchableError(context, engine.thrown.value.raw);
        _ = c.JS_Throw(context, c.JS_DupValue(context, engine.thrown.value.raw));
        return .exception;
    }
    const text = if (engine.options.error_text) |describe| describe(err) orelse @errorName(err) else @errorName(err);
    const object = engine.newGoError(err, text) catch return .{ .raw = c.JS_ThrowOutOfMemory(context) };
    _ = c.JS_Throw(context, object.raw);
    return .exception;
}

/// The error object that a script gets for a Zig error. It becomes that error again when it is not caught.
pub fn newGoError(engine: *Engine, err: anyerror, text: Bytes) anyerror!Value {
    const object = try engine.checked(c.JS_NewError(engine.context));
    errdefer engine.free(object);
    const flags = c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE;
    try engine.define(object, "name", try engine.newString("GoError"), flags);
    try engine.define(object, "message", try engine.newString(text), flags);
    try engine.mark(object, err);
    return object;
}

/// Makes `object` become `err` when it is thrown and not caught.
pub fn mark(engine: *Engine, object: Value, err: anyerror) !void {
    try engine.check(c.JS_DefinePropertyValue(engine.context, object.raw, engine.error_atom, Value.integer(@intFromError(err)).raw, 0));
}

// Values.

pub fn free(engine: *Engine, value: Value) void {
    c.JS_FreeValue(engine.context, value.raw);
}

/// One more owner of a lent value.
pub fn dup(engine: *Engine, value: Value) Value {
    return .{ .raw = c.JS_DupValue(engine.context, value.raw) };
}

pub fn newString(engine: *Engine, text: Bytes) anyerror!Value {
    return engine.checked(c.JS_NewStringLen(engine.context, text.ptr, text.len));
}

/// A buffer with a copy of `bytes`.
pub fn newArrayBuffer(engine: *Engine, bytes: []const u8) anyerror!Value {
    return engine.checked(c.JS_NewArrayBufferCopy(engine.context, bytes.ptr, bytes.len));
}

/// Go's []byte as a script gets it, in one copy.
pub fn newBytes(engine: *Engine, bytes: []const u8) anyerror!Value {
    return engine.checked(c.JS_NewUint8ArrayCopy(engine.context, bytes.ptr, bytes.len));
}

/// The bytes of an ArrayBuffer, lent; null for any other value.
pub fn arrayBuffer(engine: *Engine, value: Value) ?[]const u8 {
    if (!c.JS_IsArrayBuffer(value.raw)) return null;
    var len: usize = 0;
    const ptr = c.JS_GetArrayBuffer(engine.context, &len, value.raw) orelse {
        // A detached one.
        engine.clearException();
        return null;
    };
    return ptr[0..len];
}

pub fn newObject(engine: *Engine) anyerror!Value {
    return engine.checked(c.JS_NewObject(engine.context));
}

pub fn newArray(engine: *Engine) anyerror!Value {
    return engine.checked(c.JS_NewArray(engine.context));
}

pub fn newDate(engine: *Engine, epoch_ms: f64) anyerror!Value {
    return engine.checked(c.JS_NewDate(engine.context, epoch_ms));
}

pub fn global(engine: *Engine) Value {
    return .{ .raw = c.JS_GetGlobalObject(engine.context) };
}

pub fn isFunction(engine: *Engine, value: Value) bool {
    return c.JS_IsFunction(engine.context, value.raw);
}

pub fn toBool(engine: *Engine, value: Value) anyerror!bool {
    const truth = c.JS_ToBool(engine.context, value.raw);
    try engine.check(truth);
    return truth != 0;
}

/// JavaScript's ToIntegerOrInfinity, saturated; NaN is 0.
pub fn toInt(engine: *Engine, value: Value) anyerror!i64 {
    var result: i64 = 0;
    try engine.check(c.JS_ToInt64(engine.context, &result, value.raw));
    return result;
}

pub fn toFloat(engine: *Engine, value: Value) anyerror!f64 {
    var result: f64 = 0;
    try engine.check(c.JS_ToFloat64(engine.context, &result, value.raw));
    return result;
}

/// The bytes of a string inside the engine, converted first if the value is none. `freeText` gives them back.
fn borrowText(engine: *Engine, value: Value) anyerror!Bytes {
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen2(engine.context, &len, value.raw, false) orelse return engine.takeException();
    return ptr[0..len];
}

fn freeText(engine: *Engine, text: Bytes) void {
    c.JS_FreeCString(engine.context, text.ptr);
}

/// `String(value)` as a copy in `arena`.
pub fn string(engine: *Engine, arena: Allocator, value: Value) anyerror!Bytes {
    const text = try engine.borrowText(value);
    defer engine.freeText(text);
    return arena.dupe(u8, text);
}

/// The atom of a name that is a literal in the code.
pub fn atom(engine: *Engine, comptime name: [:0]const u8) Allocator.Error!c.JSAtom {
    const entry = try engine.atoms.getOrPut(engine.gpa, name);
    if (!entry.found_existing) {
        entry.value_ptr.* = c.JS_NewAtomLen(engine.context, name.ptr, name.len);
        if (entry.value_ptr.* == c.JS_ATOM_NULL) {
            _ = engine.atoms.remove(name);
            return engine.outOfMemory();
        }
    }
    return entry.value_ptr.*;
}

fn newAtom(engine: *Engine, name: Bytes) Allocator.Error!c.JSAtom {
    const result = c.JS_NewAtomLen(engine.context, name.ptr, name.len);
    if (result == c.JS_ATOM_NULL) return engine.outOfMemory();
    return result;
}

fn getAtom(engine: *Engine, object: Value, name: c.JSAtom) anyerror!Value {
    return engine.checked(c.JS_GetProperty(engine.context, object.raw, name));
}

/// A name that is looked up often, for as long as the engine lives.
pub const Name = struct { atom: c.JSAtom };

pub fn keepName(engine: *Engine, comptime name: [:0]const u8) Allocator.Error!Name {
    return .{ .atom = try engine.atom(name) };
}

/// Where a plain string is in memory: the same string for as long as someone owns it. Null for other values.
pub fn placeOf(value: Value) ?usize {
    return if (value.raw.tag == c.JS_TAG_STRING) @intFromPtr(value.raw.u.ptr) else null;
}

/// Takes `value`.
pub fn setNamed(engine: *Engine, object: Value, name: Name, value: Value) anyerror!void {
    try engine.check(c.JS_SetProperty(engine.context, object.raw, name.atom, value.raw));
}

/// An own property that scripts can read and not change. Takes `value`.
pub fn defineNamed(engine: *Engine, object: Value, name: Name, value: Value) anyerror!void {
    try engine.check(c.JS_DefinePropertyValue(engine.context, object.raw, name.atom, value.raw, c.JS_PROP_ENUMERABLE | c.JS_PROP_CONFIGURABLE));
}

/// Whether the global variable `name` is `object`.
pub fn globalIs(engine: *Engine, name: Name, object: Value) bool {
    return c.pz_global_is(engine.context, name.atom, object.raw);
}

pub fn get(engine: *Engine, object: Value, name: Bytes) anyerror!Value {
    const a = try engine.newAtom(name);
    defer c.JS_FreeAtom(engine.context, a);
    return engine.getAtom(object, a);
}

/// Takes `value`, also when it fails.
pub fn set(engine: *Engine, object: Value, name: Bytes, value: Value) anyerror!void {
    const a = engine.newAtom(name) catch |err| {
        engine.free(value);
        return err;
    };
    defer c.JS_FreeAtom(engine.context, a);
    try engine.check(c.JS_SetProperty(engine.context, object.raw, a, value.raw));
}

/// An own property, also one named `__proto__`. Takes `value`.
pub fn define(engine: *Engine, object: Value, name: Bytes, value: Value, flags: c_int) anyerror!void {
    const a = engine.newAtom(name) catch |err| {
        engine.free(value);
        return err;
    };
    defer c.JS_FreeAtom(engine.context, a);
    try engine.check(c.JS_DefinePropertyValue(engine.context, object.raw, a, value.raw, flags));
}

pub fn getIndex(engine: *Engine, object: Value, index: u32) anyerror!Value {
    return engine.checked(c.JS_GetPropertyUint32(engine.context, object.raw, index));
}

/// Takes `value`.
pub fn setIndex(engine: *Engine, object: Value, index: u32, value: Value) anyerror!void {
    try engine.check(c.JS_SetPropertyUint32(engine.context, object.raw, index, value.raw));
}

pub fn length(engine: *Engine, object: Value) anyerror!u32 {
    var result: i64 = 0;
    try engine.check(c.JS_GetLength(engine.context, object.raw, &result));
    return std.math.cast(u32, result) orelse error.TooLarge;
}

// Running.

/// Runs a script. `filename` is what stacks show.
pub fn eval(engine: *Engine, source: Bytes, filename: [:0]const u8) anyerror!Value {
    const copy = try engine.gpa.dupeSentinel(u8, source, 0);
    defer engine.gpa.free(copy);
    const result = try engine.checked(c.JS_Eval(engine.context, copy.ptr, copy.len, filename.ptr, c.JS_EVAL_TYPE_GLOBAL));
    errdefer engine.free(result);
    try engine.runJobs();
    return result;
}

/// The function that `source` is the text of. It is parsed here once and then called as often as needed.
pub fn compileFunction(engine: *Engine, source: Bytes, filename: [:0]const u8) anyerror!Value {
    const wrapped = try std.mem.concat(engine.gpa, u8, &.{ "(", source, "\n)" });
    defer engine.gpa.free(wrapped);
    const result = try engine.eval(wrapped, filename);
    errdefer engine.free(result);
    if (!engine.isFunction(result)) return error.NotAFunction;
    return result;
}

/// `callee`, `this` and `args` are lent.
pub fn call(engine: *Engine, callee: Value, this: Value, args: []const Value) anyerror!Value {
    // QuickJS reads the arguments only.
    const list: [*c]c.JSValue = @ptrCast(@constCast(args.ptr));
    const result = try engine.checked(c.JS_Call(engine.context, callee.raw, this.raw, std.math.cast(c_int, args.len) orelse return error.TooLarge, list));
    errdefer engine.free(result);
    try engine.runJobs();
    return result;
}

/// Runs the reactions of promises, so that none is left for a later call.
fn runJobs(engine: *Engine) anyerror!void {
    while (true) {
        var context: ?*c.JSContext = null;
        const status = c.JS_ExecutePendingJob(engine.runtime, &context);
        if (status == 0) return;
        try engine.check(status);
    }
}

/// The error of a rejected promise, which an async handler gives instead of throwing.
pub fn rejection(engine: *Engine, value: Value) anyerror!void {
    if (c.JS_PromiseState(engine.context, value.raw) != c.JS_PROMISE_REJECTED) return;
    _ = c.JS_Throw(engine.context, c.JS_PromiseResult(engine.context, value.raw));
    return engine.takeException();
}

// JSON.

const max_depth = 200;

/// A value as Go sees an exported one: objects with `toJSON` by it, dates as RFC 3339 text, functions left out.
/// Own enumerable string keys, copied into the caller's arena.
pub fn ownKeys(engine: *Engine, arena: Allocator, value: Value) anyerror![]const Bytes {
    if (!value.isObject()) return error.ExpectedObject;
    var table: [*c]c.JSPropertyEnum = null;
    var count: u32 = 0;
    try engine.check(c.JS_GetOwnPropertyNames(engine.context, &table, &count, value.raw, c.JS_GPN_STRING_MASK | c.JS_GPN_ENUM_ONLY));
    defer c.JS_FreePropertyEnum(engine.context, table, count);
    const keys = try arena.alloc(Bytes, count);
    for (keys, 0..) |*key, i| {
        var len: usize = 0;
        const name = c.JS_AtomToCStringLen(engine.context, &len, table[i].atom) orelse return engine.takeException();
        defer c.JS_FreeCString(engine.context, name);
        key.* = try arena.dupe(u8, name[0..len]);
    }
    return keys;
}

pub fn defineField(engine: *Engine, object: Value, key: Bytes, value: Value) anyerror!void {
    try engine.define(object, key, value, c.JS_PROP_C_W_E);
}

pub fn toJson(engine: *Engine, arena: Allocator, value: Value) anyerror!json.Value {
    return engine.toJsonAt(arena, value, 0);
}

fn toJsonAt(engine: *Engine, arena: Allocator, value: Value, depth: u32) anyerror!json.Value {
    if (value.isNil()) return .null;
    if (value.isBool()) return .{ .bool = try engine.toBool(value) };
    if (value.raw.tag == c.JS_TAG_INT) return .{ .integer = try engine.toInt(value) };
    if (value.isNumber()) return .{ .float = try engine.toFloat(value) };
    if (!value.isObject()) return .{ .string = try engine.string(arena, value) };
    if (depth == max_depth) return error.TooDeep;
    if (value.isDate()) return engine.dateJson(arena, value);
    if (engine.isFunction(value)) return .null;
    if (value.isArray()) {
        const len = try engine.length(value);
        // A sparse array can claim any length.
        if (len > 1 << 22) return error.TooLarge;
        const items = try arena.alloc(json.Value, len);
        for (items, 0..) |*to, i| {
            const item = try engine.getIndex(value, @intCast(i)); // i < len, which is a u32
            defer engine.free(item);
            to.* = try engine.toJsonAt(arena, item, depth + 1);
        }
        return .{ .array = items };
    }
    const to_json = try engine.getAtom(value, try engine.atom("toJSON"));
    defer engine.free(to_json);
    if (engine.isFunction(to_json)) {
        const plain = try engine.call(to_json, value, &.{});
        defer engine.free(plain);
        return engine.toJsonAt(arena, plain, depth + 1);
    }
    return .{ .object = try engine.fieldsJson(arena, value, depth) };
}

/// The enumerable fields of an object, without asking its own `toJSON`.
pub fn fieldsJson(engine: *Engine, arena: Allocator, value: Value, depth: u32) anyerror!json.Object {
    var table: [*c]c.JSPropertyEnum = null;
    var count: u32 = 0;
    try engine.check(c.JS_GetOwnPropertyNames(engine.context, &table, &count, value.raw, c.JS_GPN_STRING_MASK | c.JS_GPN_ENUM_ONLY));
    defer c.JS_FreePropertyEnum(engine.context, table, count);
    var result: json.Object = .empty;
    for (0..count) |i| {
        const item = try engine.getAtom(value, table[i].atom);
        defer engine.free(item);
        if (item.isUndefined() or engine.isFunction(item)) continue;
        var len: usize = 0;
        const name = c.JS_AtomToCStringLen(engine.context, &len, table[i].atom) orelse return engine.takeException();
        defer c.JS_FreeCString(engine.context, name);
        try result.put(arena, try arena.dupe(u8, name[0..len]), try engine.toJsonAt(arena, item, depth + 1));
    }
    return result;
}

/// Writes `value` as `toJson` and `json.Value.write` would, but without the tree between them. `special` writes the
/// objects that it knows and says whether it did.
pub fn writeJson(engine: *Engine, arena: Allocator, writer: *std.Io.Writer, value: Value, comptime special: fn (*Engine, *std.Io.Writer, Value) anyerror!bool) anyerror!void {
    return engine.writeJsonAt(arena, writer, value, special, 0);
}

fn writeJsonAt(engine: *Engine, arena: Allocator, writer: *std.Io.Writer, value: Value, comptime special: fn (*Engine, *std.Io.Writer, Value) anyerror!bool, depth: u32) anyerror!void {
    if (!value.isObject() or value.isDate()) return (try engine.toJsonAt(arena, value, depth)).write(arena, writer);
    if (depth == max_depth) return error.TooDeep;
    if (try special(engine, writer, value)) return;
    const text = try engine.checked(c.pz_json_text(engine.context, value.raw));
    defer engine.free(text);
    if (!text.isUndefined()) {
        var len: usize = 0;
        const bytes = c.JS_ToCStringLen(engine.context, &len, text.raw) orelse return engine.takeException();
        defer c.JS_FreeCString(engine.context, bytes);
        return writer.writeAll(bytes[0..len]);
    }
    if (engine.isFunction(value)) return writer.writeAll("null");
    if (value.isArray()) {
        const len = try engine.length(value);
        // A sparse array can claim any length.
        if (len > 1 << 22) return error.TooLarge;
        try writer.writeByte('[');
        for (0..len) |i| {
            const item = try engine.getIndex(value, @intCast(i)); // i < len, which is a u32
            defer engine.free(item);
            if (i > 0) try writer.writeByte(',');
            try engine.writeJsonAt(arena, writer, item, special, depth + 1);
        }
        return writer.writeByte(']');
    }
    const to_json = try engine.getAtom(value, try engine.atom("toJSON"));
    defer engine.free(to_json);
    if (engine.isFunction(to_json)) {
        const plain = try engine.call(to_json, value, &.{});
        defer engine.free(plain);
        return engine.writeJsonAt(arena, writer, plain, special, depth + 1);
    }
    var table: [*c]c.JSPropertyEnum = null;
    var count: u32 = 0;
    try engine.check(c.JS_GetOwnPropertyNames(engine.context, &table, &count, value.raw, c.JS_GPN_STRING_MASK | c.JS_GPN_ENUM_ONLY));
    defer c.JS_FreePropertyEnum(engine.context, table, count);
    var first = true;
    try writer.writeByte('{');
    for (0..count) |i| {
        const item = try engine.getAtom(value, table[i].atom);
        defer engine.free(item);
        if (item.isUndefined() or engine.isFunction(item)) continue;
        var len: usize = 0;
        const name = c.JS_AtomToCStringLen(engine.context, &len, table[i].atom) orelse return engine.takeException();
        defer c.JS_FreeCString(engine.context, name);
        if (!first) try writer.writeByte(',');
        first = false;
        try json.writeString(writer, name[0..len]);
        try writer.writeByte(':');
        try engine.writeJsonAt(arena, writer, item, special, depth + 1);
    }
    try writer.writeByte('}');
}

/// The time of a Date, or null for an invalid one.
pub fn dateTime(engine: *Engine, value: Value) anyerror!?DateTime {
    const ms = try engine.toFloat(value);
    if (std.math.isNan(ms)) return null;
    return .{ .ns = @as(i128, std.math.lossyCast(i64, ms)) * std.time.ns_per_ms };
}

fn dateJson(engine: *Engine, arena: Allocator, value: Value) anyerror!json.Value {
    const time = try engine.dateTime(value) orelse return .null;
    var buffer: [48]u8 = undefined;
    const text = time.string(&buffer);
    if (text.len == 0) return .{ .string = "0001-01-01T00:00:00Z" };
    // "2006-01-02 15:04:05.000Z" to RFC 3339 with the zeros of the fraction cut, as Go writes a time.
    const space = std.mem.findScalar(u8, text, ' ') orelse return error.InvalidDate;
    const fraction = std.mem.trimEnd(u8, text[text.len - 4 .. text.len - 1], "0");
    const seconds = text[space + 1 .. text.len - 5];
    return .{ .string = try arena.print("{s}T{s}{s}{s}Z", .{ text[0..space], seconds, if (fraction.len > 0) "." else "", fraction }) };
}

pub fn fromJson(engine: *Engine, value: json.Value) anyerror!Value {
    return engine.fromJsonAt(value, 0);
}

fn fromJsonAt(engine: *Engine, value: json.Value, depth: u32) anyerror!Value {
    switch (value) {
        .null => return .nil,
        .bool => |x| return .boolean(x),
        .integer => |x| return .integer(x),
        .float => |x| return .number(x),
        .string => |x| return engine.newString(x),
        .array => |items| {
            if (depth == max_depth) return error.TooDeep;
            const result = try engine.newArray();
            errdefer engine.free(result);
            for (items, 0..) |item, i| {
                const index = std.math.cast(u32, i) orelse return error.TooLarge;
                try engine.setIndex(result, index, try engine.fromJsonAt(item, depth + 1));
            }
            return result;
        },
        .object => |map| {
            if (depth == max_depth) return error.TooDeep;
            const result = try engine.newObject();
            errdefer engine.free(result);
            for (map.keys(), map.values()) |key, item| {
                try engine.define(result, key, try engine.fromJsonAt(item, depth + 1), c.JS_PROP_C_W_E);
            }
            return result;
        },
    }
}

// Classes and functions.

pub fn defineClass(engine: *Engine, comptime T: type, name: [:0]const u8) anyerror!Class(T) {
    var id: c.JSClassID = 0;
    _ = c.JS_NewClassID(engine.runtime, &id);
    const definition: c.JSClassDef = .{ .class_name = name.ptr, .finalizer = finalize, .gc_mark = null, .call = null, .exotic = null };
    if (c.JS_NewClass(engine.runtime, id, &definition) < 0) return engine.outOfMemory();
    const prototype = try engine.newObject();
    c.JS_SetClassProto(engine.context, id, prototype.raw);
    return .{ .id = id };
}

/// The prototype of a class, where its methods are.
pub fn classPrototype(engine: *Engine, class: anytype) Value {
    return .{ .raw = c.JS_GetClassProto(engine.context, class.id) };
}

/// An object of `class` for `target`, which must live until `leave`.
pub fn wrap(engine: *Engine, class: anytype, target: *@TypeOf(class).Target) anyerror!Value {
    const cell = try engine.takeCell();
    errdefer engine.gpa.destroy(cell);
    const object = try engine.checked(c.JS_NewObjectClass(engine.context, @intCast(class.id))); // ids are small
    cell.* = .{ .engine = engine, .target = target, .level = engine.level, .next = engine.cells };
    if (engine.cells) |first| first.previous = cell;
    engine.cells = cell;
    _ = c.JS_SetOpaque(object.raw, cell);
    return object;
}

/// The loader defers engine.leave before its arena ends. Handler runners
/// defer lease.release (engine.leave), or unnest for nested calls, before
/// returning to the event arena owner. Those defers also run on exceptions.
/// Each detaches the cell after release, so later finalization is harmless.
pub fn wrapResource(engine: *Engine, class: anytype, target: *@TypeOf(class).Target) !Value {
    const T = @TypeOf(class).Target;
    const Cleanup = struct {
        fn run(ptr: *anyopaque) void {
            const resource: *T = @ptrCast(@alignCast(ptr)); // wrap stored this class's target
            resource.release();
        }
    };
    const value = try engine.wrap(class, target);
    if (engine.cells) |cell| cell.cleanup = Cleanup.run;
    return value;
}

/// An object of `class` without a target: while it lives the engine keeps the layout of the class's objects, which it
/// otherwise builds again whenever there was none for a moment.
pub fn sample(engine: *Engine, class: anytype) anyerror!Value {
    return engine.checked(c.JS_NewObjectClass(engine.context, @intCast(class.id))); // ids are small
}

/// Like `wrap`, for a target that `aim` sets. The object belongs to no call.
pub fn wrapAimed(engine: *Engine, class: anytype) anyerror!Value {
    const cell = try engine.takeCell();
    errdefer engine.gpa.destroy(cell);
    const object = try engine.sample(class);
    cell.* = .{ .engine = engine, .target = null, .permanent = true };
    _ = c.JS_SetOpaque(object.raw, cell);
    return object;
}

/// What an object of `wrapAimed` stands for from now on; null cuts it off, as the end of a call does.
pub fn aim(class: anytype, object: Value, target: ?*@TypeOf(class).Target) void {
    if (cellOf(c.JS_GetOpaque(object.raw, class.id))) |cell| cell.target = target;
}

/// Whether the caller alone has `event`, and `record` besides the property of `event`, and both are as the samples.
pub fn reusable(event: Value, event_sample: Value, record: Value, record_sample: Value) bool {
    return c.pz_is_reusable(event.raw, event_sample.raw, record.raw, record_sample.raw);
}

/// Like `wrap`, for a target that lives as long as the engine.
pub fn wrapPermanent(engine: *Engine, class: anytype, target: *@TypeOf(class).Target) anyerror!Value {
    const object = try engine.wrap(class, target);
    const cell = engine.cells.?; // `wrap` has just put it first
    engine.unlink(cell);
    cell.permanent = true;
    return object;
}

fn takeCell(engine: *Engine) Allocator.Error!*Cell {
    const cell = engine.spare orelse return engine.gpa.create(Cell);
    engine.spare = cell.next;
    engine.spare_count -= 1;
    return cell;
}

fn unlink(engine: *Engine, cell: *Cell) void {
    if (cell.next) |next| next.previous = cell.previous;
    if (cell.previous) |previous| previous.next = cell.next else engine.cells = cell.next;
    cell.previous = null;
    cell.next = null;
}

/// The target of a lent object, or null if it is of another class. An object of an ended call is an error.
pub fn unwrap(engine: *Engine, class: anytype, value: Value) error{Thrown}!?*@TypeOf(class).Target {
    const cell = cellOf(c.JS_GetOpaque(value.raw, class.id)) orelse return null;
    return try engine.targetOf(@TypeOf(class).Target, cell);
}

fn targetOf(engine: *Engine, comptime T: type, cell: *Cell) error{Thrown}!*T {
    if (cell.target) |target| return @ptrCast(@alignCast(target)); // set by `wrap` of the class of `T`
    _ = c.JS_ThrowTypeError(engine.context, "the object belongs to a hook call that has ended");
    return error.Thrown;
}

fn cellOf(opaque_pointer: ?*anyopaque) ?*Cell {
    return @ptrCast(@alignCast(opaque_pointer orelse return null));
}

fn finalize(_: ?*c.JSRuntime, value: c.JSValue) callconv(.c) void {
    var id: c.JSClassID = 0;
    const cell = cellOf(c.JS_GetAnyOpaque(value, &id)) orelse return;
    const engine = cell.engine;
    if (cell.target != null and !cell.permanent) engine.unlink(cell);
    cell.release();
    if (engine.spare_count == max_spare) return engine.gpa.destroy(cell);
    cell.next = engine.spare;
    engine.spare = cell;
    engine.spare_count += 1;
}

/// A function for scripts from `func`, whose first parameter is `*Call`. The others are converted from the
/// arguments: bool, integers, floats, []const u8 (lent until it returns), an optional of these, `Value` (lent),
/// and a last []const Value for the rest. null and undefined give the zero value, as in Go. It returns, or
/// fails with: void, bool, a number, text, an optional, a `json.Value`, a slice of texts or a `Value` that it owns.
pub fn function(engine: *Engine, comptime name: [:0]const u8, comptime func: anytype) anyerror!Value {
    const Bound = Trampoline(void, func);
    return engine.checked(c.JS_NewCFunction2(engine.context, Bound.plain, name.ptr, Bound.arity, c.JS_CFUNC_generic, 0));
}

pub fn setFunction(engine: *Engine, object: Value, comptime name: [:0]const u8, comptime func: anytype) anyerror!void {
    try engine.define(object, name, try engine.function(name, func), c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE | c.JS_PROP_ENUMERABLE);
}

/// A function that scripts call with `new`; what it returns is the new object.
pub fn setConstructor(engine: *Engine, object: Value, comptime name: [:0]const u8, comptime func: anytype) anyerror!void {
    const value = try engine.function(name, func);
    _ = c.JS_SetConstructorBit(engine.context, value.raw, true);
    try engine.define(object, name, value, c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE);
}

/// A property of `class`, read by `getter` and, unless it is null, written by `setter`.
pub fn property(engine: *Engine, class: anytype, comptime name: [:0]const u8, comptime getter: anytype, comptime setter: anytype) anyerror!void {
    const prototype = engine.classPrototype(class);
    defer engine.free(prototype);
    const get_value = try engine.bound(class, name, getter);
    errdefer engine.free(get_value);
    const set_value: Value = if (@TypeOf(setter) == @TypeOf(null)) .undef else try engine.bound(class, name, setter);
    const a = try engine.atom(name);
    // Takes both functions, also when it fails.
    try engine.check(c.JS_DefinePropertyGetSet(engine.context, prototype.raw, a, get_value.raw, set_value.raw, c.JS_PROP_CONFIGURABLE | c.JS_PROP_ENUMERABLE));
}

/// A method of `class`: like `function`, with the target before the `*Call`.
pub fn method(engine: *Engine, class: anytype, comptime name: [:0]const u8, comptime func: anytype) anyerror!void {
    const prototype = engine.classPrototype(class);
    defer engine.free(prototype);
    try engine.define(prototype, name, try engine.bound(class, name, func), c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE);
}

fn bound(engine: *Engine, class: anytype, comptime name: [:0]const u8, comptime func: anytype) anyerror!Value {
    const Bound = Trampoline(@TypeOf(class).Target, func);
    const magic = std.math.cast(c_int, class.id) orelse return error.TooLarge;
    // The type of C's union of function pointers; QuickJS calls it with `magic`.
    const pointer: *const c.JSCFunction = @ptrCast(&Bound.withTarget);
    return engine.checked(c.JS_NewCFunction2(engine.context, pointer, name.ptr, Bound.arity, c.JS_CFUNC_generic_magic, magic));
}

fn engineOfContext(context: ?*c.JSContext) *Engine {
    return engineOf(c.JS_GetContextOpaque(context)); // `init` sets it
}

fn Trampoline(comptime Target: type, comptime func: anytype) type {
    const params = @typeInfo(@TypeOf(func)).@"fn".param_types;
    const first = if (Target == void) 1 else 2;
    return struct {
        const arity = blk: {
            var n: c_int = 0;
            for (params[first..]) |p| {
                if (p.? != []const Value) n += 1;
            }
            break :blk n;
        };

        fn plain(context: ?*c.JSContext, this: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
            const engine = engineOfContext(context);
            return run(engine, {}, .{ .raw = this }, arguments(argc, argv)).raw;
        }

        fn withTarget(context: ?*c.JSContext, this: c.JSValue, argc: c_int, argv: [*c]c.JSValue, magic: c_int) callconv(.c) c.JSValue {
            const engine = engineOfContext(context);
            const id: c.JSClassID = @intCast(magic); // `method` cast it from a class id
            const cell = cellOf(c.JS_GetOpaque2(context, this, id)) orelse return Value.exception.raw;
            const target = engine.targetOf(Target, cell) catch return Value.exception.raw;
            return run(engine, target, .{ .raw = this }, arguments(argc, argv)).raw;
        }

        fn arguments(argc: c_int, argv: [*c]c.JSValue) []const Value {
            const count = std.math.cast(usize, argc) orelse 0;
            if (count == 0) return &.{};
            const values: [*]const Value = @ptrCast(argv);
            return values[0..count];
        }

        fn run(engine: *Engine, target: if (Target == void) void else *Target, this: Value, args: []const Value) Value {
            var arena: std.heap.ArenaAllocator = .init(engine.gpa);
            defer arena.deinit();
            var self: Call = .{ .engine = engine, .arena = arena.allocator(), .this = this, .args = args };
            return invoke(engine, target, &self) catch |err| engine.throwError(err);
        }

        fn invoke(engine: *Engine, target: if (Target == void) void else *Target, self: *Call) anyerror!Value {
            var tuple: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
            if (Target != void) tuple[0] = target;
            tuple[first - 1] = self;
            // Texts that the arguments borrow from the engine.
            var texts: [params.len]?Bytes = @splat(null);
            defer for (texts) |text| if (text) |t| engine.freeText(t);
            inline for (params[first..], first.., 0..) |p, i, index| {
                if (p.? == []const Value) {
                    tuple[i] = self.args[@min(index, self.args.len)..];
                } else tuple[i] = try engine.argument(p.?, self.arg(index), &texts[i]);
            }
            const result = @call(.auto, func, tuple);
            if (@typeInfo(@TypeOf(result)) == .error_union) return engine.toValue(try result);
            return engine.toValue(result);
        }
    };
}

fn argument(engine: *Engine, comptime T: type, value: Value, text: *?Bytes) anyerror!T {
    if (T == Value) return value;
    switch (@typeInfo(T)) {
        .optional => |info| return if (value.isNil()) null else try engine.argument(info.child, value, text),
        .bool => return !value.isNil() and try engine.toBool(value),
        .int => return if (value.isNil()) 0 else std.math.lossyCast(T, try engine.toInt(value)),
        .float => return if (value.isNil()) 0 else @floatCast(try engine.toFloat(value)),
        .pointer => {
            comptime std.debug.assert(T == Bytes);
            if (value.isNil()) return "";
            text.* = try engine.borrowText(value);
            return text.*.?; // just set
        },
        else => @compileError("no conversion to " ++ @typeName(T)),
    }
}

/// Takes a `Value`.
fn toValue(engine: *Engine, value: anytype) anyerror!Value {
    const T = @TypeOf(value);
    if (T == Value) return value;
    if (T == json.Value) return engine.fromJson(value);
    switch (@typeInfo(T)) {
        .void => return .undef,
        .bool => return .boolean(value),
        .int => return if (std.math.cast(i64, value)) |x| .integer(x) else .number(@floatFromInt(value)),
        .float => return .number(value),
        .optional => return if (value) |inner| engine.toValue(inner) else .nil,
        .null => return .nil,
        .pointer => |info| {
            if (info.size == .slice and info.child == u8) return engine.newString(value);
            if (info.size == .one) return engine.newString(value); // a string literal
            comptime std.debug.assert(info.child == Bytes);
            const array = try engine.newArray();
            errdefer engine.free(array);
            for (value, 0..) |item, i| {
                const index = std.math.cast(u32, i) orelse return error.TooLarge;
                try engine.setIndex(array, index, try engine.newString(item));
            }
            return array;
        },
        else => @compileError("no conversion from " ++ @typeName(T)),
    }
}

const testing = std.testing;

/// Frees the engine at the end, which stops the program if a value leaked.
fn testEngine(options: Options) !*Engine {
    const engine = try Engine.init(testing.allocator, options);
    engine.enter(engine.options.stack_size);
    return engine;
}

fn evalText(engine: *Engine, arena: Allocator, source: Bytes) !Bytes {
    const value = try engine.eval(source, "test.js");
    defer engine.free(value);
    return engine.string(arena, value);
}

test "values, calls and JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = try testEngine(.{});
    defer engine.deinit();
    try testing.expectEqualStrings("3 é", try evalText(engine, a, "(1+2) + ' é'"));

    const add = try engine.compileFunction("(x, y) => x + y", "add.js");
    defer engine.free(add);
    for (0..3) |_| {
        const sum = try engine.call(add, .undef, &.{ .integer(2), .integer(1 << 40) });
        defer engine.free(sum);
        try testing.expectEqual(@as(i64, (1 << 40) + 2), try engine.toInt(sum));
    }
    try testing.expectError(error.NotAFunction, engine.compileFunction("1", "one.js"));

    const source = "{\"a\":[1,2.5,null,true,\"x\"],\"__proto__\":{\"b\":{}},\"c\":-1}";
    const parsed = try json.parse(a, source, .{});
    const value = try engine.fromJson(parsed);
    defer engine.free(value);
    var out: std.Io.Writer.Allocating = .init(a);
    try (try engine.toJson(a, value)).write(a, &out.writer);
    try testing.expectEqualStrings(source, out.written());

    const mixed = try engine.eval("({d: new Date(1700000000120), u: undefined, f() {}, n: [undefined, () => 1], t: {toJSON: () => 'T'}})", "test.js");
    defer engine.free(mixed);
    var second: std.Io.Writer.Allocating = .init(a);
    try (try engine.toJson(a, mixed)).write(a, &second.writer);
    try testing.expectEqualStrings("{\"d\":\"2023-11-14T22:13:20.12Z\",\"n\":[null,null],\"t\":\"T\"}", second.written());

    const cycle = try engine.eval("var o = {}; o.o = o; o", "test.js");
    defer engine.free(cycle);
    try testing.expectError(error.TooDeep, engine.toJson(a, cycle));
}

const Host = struct {
    fn join(call_: *Call, separator: Bytes, times: ?u8, rest: []const Value) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..times orelse 1) |_| {
            for (rest) |value| {
                try out.appendSlice(call_.arena, try call_.engine.string(call_.arena, value));
                try out.appendSlice(call_.arena, separator);
            }
        }
        return out.items;
    }
    fn fail(_: *Call) !void {
        return error.RecordNotFound;
    }
    fn apply(call_: *Call, callee: Value) !Value {
        return call_.engine.call(callee, .undef, &.{});
    }
    fn describe(err: anyerror) ?Bytes {
        return if (err == error.RecordNotFound) "sql: no rows in result set" else null;
    }
};

fn setGlobal(engine: *Engine, comptime name: [:0]const u8, comptime func: anytype) !void {
    const object = engine.global();
    defer engine.free(object);
    try engine.setFunction(object, name, func);
}

test "Zig functions and errors in both directions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = try testEngine(.{ .error_text = Host.describe });
    defer engine.deinit();
    try setGlobal(engine, "join", Host.join);
    try setGlobal(engine, "fail", Host.fail);
    try setGlobal(engine, "apply", Host.apply);

    try testing.expectEqualStrings("a-b-a-b-", try evalText(engine, a, "join('-', 2, 'a', 'b')"));
    try testing.expectEqualStrings("", try evalText(engine, a, "join()"));
    try testing.expectEqualStrings("GoError: sql: no rows in result set", try evalText(engine, a, "try { fail() } catch (e) { String(e) }"));
    // Not caught, it is the Zig error again, also through a script that Zig calls.
    try testing.expectError(error.RecordNotFound, engine.eval("fail()", "test.js"));
    try testing.expectError(error.RecordNotFound, engine.eval("apply(() => fail())", "test.js"));

    try testing.expectError(error.Script, engine.eval("function f() {\n  throw new Error('boom') }\nf()", "hooks.js"));
    try testing.expectEqualStrings("Error: boom", engine.thrown.message);
    try testing.expect(std.mem.find(u8, engine.thrown.stack, "at f (hooks.js:2:") != null);

    // The thrown value keeps its properties on the way through Zig.
    try testing.expectError(error.Script, engine.eval("apply(() => { throw {status: 418, message: 'tea'} })", "test.js"));
    const status = try engine.get(engine.thrown.value, "status");
    defer engine.free(status);
    try testing.expectEqual(@as(i64, 418), try engine.toInt(status));

    try testing.expectError(error.Script, engine.eval("(", "test.js"));
    try testing.expect(std.mem.startsWith(u8, engine.thrown.message, "SyntaxError"));

    const promised = try engine.eval("(async () => { await 1; fail() })()", "test.js");
    defer engine.free(promised);
    try testing.expectError(error.RecordNotFound, engine.rejection(promised));
}

const Item = struct {
    name: Bytes,
    count: i64 = 0,

    fn bump(item: *Item, _: *Call, by: i64) i64 {
        item.count += by;
        return item.count;
    }
    fn getName(item: *Item, _: *Call) Bytes {
        return item.name;
    }
};

test "an object of an ended call throws" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = try testEngine(.{});
    defer engine.deinit();
    const class = try engine.defineClass(Item, "Item");
    try engine.method(class, "bump", Item.bump);
    try engine.method(class, "name", Item.getName);

    var item: Item = .{ .name = "one" };
    const keep = try engine.compileFunction("(i) => { globalThis.kept = i; return i.name() + i.bump(2) + i.bump(3) }", "test.js");
    defer engine.free(keep);
    {
        const object = try engine.wrap(class, &item);
        defer engine.free(object);
        try testing.expectEqual(&item, (try engine.unwrap(class, object)).?);
        try testing.expectEqual(null, try engine.unwrap(class, .integer(1)));
        const text = try engine.call(keep, .undef, &.{object});
        defer engine.free(text);
        try testing.expectEqualStrings("one25", try engine.string(a, text));
    }
    // Wrappers that the script drops are unlinked while the call lasts, in any order.
    for (0..3) |_| engine.free(try engine.wrap(class, &item));
    engine.leave();
    engine.enter(engine.options.stack_size);
    try testing.expectError(error.Script, engine.eval("kept.bump(1)", "test.js"));
    try testing.expect(std.mem.find(u8, engine.thrown.message, "has ended") != null);
    try testing.expectError(error.Script, engine.eval("kept.bump.call({}, 1)", "test.js"));
    try testing.expectEqual(@as(i64, 5), item.count);
}

test "endless recursion and endless loops give errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const engine = try testEngine(.{ .memory_limit = 16 << 20 });
    defer engine.deinit();
    try setGlobal(engine, "apply", Host.apply);

    try testing.expectError(error.Script, engine.eval("function f() { return f() + 1 } f()", "test.js"));
    try testing.expectEqualStrings("RangeError: Maximum call stack size exceeded", engine.thrown.message);
    try testing.expectError(error.Script, engine.eval("function g() { return apply(g) } g()", "test.js"));

    var stop: std.atomic.Value(bool) = .init(true);
    engine.interrupt = &stop;
    // It can not be caught, also not in a function that Zig called.
    try testing.expectError(error.Interrupted, engine.eval("try { while (true) {} } catch (e) {}", "test.js"));
    try testing.expectError(error.Interrupted, engine.eval("try { apply(() => { while (true) {} }) } catch (e) {} 1", "test.js"));
    stop.store(false, .monotonic);

    try testing.expectError(error.OutOfMemory, engine.eval("(() => { const all = []; while (true) all.push('x'.repeat(1000) + all.length) })()", "test.js"));
    try testing.expect(engine.broken);
    try testing.expect(engine.allocated <= 16 << 20);
    try testing.expectEqualStrings("2", try evalText(engine, a, "1 + 1"));
}

fn lifeOfAnEngine(gpa: Allocator) !void {
    const engine = try Engine.init(gpa, .{});
    defer engine.deinit();
    engine.enter(engine.options.stack_size);
    const class = try engine.defineClass(Item, "Item");
    try engine.method(class, "bump", Item.bump);
    var item: Item = .{ .name = "one" };
    const object = try engine.wrap(class, &item);
    defer engine.free(object);
    // Nothing is compiled: QuickJS itself can crash when memory ends just then (docs/LIBRARIES.md).
    const callee = try engine.get(object, "bump");
    defer engine.free(callee);
    const value = try engine.call(callee, object, &.{.integer(1)});
    engine.free(value);
}

test "an engine frees everything when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, lifeOfAnEngine, .{});
}

const Fiber = struct {
    moved: std.atomic.Value(u32) = .init(0),

    fn wait(call_: *Call) !void {
        const shared: *Fiber = @ptrCast(@alignCast(call_.engine.user.?)); // set by `run`
        const before = std.Thread.getCurrentId();
        try zio.yield();
        if (std.Thread.getCurrentId() != before) _ = shared.moved.fetchAdd(1, .monotonic);
    }

    fn run(shared: *Fiber, seed: i64) anyerror!void {
        const engine = try testEngine(.{});
        defer engine.deinit();
        engine.user = shared;
        try setGlobal(engine, "wait", wait);
        const sum = try engine.compileFunction("(n) => { let kept = {n}; for (let i = 0; i < 20; i++) { wait(); kept.n += 1 } return kept.n }", "test.js");
        defer engine.free(sum);
        const value = try engine.call(sum, .undef, &.{.integer(seed)});
        defer engine.free(value);
        try testing.expectEqual(seed + 20, try engine.toInt(value));
        // The stack limit holds on the stack of a fiber.
        try testing.expectError(error.Script, engine.eval("function f() { wait(); return f() } f()", "test.js"));
        try testing.expectEqualStrings("RangeError: Maximum call stack size exceeded", engine.thrown.message);
    }
};

test "a script that waits continues on another thread" {
    const runtime = try zio.Runtime.init(testing.allocator, .{ .executors = .exact(4) });
    defer runtime.deinit();
    const loop = runtime.io();
    var shared: Fiber = .{};
    var tasks: [16]std.Io.Future(anyerror!void) = undefined;
    for (&tasks, 0..) |*task, i| task.* = try loop.concurrent(Fiber.run, .{ &shared, @as(i64, @intCast(i)) });
    for (&tasks) |*task| try task.await(loop);
}

test "the faster string methods answer as those of the language" {
    const engine = try testEngine(.{});
    defer engine.deinit();
    const result = try engine.eval(
        \\(() => {
        \\  const wrong = [];
        \\  const check = (name, got, expected) => { if (JSON.stringify(got) !== JSON.stringify(expected)) wrong.push(name + ": " + JSON.stringify(got)) };
        \\  const all = Array.from({ length: 128 }, (_, i) => String.fromCharCode(i)).join("");
        \\  const lower = Array.from(all, (c) => c >= "A" && c <= "Z" ? String.fromCharCode(c.charCodeAt(0) + 32) : c).join("");
        \\  const upper = Array.from(all, (c) => c >= "a" && c <= "z" ? String.fromCharCode(c.charCodeAt(0) - 32) : c).join("");
        \\  check("lower", all.toLowerCase(), lower);
        \\  check("upper", all.toUpperCase(), upper);
        \\  check("empty", ["".toLowerCase(), "".toUpperCase(), "".split(","), "".split("")], ["", "", [""], []]);
        \\  check("other letters", ["Straße É".toUpperCase(), "ÀΣ ΑΣ".toLowerCase(), "\xff".toUpperCase()], ["STRASSE É", "àς ας", "\u0178"]);
        \\  check("split", ["a,b,,c,".split(","), ",".split(","), "abc".split(", "), "a--b---c".split("--"), "aaa".split("aa")], [["a", "b", "", "c", ""], ["", ""], ["abc"], ["a", "b", "-c"], ["", "a"]]);
        \\  check("other splits", ["abc".split(""), "a,b,c".split(",", 2), "abc".split(), "a1b2".split(/\d/), "é,ü€,x".split(","), "é,x".split("€"), "1null2".split(null)], [["a", "b", "c"], ["a", "b"], ["abc"], ["a", "b", ""], ["é", "ü€", "x"], ["é,x"], ["1", "2"]]);
        \\  check("this", [String.prototype.split.call(1213, "2"), String.prototype.toUpperCase.call(true), ("ab" + "c".repeat(9000)).toUpperCase().length], [["1", "13"], "TRUE", 9002]);
        \\  check("names", [String.prototype.split.name, String.prototype.split.length, String.prototype.toLowerCase.name, String.prototype.toLowerCase.length, Object.keys(String.prototype)], ["split", 2, "toLowerCase", 0, []]);
        \\  return wrong.join("\\n");
        \\})()
    , "test.js");
    defer engine.free(result);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("", (try engine.toJson(arena.allocator(), result)).string);
}

test "the faster JSON answers as QuickJS" {
    const engine = try testEngine(.{});
    defer engine.deinit();
    // With a space of "" or a function, QuickJS does the work itself.
    const result = try engine.eval(
        \\(() => {
        \\  const wrong = [];
        \\  const attempt = (f) => { try { return f() } catch (e) { return "throws " + e } };
        \\  const written = (name, value) => {
        \\    const got = attempt(() => JSON.stringify(value)), expected = attempt(() => JSON.stringify(value, null, ""));
        \\    if (got !== expected) wrong.push(name + ": " + got + " instead of " + expected);
        \\    return got;
        \\  };
        \\  const read = (text) => {
        \\    const got = attempt(() => JSON.stringify(JSON.parse(text), null, "")), expected = attempt(() => JSON.stringify(JSON.parse(text, (k, v) => v), null, ""));
        \\    if (got !== expected) wrong.push(text + ": " + got + " instead of " + expected);
        \\  };
        \\  const all = Array.from({ length: 256 }, (_, i) => String.fromCharCode(i)).join("");
        \\  const loop = { a: [1] }; loop.a.push(loop);
        \\  let deep = []; for (let i = 0; i < 400; i++) deep = [deep, { deep: i }];
        \\  class Point { constructor() { this.x = 1 } get y() { return 2 } }
        \\  const holes = [1, , 3]; const long = [1]; long.length = 3; const named = [1]; named.extra = 2;
        \\  const hidden = Object.defineProperty({ a: 1 }, "b", { value: 2 }); const removed = { a: 1, b: 2, c: 3 }; delete removed.b;
        \\  const values = { all, wide: ["€", "x\ud800", "é"], rope: "ab".repeat(9000) + 7, numbers: [0, -0, 1.5, -7, 1e21, 1e-7, 123456789012345680000, 5e-324, 2 ** 53, -(2 ** 31), 2 ** 31, NaN, Infinity, 0.1 + 0.2],
        \\    none: [undefined, null, () => 1, Symbol("s")], members: { u: undefined, f() {}, [Symbol("s")]: 1, "": 2, 'q"\\': 3, "€": 4 }, order: { b: 1, 2: 2, a: 3, 1: 4, "01": 5, 4294967294: 6, 4294967295: 7 },
        \\    date: new Date(0), point: new Point(), bare: Object.assign(Object.create(null), { a: 1 }), child: Object.create({ a: 1 }), getter: { get a() { return 5 } }, own: { a: { toJSON() { return 9 } } }, boxed: [Object(1), Object("s"), Object(true)],
        \\    map: new Map([[1, 2]]), bytes: new Uint8Array(3), big: [1n], holes, long, named, hidden, removed, loop, deep, proxy: new Proxy({ a: 1 }, {}), raw: JSON.rawJSON("1e3") };
        \\  for (const name in values) { written(name, values[name]); written(name + " in a list", [values[name], values[name]]) }
        \\  for (const text of ["", " ", "1", " [ ] ", "{ }", "[1,]", "[,]", "{,}", '{"a":1,}', '{"a" 1}', "{a:1}", "[1 2]", "[1", '{"a":1', '{"a', '"a', '"\\', '"\\u12', '"\\u12g4"', '"\\x"', '"\t"', "nul", "nulls", "truee", "[true,false,null]", "tru",
        \\    "01", "-", "-0", "+1", "1.", ".5", "1.5", "1e", "1e5", "1E+2", "-1.25e-3", "0x10", "1e400", "123456789012345678901234567890", "9007199254740993", "0.1", "0.30000000000000004", "2147483648", "-2147483648", "3.0", "1".repeat(80), "0." + "3".repeat(90), "5e-324", "1.7976931348623157e308",
        \\    '"\\u0041\\u00e9\\u20ac\\ud83d\\ude00\\ud800\\n\\/\\"\\\\\\b\\f\\r\\t"', '"é"', '"€"', '{"a":1,"a":2}', '{"a":1,"b":2,"a":3}', '{"__proto__":{"x":1},"b":2}', '{"2":1,"1":2,"a":3}', '{"a\\"b":1}', '[{"a\\\\b":1},{"a\\b":2}]', '[{"a\\u0062":1},{"ab":2}]',
        \\    '[{"a":1,"b":2},{"a":3,"b":4},{"a":5},{"a":6,"b":7,"c":8},{"b":1,"a":2},{},{"a":1,"b":2},{"a":1,"b":2,"b":3},{"ab":1,"b":2}]', '[{"é":1},{"é":2}]', '[{"":1},{"":2}]', '{"a":{"a":{"a":1}},"b":[{"a":1},[{"a":2}]]}', "[1]x", "\u00a01", "1\u0000", "[".repeat(5000), "[".repeat(300) + "]".repeat(300)]) read(text);
        \\  for (const other of [undefined, null, 12, true, {}, ["[1]"], { toString: () => "[2]" }]) read(other);
        \\  let seed = 7; const random = (n) => (seed = (seed * 1103515245 + 12345) % 2147483648) % n;
        \\  const names = ["id", "title", "b", "long name with spaces in it, more than 32", "é", "x\"y", "7", "__proto__", "toJson"];
        \\  const make = (depth) => { const kind = random(depth > 4 ? 5 : 8);
        \\    if (kind === 0) return null; if (kind === 1) return random(2) === 0; if (kind === 2) return random(100000) - 50000; if (kind === 3) return random(1000000) / (random(999) + 1);
        \\    if (kind === 4) return all.substring(random(256), random(256)) + (random(20) ? "" : "€");
        \\    if (kind === 5) return Array.from({ length: random(6) }, () => make(depth + 1));
        \\    const o = {}; for (let i = random(6); i > 0; i--) Object.defineProperty(o, names[random(kind === 6 ? 3 : 9)], { value: make(depth + 1), writable: true, enumerable: true, configurable: true }); return o };
        \\  for (let i = 0; i < 3000; i++) { const text = written("random " + i, make(0)); read(text); read(JSON.stringify(make(3), null, 1)); if (text.length > 1) { const at = random(text.length); read(text.slice(0, at) + '"{}[],:0e'[random(9)] + text.slice(at + random(2))) } }
        \\  const parsed = JSON.parse('[{"a":1},{"a":2}]'); parsed[0].b = 3; delete parsed[1].a; parsed[1].c = 4; parsed.push(5);
        \\  if (JSON.stringify(parsed, null, "") !== '[{"a":1,"b":3},{"c":4},5]') wrong.push("changed later");
        \\  Object.prototype.toJSON = function () { return "all" }; written("Object.prototype.toJSON", [{ a: 1 }]); delete Object.prototype.toJSON;
        \\  Array.prototype.toJSON = function () { return "list" }; written("Array.prototype.toJSON", { a: [1] }); delete Array.prototype.toJSON;
        \\  if ([JSON.parse.name, JSON.parse.length, JSON.stringify.name, JSON.stringify.length, Object.keys(JSON).length].join() !== "parse,2,stringify,3,0") wrong.push("names");
        \\  return wrong.slice(0, 10).join("\\n");
        \\})()
    , "test.js");
    defer engine.free(result);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("", (try engine.toJson(arena.allocator(), result)).string);
}

test "an answer has the same bytes with and without the tree" {
    const engine = try testEngine(.{});
    defer engine.deinit();
    const values = try engine.eval(
        \\(() => {
        \\  let seed = 11; const random = (n) => (seed = (seed * 1103515245 + 12345) % 2147483648) % n;
        \\  const all = Array.from({ length: 256 }, (_, i) => String.fromCharCode(i)).join("") + "€😀\ud800<>&\u2028";
        \\  class Point { constructor() { this.x = 1 } get y() { return 2 } }
        \\  const odd = [0, -0, 1.5, -7, 1e20, 1e21, 1e-6, 1e-7, 123456789012345680000, 5e-324, 1.7976931348623157e308, 2 ** 53, 2 ** 53 + 2, -(2 ** 31), 2 ** 31, NaN, Infinity, 0.1 + 0.2, undefined, null, true, "", all, () => 1,
        \\    new Date(0), new Date(1700000000120), new Date(NaN), new Point(), Object.assign(Object.create(null), { a: 1 }), { get a() { return 5 } }, { toJSON() { return { b: [1, -0] } } }, [1, , 3], { 2: 1, 1: 2, "01": 3, a: 4 },
        \\    { u: undefined, f() {}, "": 1, 'q"\\': 2, "€": 3 }, new Map([[1, 2]]), Object(1), Object("s"), "ab".repeat(9000) + 7];
        \\  let deep = []; for (let i = 0; i < 400; i++) deep = [deep];
        \\  const make = (depth) => { const kind = random(depth > 4 ? 4 : 8);
        \\    if (kind === 0) return odd[random(random(3) ? 5 : odd.length)]; if (kind === 1) return random(100000) - 50000; if (kind === 2) return random(1000000) / (random(999) + 1);
        \\    if (kind === 3) return all.substring(random(260), random(260)); if (kind < 6) return Array.from({ length: random(6) }, () => make(depth + 1));
        \\    const o = {}; for (let i = random(6); i > 0; i--) o[["id", "title", "é", "7", 'x"y'][random(5)]] = make(depth + 1); return o };
        \\  return [...odd, ...odd.map((x) => ({ x, list: [x] })), deep, ...Array.from({ length: 2000 }, () => make(0))];
        \\})()
    , "test.js");
    defer engine.free(values);
    const none = struct {
        fn special(_: *Engine, _: *std.Io.Writer, _: Value) anyerror!bool {
            return false;
        }
    }.special;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..try engine.length(values)) |i| {
        const value = try engine.getIndex(values, @intCast(i));
        defer engine.free(value);
        var expected: std.Io.Writer.Allocating = .init(a);
        var got: std.Io.Writer.Allocating = .init(a);
        const failure: ?anyerror = if (engine.toJson(a, value)) |tree| if (tree.write(a, &expected.writer)) null else |err| err else |err| err;
        if (engine.writeJson(a, &got.writer, value, none)) {
            try testing.expectEqual(null, failure);
            try testing.expectEqualStrings(expected.written(), got.written());
        } else |err| try testing.expectEqual(failure orelse error.OnlyWithoutTree, err);
    }
}
