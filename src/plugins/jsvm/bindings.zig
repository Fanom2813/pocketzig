// Partial port of: plugins/jsvm/binds.go (of BindCore: toString, sleep, Record, DateTime, the errors; of $security the
// hashes and random strings; $app. library.zig has more. HTTP, mail, filesystem and router bindings
// live in net_binds.zig and http_binds.zig; missing: complete $app method coverage)
//! What scripts see of the app: `$app`, records, collections, dates and helpers.
//!
//! Records that a script makes or finds live in the arena of the running handler's event, so what a script puts
//! from one record into another lives as long as the request.
const std = @import("std");
const subscriptions = @import("subscription_binds.zig");
const templates = @import("template_binds.zig");
const services = @import("app_binds.zig");
const library = @import("library.zig");
const cron = @import("../../tools/cron.zig");
const ApiError = @import("../../tools/router/ApiError.zig");
const Engine = @import("engine.zig");
const json = @import("../../tools/json.zig");
const DateTime = @import("../../tools/types/DateTime.zig");
const crypto = @import("../../tools/security/crypto.zig");
const random = @import("../../tools/security/random.zig");
const filter = @import("../../tools/search/filter.zig");
const DbValue = @import("../../db/value.zig").Value;
const value_module = @import("../../core/value.zig");
const Record = @import("../../core/Record.zig");
const Collection = @import("../../core/Collection.zig");
const collections = @import("../../core/collections.zig");
const collection_import = @import("../../core/collection_import.zig");
const record_query = @import("../../core/record_query.zig");
const db = @import("../../core/db.zig");
const events = @import("../../core/events.zig");
const App = @import("../../core/App.zig");
const Stored = value_module.Value;
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The collection of a script object; collections are not changed through it.
pub const CollectionRef = struct { collection: *const Collection };
/// types.JSONRaw, as `record.get` gives a JSON field. A copy: changing what was read does not change the record.
pub const JsonRaw = struct { text: Bytes };

pub const Classes = struct {
    record: Engine.Class(Record),
    collection: Engine.Class(CollectionRef),
    date: Engine.Class(DateTime),
    json: Engine.Class(JsonRaw),
    app: Engine.Class(App),
    store: Engine.Class(App.Store),
    services: services.Classes,
    subscriptions: subscriptions.Classes,
    templates: templates.Classes,
};

/// The error classes. ApiError resolves its data as `safeErrorsData` of tools/router/error.go does.
const errors_script =
    \\(function (sentenize) {
    \\    class ValidationError {
    \\        constructor(code = "", message = "", params = {}) { Object.defineProperties(this, { _code: { value: code }, _message: { value: message }, _params: { value: params } }) }
    \\        code() { return this._code }
    \\        message() { return this._message }
    \\        error() { return this._message.replace(/\{\{\s*\.(\w+)\s*\}\}/g, (all, name) => name in this._params ? String(this._params[name]) : "<no value>") }
    \\        params() { return this._params }
    \\        setCode(code) { return new ValidationError(code, this._message, this._params) }
    \\        setMessage(message) { return new ValidationError(this._code, message, this._params) }
    \\        setParams(params) { return new ValidationError(this._code, this._message, params) }
    \\    }
    \\    const nested = (value) => value !== null && typeof value === "object" &&
    \\        (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null)
    \\    const item = (value) => {
    \\        if (!(value instanceof ValidationError)) return { code: "validation_invalid_value", message: "Invalid value." }
    \\        const made = { code: value.code(), message: sentenize(0, value.error()) }
    \\        if (Object.keys(value.params()).length) made.params = value.params()
    \\        return made
    \\    }
    \\    const safe = (data) => {
    \\        const result = {}
    \\        if (nested(data)) for (const key of Object.keys(data).sort()) result[key] = nested(data[key]) ? safe(data[key]) : item(data[key])
    \\        return result
    \\    }
    \\    class ApiError extends Error {
    \\        constructor(status = 0, message = "", data = null) {
    \\            super(sentenize(status, String(message)))
    \\            this.name = "ApiError"
    \\            this.status = status
    \\            this.data = safe(data)
    \\            Object.defineProperty(this, "_raw", { value: data })
    \\        }
    \\        rawData() { return this._raw }
    \\        error() { return this.message }
    \\        is(target) { return this === target || this._raw instanceof Error && (this._raw === target || this._raw.is?.(target) === true) }
    \\    }
    \\    Object.assign(globalThis, { ValidationError, ApiError })
    \\    for (const [name, status, fallback] of [
    \\        ["NotFoundError", 404, "The requested resource wasn't found."],
    \\        ["BadRequestError", 400, "Something went wrong while processing your request."],
    \\        ["ForbiddenError", 403, "You are not allowed to perform this request."],
    \\        ["UnauthorizedError", 401, "Missing or invalid authentication."],
    \\        ["InternalServerError", 500, "Something went wrong while processing your request."],
    \\        ["TooManyRequestsError", 429, "Too Many Requests."],
    \\    ]) globalThis[name] = class extends ApiError {
    \\        constructor(message, data) { super(status, message || fallback, data) }
    \\    }
    \\    // An ApiError that crosses from one engine to another, as its parts.
    \\    Object.defineProperties(globalThis, {
    \\        __pbApiParts: { value: (e) => e instanceof ApiError ? [e.status, e.message, JSON.stringify(e.data)] : null },
    \\        __pbApiError: { value: (json) => { const p = JSON.parse(json); return Object.assign(new ApiError(p.status), { message: p.message, data: p.data }) } },
    \\    })
    \\})
;

fn apiMessage(call: *Call, status: i64, message: Bytes) !Bytes {
    const code = std.math.cast(u10, status) orelse 0;
    const made = try ApiError.init(call.arena, code, message, .none);
    return made.message;
}

/// The ApiError in `arena` for what a script threw, or null if it is not one.
pub fn apiError(engine: *Engine, arena: Allocator, value: Engine.Value) !?*const ApiError {
    if (!value.isObject()) return null;
    const global = engine.global();
    defer engine.free(global);
    const read = try engine.get(global, "__pbApiParts");
    defer engine.free(read);
    // The call can replace what was thrown, which is where `value` is from.
    const held = engine.dup(value);
    defer engine.free(held);
    const parts = try engine.call(read, .undef, &.{held});
    defer engine.free(parts);
    if (!parts.isObject()) return null;
    const status = try engine.getIndex(parts, 0);
    defer engine.free(status);
    const message = try engine.getIndex(parts, 1);
    defer engine.free(message);
    const data = try engine.getIndex(parts, 2);
    defer engine.free(data);
    const made = try arena.create(ApiError);
    made.* = .{
        // Go takes any number; one that no status can be is an internal error.
        .status = std.math.cast(u10, try engine.toInt(status)) orelse 500,
        .message = try engine.string(arena, message),
    };
    switch (try json.parse(arena, try engine.string(arena, data), .strict)) {
        .object => |object| made.data = object,
        else => {},
    }
    return made;
}

/// The error for a script that called into hooks that failed: the ApiError that one of them gave, else a GoError with
/// `message`, else `err` as it is.
pub fn raise(engine: *Engine, err: anyerror, message: ?Bytes, api: ?*const ApiError) anyerror {
    if (engine.fatal) |fatal| return fatal;
    if (api) |given| return engine.throw(try apiObject(engine, err, given.*));
    const text = message orelse return err;
    return engine.throw(try engine.newGoError(err, text));
}

fn apiObject(engine: *Engine, err: anyerror, api: ApiError) !Engine.Value {
    const global = engine.global();
    defer engine.free(global);
    const make = try engine.get(global, "__pbApiError");
    defer engine.free(make);
    var out: std.Io.Writer.Allocating = .init(engine.gpa);
    defer out.deinit();
    try api.write(State.of(engine).arena, &out.writer);
    const text = try engine.newString(out.written());
    defer engine.free(text);
    const object = try engine.call(make, .undef, &.{text});
    errdefer engine.free(object);
    try engine.mark(object, err);
    return object;
}

/// The index of a field by the name that a script has for it, which saves making a text of it and looking that up.
const KnownField = struct {
    /// The string of the script, owned, so that no other string gets its place in memory. A literal is one string
    /// each time it is read.
    name: Value = .undef,
    index: u32 = 0,
    len: u8 = 0,
    text: [31]u8 = undefined,

    /// The field of `r` that `name` is, or null for the general way: other names, the id and passwords.
    inline fn find(call: *Call, r: *const Record, name: Value) !?u32 {
        const place = Engine.placeOf(name) orelse return null;
        const slot = &State.of(call.engine).known[(place >> 4) % 16];
        if (Engine.placeOf(slot.name) != place) return slot.learn(call, r, name);
        // Records of another collection, or of one that a script changed, can have something else there.
        const items = r.collection.fields.items();
        const text = slot.text[0..slot.len];
        if (slot.index >= items.len or !std.mem.eql(u8, items[slot.index].name(), text))
            slot.index = r.collection.indexOf(text) orelse return null;
        return if (items[slot.index] == .password) null else slot.index;
    }

    fn learn(slot: *KnownField, call: *Call, r: *const Record, name: Value) !?u32 {
        const engine = call.engine;
        const items = r.collection.fields.items();
        const text = try engine.string(call.arena, name);
        const index = r.collection.indexOf(text) orelse return null;
        if (items[index] == .password or text.len > slot.text.len or std.mem.eql(u8, text, "id")) return null;
        engine.free(slot.name);
        slot.* = .{ .name = engine.dup(name), .index = index, .len = @intCast(text.len) }; // checked above
        @memcpy(slot.text[0..text.len], text);
        return index;
    }

    fn value(call: *Call, r: *const Record, name: Value) !Stored {
        if (try find(call, r, name)) |index| return r.at(index);
        return r.get(try nameText(call, name));
    }

    fn nameText(call: *Call, name: Value) !Bytes {
        return if (name.isNil()) "" else call.engine.string(call.arena, name);
    }
};

/// What the bindings keep for one engine.
pub const State = struct {
    engine: *Engine,
    classes: Classes,
    io: std.Io,
    /// The app of the running handler: the event's.
    app: App,
    /// The app behind the global `$app` outside of handlers.
    global_app: App,
    /// The event's arena while a handler runs.
    arena: Allocator,
    /// Why the last save or delete failed, for the handler's event.
    failure: events.Failure = .{},
    cron_add: ?*const fn (*Call, Bytes, Bytes, Value) anyerror!void = null,
    http: @import("http_binds.zig").State = .{},
    net: @import("net_binds.zig").State = .{},
    templates: templates.State = .{},
    /// Where the fields are that scripts asked for last.
    known: [16]KnownField = @splat(.{}),

    /// Before the engine ends.
    pub fn deinit(state: *State) void {
        state.templates.deinit(state.engine);
        for (&state.known) |*slot| state.engine.free(slot.name);
    }
    pub fn of(engine: *Engine) *State {
        return @ptrCast(@alignCast(engine.user.?)); // `init` of the pool's state sets it
    }

    pub fn init(state: *State, app: App, arena: Allocator, engine: *Engine) !void {
        state.* = .{ .engine = engine, .classes = undefined, .io = app.io(), .app = app, .global_app = app, .arena = arena };
        engine.user = state;
        state.classes = .{
            .record = try engine.defineClass(Record, "Record"),
            .collection = try engine.defineClass(CollectionRef, "Collection"),
            .date = try engine.defineClass(DateTime, "DateTime"),
            .json = try engine.defineClass(JsonRaw, "JSONRaw"),
            .app = try engine.defineClass(App, "App"),
            .services = try services.bind(engine),
            .subscriptions = try subscriptions.bind(engine),
            .templates = try templates.bind(engine),
            .store = try engine.defineClass(App.Store, "Store"),
        };
        try @import("store_binds.zig").bind(engine, state.classes.store);
        try bindRecord(engine, state.classes.record);
        try bindDate(engine, state.classes.date);
        try bindJsonRaw(engine, state.classes.json);
        try bindApp(engine, state.classes.app);
        const global = engine.global();
        defer engine.free(global);
        try engine.set(global, "$app", try engine.wrapPermanent(state.classes.app, &state.global_app));
        try engine.set(global, "$template", try engine.wrapPermanent(state.classes.templates.registry, &state.templates));
        try engine.setFunction(global, "toString", toString);
        try engine.setFunction(global, "sleep", sleep);
        try state.http.init(engine);
        try state.net.init(engine);
        try engine.setConstructor(global, "Record", newRecord);
        try engine.setConstructor(global, "DateTime", newDateTime);
        const security = try engine.newObject();
        defer engine.free(security);
        inline for (.{ "md5", "sha256", "sha512" }) |name| try engine.setFunction(security, name, Hash(@field(crypto, name)).call);
        inline for (.{ "hs256", "hs512" }) |name| try engine.setFunction(security, name, Keyed(@field(crypto, name)).call);
        try engine.setFunction(security, "equal", equal);
        try engine.setFunction(security, "randomString", randomString);
        try engine.setFunction(security, "randomStringWithAlphabet", randomStringWithAlphabet);
        try library.bindSecurity(engine, security);
        try engine.set(global, "$security", engine.dup(security));
        const errors = try engine.compileFunction(errors_script, "errors.js");
        defer engine.free(errors);
        const sentenize = try engine.function("sentenize", apiMessage);
        defer engine.free(sentenize);
        engine.free(try engine.call(errors, .undef, &.{sentenize}));
        try library.bindRecord(engine, state.classes.record);
        try library.bind(engine);
    }
};

/// The errors that scripts read by their text, as Go words them.
pub fn errorText(err: anyerror) ?Bytes {
    return switch (err) {
        error.NoRows => "sql: no rows in result set",
        error.OutOfMemory => "out of memory",
        error.MissingToken => "missing token",
        error.EmptyFile => "cannot create an empty file",
        error.NotBytes => "could not convert the value to []uint8",
        error.InvalidTokenClaims => "missing or invalid token claims",
        error.NotAuthRecord => "the token is not associated to an auth collection record",
        // Handlers inside each other: the same words for the depth limit and for the stack.
        error.StackOverflow, error.HandlersTooDeep => "Maximum call stack size exceeded",
        else => null,
    };
}

// Values.

/// A record value as a script sees it. Allocates in the record's arena.
pub fn fromStored(engine: *Engine, arena: Allocator, stored: Stored) anyerror!Value {
    const state = State.of(engine);
    switch (stored) {
        .null => return .nil,
        .bool => |x| return .boolean(x),
        .integer => |x| return .integer(x),
        .float => |x| return .number(x),
        .text => |x| return engine.newString(x),
        .date => |x| return wrapDate(engine, arena, x),
        .json => |x| {
            const raw = try arena.create(JsonRaw);
            raw.* = .{ .text = try arena.dupe(u8, x) };
            return engine.wrap(state.classes.json, raw);
        },
        .password => |x| return engine.newString(x.plain),
        .file => |file| return engine.newString(file.name),
        .list, .geo, .any, .files => return engine.fromJson(try stored.toJson(arena)),
    }
}

/// A script value as a record stores it, copied into `arena`.
pub fn toStored(engine: *Engine, arena: Allocator, value: Value) anyerror!Stored {
    const state = State.of(engine);
    if (value.isNil()) return .null;
    if (value.isBool()) return .{ .bool = try engine.toBool(value) };
    if (value.isNumber()) return .{ .float = try engine.toFloat(value) };
    if (value.isString()) return .{ .text = try engine.string(arena, value) };
    if (value.isDate()) return .{ .date = try engine.dateTime(value) orelse .{} };
    if (try engine.unwrap(state.classes.date, value)) |date| return .{ .date = date.* };
    if (try engine.unwrap(state.classes.json, value)) |raw| return .{ .json = try arena.dupe(u8, raw.text) };
    if (try state.net.fileOf(engine, value)) |file| return .{ .file = file };
    if (try state.net.fileItems(engine, arena, value)) |items| return .{ .files = items };
    return .{ .any = try engine.toJson(arena, value) };
}

fn wrapDate(engine: *Engine, arena: Allocator, time: DateTime) anyerror!Value {
    const copy = try arena.create(DateTime);
    copy.* = time;
    return engine.wrap(State.of(engine).classes.date, copy);
}

pub fn wrapRecord(engine: *Engine, record: *Record) anyerror!Value {
    return engine.wrap(State.of(engine).classes.record, record);
}

pub fn wrapCollection(engine: *Engine, arena: Allocator, collection: *const Collection) anyerror!Value {
    const ref = try collectionRef(engine, arena, collection);
    errdefer engine.free(ref);
    const saved = try engine.newString(collection.last_saved_id);
    return callGlobal(engine, "__pbCollection", &.{ ref, saved });
}

pub fn recordList(engine: *Engine, records: []const *Record) anyerror!Value {
    const array = try engine.newArray();
    errdefer engine.free(array);
    for (records, 0..) |record, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try engine.setIndex(array, index, try wrapRecord(engine, record));
    }
    return array;
}

pub fn fieldObject(engine: *Engine, arena: Allocator, field: anytype) anyerror!Value {
    var out: std.Io.Writer.Allocating = .init(arena);
    try field.write(arena, &out.writer);
    return callGlobal(engine, "__pbField", &.{try engine.newString(out.written())});
}

/// Calls a function that the scripts of the bindings define. Takes the arguments.
fn callGlobal(engine: *Engine, name: Bytes, args: []const Value) anyerror!Value {
    defer for (args) |arg| engine.free(arg);
    const global = engine.global();
    defer engine.free(global);
    const function = try engine.get(global, name);
    defer engine.free(function);
    return engine.call(function, .undef, args);
}

/// The collection of the handle that a collection object holds.
pub fn refOf(engine: *Engine, ref: Value) !*const Collection {
    const found = try engine.unwrap(State.of(engine).classes.collection, ref) orelse return error.InvalidCollection;
    return found.collection;
}

pub fn findCollection(app: App, arena: Allocator, name_or_id: Bytes) !*const Collection {
    return collections.findByNameOrId(app, arena, name_or_id);
}

/// The collection of a collection object, in `arena`; null for any other value. One that the app gave is taken as it
/// was read, one that a script made is read from the object.
fn collectionOf(engine: *Engine, arena: Allocator, value: Value) !?*const Collection {
    if (!value.isObject()) return null;
    const loaded = try engine.get(value, "__loaded");
    defer engine.free(loaded);
    if (!loaded.isBool()) return null;
    const ref = try engine.get(value, "__ref");
    defer engine.free(ref);
    if (try engine.unwrap(State.of(engine).classes.collection, ref)) |found| return found.collection;
    const made = try arena.create(Collection);
    made.* = .{};
    try made.fromJson(arena, State.of(engine).io, try library.parsed(engine, arena, value));
    return made;
}

fn collectionRef(engine: *Engine, arena: Allocator, collection: *const Collection) anyerror!Value {
    const ref = try arena.create(CollectionRef);
    ref.* = .{ .collection = collection };
    return engine.wrap(State.of(engine).classes.collection, ref);
}

// Record.

fn bindRecord(engine: *Engine, class: Engine.Class(Record)) !void {
    try engine.property(class, "id", R.getId, R.setId);
    inline for (.{
        .{ "getUnsavedFiles", R.unsaved }, .{ "getUploadedFiles", R.unsaved },
        .{ "findFileFieldByFile", R.fileField }, .{ "getInt64", R.getInt },
        .{ "marshalJSON", R.marshal }, .{ "unmarshalJSON", R.unmarshal },
        .{ "postScan", R.postScan },
        .{ "get", R.get },                                     .{ "set", R.set },
        .{ "getRaw", R.getRaw },                               .{ "setRaw", R.setRaw },
        .{ "getString", R.getString },                         .{ "getBool", R.getBool },
        .{ "getInt", R.getInt },                               .{ "getFloat", R.getFloat },
        .{ "getDateTime", R.getDateTime },                     .{ "getStringSlice", R.getStringSlice },
        .{ "setIfFieldExists", R.setIfFieldExists },           .{ "load", R.load },
        .{ "collection", R.collection },                       .{ "tableName", R.tableName },
        .{ "isNew", R.isNew },                                 .{ "markAsNew", R.markAsNew },
        .{ "markAsNotNew", R.markAsNotNew },                   .{ "pk", R.getId },
        .{ "lastSavedPK", R.lastSavedPk },                     .{ "original", R.original },
        .{ "fresh", R.fresh },                                 .{ "clone", R.clone },
        .{ "hide", R.hide },                                   .{ "unhide", R.unhide },
        .{ "withCustomData", R.withCustomData },               .{ "ignoreEmailVisibility", R.ignoreEmailVisibility },
        .{ "ignoreUnchangedFields", R.ignoreUnchangedFields }, .{ "publicExport", R.publicExport },
        .{ "toJSON", R.publicExport },                         .{ "expandedOne", R.expandedOne },
        .{ "expandedAll", R.expandedAll },                     .{ "expand", R.expand },
        .{ "email", R.email },                                 .{ "setEmail", R.setEmail },
        .{ "verified", R.verified },                           .{ "setVerified", R.setVerified },
        .{ "emailVisibility", R.emailVisibility },             .{ "tokenKey", R.tokenKey },
        .{ "setTokenKey", R.setTokenKey },                     .{ "refreshTokenKey", R.refreshTokenKey },
        .{ "setPassword", R.setPassword },
    }) |item| try engine.method(class, item[0], item[1]);
}

const R = struct {
    fn unsaved(r: *Record, call: *Call, key: Bytes) !Value {
        const result = try call.engine.newArray();
        errdefer call.engine.free(result);
        for (try r.unsavedFiles(key), 0..) |item, i| {
            if (item != .file) continue;
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            const file = try r.arena.create(@import("../../tools/filesystem/file.zig"));
            file.* = item.file.*;
            try call.engine.setIndex(result, index, try call.engine.wrap(State.of(call.engine).net.classes.file, file));
        }
        return result;
    }

    fn fileField(r: *Record, call: *Call, name: Bytes) !Value {
        const field = try r.findFileFieldByFile(name) orelse return .nil;
        return fieldObject(call.engine, r.arena, field);
    }

    fn marshal(r: *Record, call: *Call) !Value {
        var out: std.Io.Writer.Allocating = .init(call.arena);
        try r.writeJson(&out.writer);
        return call.engine.newBytes(out.written());
    }

    fn unmarshal(r: *Record, call: *Call, input: Value) !void {
        const source = try json.parse(r.arena, try library.inputBytes(call, input), .strict);
        if (source == .null) return;
        if (source != .object) return error.InvalidJson;
        try r.load(source.object);
    }

    fn postScan(r: *Record, _: *Call) !void {
        try r.postScan();
    }

    fn getId(r: *Record, _: *Call) Bytes {
        return r.id;
    }
    fn setId(r: *Record, _: *Call, id: Bytes) !void {
        r.id = try r.arena.dupe(u8, id);
    }
    fn get(r: *Record, call: *Call, name: Value) !Value {
        return fromStored(call.engine, r.arena, try KnownField.value(call, r, name));
    }
    fn set(r: *Record, call: *Call, name: Value, value: Value) !void {
        const stored = try toStored(call.engine, r.arena, value);
        if (try KnownField.find(call, r, name)) |index| if (try r.setPlain(index, stored)) return;
        try r.set(try KnownField.nameText(call, name), stored);
    }
    fn getRaw(r: *Record, call: *Call, name: Bytes) !Value {
        return fromStored(call.engine, r.arena, r.getRaw(name));
    }
    fn setRaw(r: *Record, call: *Call, name: Bytes, value: Value) !void {
        try r.setRaw(name, try toStored(call.engine, r.arena, value));
    }
    fn getString(r: *Record, call: *Call, name: Value) !Bytes {
        return (try KnownField.value(call, r, name)).toString(r.arena);
    }
    fn getBool(r: *Record, call: *Call, name: Value) !bool {
        return (try KnownField.value(call, r, name)).toBool();
    }
    fn getInt(r: *Record, call: *Call, name: Value) !i64 {
        return (try KnownField.value(call, r, name)).toInt();
    }
    fn getFloat(r: *Record, call: *Call, name: Value) !f64 {
        return (try KnownField.value(call, r, name)).toFloat();
    }
    fn getDateTime(r: *Record, call: *Call, name: Bytes) !Value {
        return wrapDate(call.engine, r.arena, try r.getDateTime(name));
    }
    fn getStringSlice(r: *Record, _: *Call, name: Bytes) ![]const Bytes {
        return r.getStringSlice(name);
    }
    fn setIfFieldExists(r: *Record, call: *Call, name: Bytes, value: Value) !?Value {
        const field = try r.setIfFieldExists(name, try toStored(call.engine, r.arena, value)) orelse return null;
        return try fieldObject(call.engine, r.arena, field);
    }
    fn load(r: *Record, call: *Call, data: Value) !void {
        const object = try call.engine.toJson(r.arena, data);
        if (object == .object) try r.load(object.object);
    }
    fn collection(r: *Record, call: *Call) !Value {
        return wrapCollection(call.engine, r.arena, r.collection);
    }
    fn tableName(r: *Record, _: *Call) Bytes {
        return r.tableName();
    }
    fn isNew(r: *Record, _: *Call) bool {
        return r.isNew();
    }
    fn markAsNew(r: *Record, _: *Call) void {
        r.markAsNew();
    }
    fn markAsNotNew(r: *Record, _: *Call) void {
        r.markAsNotNew();
    }
    fn lastSavedPk(r: *Record, _: *Call) Bytes {
        return r.last_saved_pk;
    }
    fn original(r: *Record, call: *Call) !Value {
        return wrapRecord(call.engine, try r.original());
    }
    fn fresh(r: *Record, call: *Call) !Value {
        return wrapRecord(call.engine, try r.fresh());
    }
    fn clone(r: *Record, call: *Call) !Value {
        return wrapRecord(call.engine, try r.clone());
    }
    fn names(r: *Record, call: *Call, values: []const Value) ![]const Bytes {
        const result = try r.arena.alloc(Bytes, values.len);
        for (result, values) |*name, value| name.* = try call.engine.string(r.arena, value);
        return result;
    }
    fn hide(r: *Record, call: *Call, values: []const Value) !Value {
        try r.hide(try names(r, call, values));
        return call.engine.dup(call.this);
    }
    fn unhide(r: *Record, call: *Call, values: []const Value) !Value {
        try r.unhide(try names(r, call, values));
        return call.engine.dup(call.this);
    }
    fn withCustomData(r: *Record, call: *Call, state: bool) Value {
        r.export_custom = state;
        return call.engine.dup(call.this);
    }
    fn ignoreEmailVisibility(r: *Record, call: *Call, state: bool) Value {
        r.ignore_email_visibility = state;
        return call.engine.dup(call.this);
    }
    fn ignoreUnchangedFields(r: *Record, call: *Call, state: bool) Value {
        r.ignore_unchanged_fields = state;
        return call.engine.dup(call.this);
    }
    fn publicExport(r: *Record, _: *Call) !json.Value {
        return r.publicExport();
    }
    fn expandedOne(r: *Record, call: *Call, name: Bytes) !?Value {
        return try wrapRecord(call.engine, r.expandedOne(name) orelse return null);
    }
    fn expandedAll(r: *Record, call: *Call, name: Bytes) !Value {
        return recordList(call.engine, try r.expandedAll(name) orelse &.{});
    }
    fn expand(r: *Record, call: *Call) !Value {
        const engine = call.engine;
        const object = try engine.newObject();
        errdefer engine.free(object);
        const map = r.expanded orelse return object;
        for (map.keys(), map.values()) |name, item| {
            try engine.set(object, name, switch (item) {
                .one => |record| try wrapRecord(engine, record),
                .many => |records| try recordList(engine, records),
                .value => |value| try engine.fromJson(value),
            });
        }
        return object;
    }
    fn email(r: *Record, _: *Call) !Bytes {
        return r.email();
    }
    fn setEmail(r: *Record, _: *Call, value: Bytes) !void {
        try r.setEmail(try r.arena.dupe(u8, value));
    }
    fn verified(r: *Record, _: *Call) bool {
        return r.verified();
    }
    fn setVerified(r: *Record, _: *Call, value: bool) !void {
        try r.setVerified(value);
    }
    fn emailVisibility(r: *Record, _: *Call) bool {
        return r.emailVisibility();
    }
    fn tokenKey(r: *Record, _: *Call) !Bytes {
        return r.tokenKey();
    }
    fn setTokenKey(r: *Record, _: *Call, value: Bytes) !void {
        try r.setTokenKey(try r.arena.dupe(u8, value));
    }
    fn refreshTokenKey(r: *Record, _: *Call) !void {
        try r.refreshTokenKey();
    }
    fn setPassword(r: *Record, _: *Call, value: Bytes) !void {
        try r.setPassword(try r.arena.dupe(u8, value));
    }
};

fn newRecord(call: *Call, collection: Value, data: Value) !Value {
    const state = State.of(call.engine);
    // Go's &core.Record{}, which scripts give to `arrayOf` as the model.
    if (collection.isNil()) return call.engine.newObject();
    const found = try collectionOf(call.engine, state.arena, collection) orelse
        return call.engine.throw(try call.engine.newString("new Record needs a collection"));
    const record = try Record.init(state.arena, state.io, found);
    if (data.isObject()) try R.load(record, call, data);
    return wrapRecord(call.engine, record);
}

// DateTime and JSONRaw.

fn bindDate(engine: *Engine, class: Engine.Class(DateTime)) !void {
    try engine.method(class, "string", D.string);
    try engine.method(class, "toString", D.string);
    try engine.method(class, "toJSON", D.string);
    try engine.method(class, "isZero", D.isZero);
    try engine.method(class, "unix", D.unix);
    try engine.method(class, "unixMilli", D.unixMilli);
    try engine.method(class, "time", D.asTime);
    try engine.method(class, "add", D.add);
    try engine.method(class, "sub", D.sub);
    try engine.method(class, "addDate", D.addDate);
    try engine.method(class, "after", D.after);
    try engine.method(class, "before", D.before);
    try engine.method(class, "compare", D.compare);
    try engine.method(class, "equal", D.equal);
}

const D = struct {
    fn string(time: *DateTime, call: *Call) !Bytes {
        var buffer: [48]u8 = undefined;
        return call.arena.dupe(u8, time.string(&buffer));
    }
    fn isZero(time: *DateTime, _: *Call) bool {
        return time.isZero();
    }
    fn unix(time: *DateTime, _: *Call) i64 {
        return time.unix();
    }
    fn unixMilli(time: *DateTime, _: *Call) i64 {
        return std.math.lossyCast(i64, @divFloor(time.ns, std.time.ns_per_ms));
    }
    /// Durations are nanoseconds, as in Go.
    fn asTime(time: *DateTime, call: *Call) !Value {
        return wrapDate(call.engine, State.of(call.engine).arena, time.*);
    }
    fn add(time: *DateTime, call: *Call, nanos: i64) !Value {
        return wrapDate(call.engine, State.of(call.engine).arena, time.add(nanos));
    }
    fn addDate(time: *DateTime, call: *Call, years: i32, months: i32, days: i32) !Value {
        return wrapDate(call.engine, State.of(call.engine).arena, time.addDate(years, months, days));
    }
    fn other(call: *Call, value: Value) !DateTime {
        const found = try call.engine.unwrap(State.of(call.engine).classes.date, value) orelse return error.InvalidDateTime;
        return found.*;
    }
    fn sub(time: *DateTime, call: *Call, value: Value) !i64 {
        return std.math.lossyCast(i64, time.sub(try other(call, value)));
    }
    fn after(time: *DateTime, call: *Call, value: Value) !bool {
        return time.compare(try other(call, value)) > 0;
    }
    fn before(time: *DateTime, call: *Call, value: Value) !bool {
        return time.compare(try other(call, value)) < 0;
    }
    fn compare(time: *DateTime, call: *Call, value: Value) !i64 {
        return time.compare(try other(call, value));
    }
    fn equal(time: *DateTime, call: *Call, value: Value) !bool {
        return time.compare(try other(call, value)) == 0;
    }
};

/// `new DateTime()` is now; `zone` names the location of a date that has no offset.
fn newDateTime(call: *Call, source: Bytes, zone: Bytes) !Value {
    const state = State.of(call.engine);
    var time: DateTime = if (source.len == 0) .now(state.io) else .parse(source);
    if (source.len > 0 and zone.len > 0) time = library.parseIn(source, try library.loadZone(call.arena, state.io, zone) orelse .utc);
    return wrapDate(call.engine, state.arena, time);
}

fn bindJsonRaw(engine: *Engine, class: Engine.Class(JsonRaw)) !void {
    try engine.method(class, "string", J.string);
    try engine.method(class, "toString", J.string);
    try engine.method(class, "toJSON", J.toJson);
}

const J = struct {
    fn string(raw: *JsonRaw, _: *Call) Bytes {
        return raw.text;
    }
    fn toJson(raw: *JsonRaw, call: *Call) !json.Value {
        return if (raw.text.len == 0) .null else json.parse(call.arena, raw.text, .{});
    }
};

// Helpers.

/// toString: texts as they are, numbers and booleans as written, null as "", the rest as JSON.
fn toString(call: *Call, value: Value, max: i64) !Value {
    if (try @import("net_binds.zig").readValue(call, value, max)) |bytes| return call.engine.newString(bytes);
    const engine = call.engine;
    if (value.isNil()) return engine.newString("");
    if (!value.isObject()) return engine.newString(try engine.string(call.arena, value));
    if (try engine.unwrap(State.of(engine).classes.json, value)) |raw| return engine.newString(raw.text);
    if (engine.arrayBuffer(value)) |bytes| return engine.newString(bytes);
    const buffer = try engine.get(value, "buffer");
    defer engine.free(buffer);
    if (engine.arrayBuffer(buffer)) |bytes| {
        const offset = try engine.get(value, "byteOffset");
        defer engine.free(offset);
        const length = try engine.get(value, "byteLength");
        defer engine.free(length);
        const start = std.math.cast(usize, try engine.toInt(offset)) orelse 0;
        const size = std.math.cast(usize, try engine.toInt(length)) orelse 0;
        if (start <= bytes.len and size <= bytes.len - start) return engine.newString(bytes[start..][0..size]);
    }
    var out: std.Io.Writer.Allocating = .init(call.arena);
    try (try engine.toJson(call.arena, value)).writeOrdered(call.arena, &out.writer, true);
    return engine.newString(out.written());
}

fn sleep(call: *Call, ms: i64) !void {
    try State.of(call.engine).io.sleep(.fromMilliseconds(@max(0, ms)), .awake);
}

fn Hash(comptime hash: anytype) type {
    return struct {
        fn call(c: *Call, message: Bytes) ![]const u8 {
            const result = hash(message);
            return c.arena.dupe(u8, &result);
        }
    };
}

fn Keyed(comptime hash: anytype) type {
    return struct {
        fn call(c: *Call, message: Bytes, key: Bytes) ![]const u8 {
            const result = hash(message, key);
            return c.arena.dupe(u8, &result);
        }
    };
}

fn equal(_: *Call, left: Bytes, right: Bytes) bool {
    return crypto.equal(left, right);
}

const max_random = 1 << 20;
const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

fn randomString(call: *Call, length: i64) !Bytes {
    return randomStringWithAlphabet(call, length, alphabet);
}

fn randomStringWithAlphabet(call: *Call, length: i64, letters: Bytes) !Bytes {
    const len = std.math.cast(usize, length) orelse return error.InvalidLength;
    if (len > max_random) return error.InvalidLength;
    const out = try call.arena.alloc(u8, len);
    try random.randomString(State.of(call.engine).io, out, letters);
    return out;
}

// $app.

fn bindApp(engine: *Engine, class: Engine.Class(App)) !void {
    inline for (.{
        .{ "unsafeWithoutHooks", services.unsafeWithoutHooks },
        .{ "canAccessRecord", services.canAccessRecord },
        .{ "expandRecord", services.expandRecord },
        .{ "expandRecords", services.expandRecords },
        .{ "findAuthRecordByToken", services.findAuthRecordByToken },
        .{ "subscriptionsBroker", subscriptions.subscriptionsBroker },
        .{ "cron", services.cron },
        .{ "newMailClient", services.mailClient },
        .{ "settings", services.settings },
        .{ "logger", services.logger },
        .{ "newFilesystem", services.filesystem },
        .{ "newBackupsFilesystem", services.backups },
        .{ "store", A.store },
        .{ "dataDir", A.dataDir },
        .{ "isDev", A.isDev },
        .{ "isBootstrapped", A.isBootstrapped },
        .{ "encryptionEnv", A.encryptionEnv },
        .{ "findCollectionByNameOrId", A.findCollectionByNameOrId },
        .{ "findRecordById", A.findRecordById },
        .{ "findRecordsByIds", A.findRecordsByIds },
        .{ "findAllRecords", A.findAllRecords },
        .{ "findFirstRecordByData", A.findFirstRecordByData },
        .{ "findRecordsByFilter", A.findRecordsByFilter },
        .{ "findFirstRecordByFilter", A.findFirstRecordByFilter },
        .{ "countRecords", A.countRecords },
        .{ "findAuthRecordByEmail", A.findAuthRecordByEmail },
        .{ "save", A.save },
        .{ "saveNoValidate", A.saveNoValidate },
        .{ "delete", A.delete },
        .{ "validate", A.validate },
        .{ "runInTransaction", A.runInTransaction },
        .{ "isTransactional", A.isTransactional },
        .{ "db", A.database },
        .{ "recordQuery", A.recordQuery },
        .{ "findAllCollections", A.findAllCollections },
        .{ "findCachedCollectionByNameOrId", A.findCollectionByNameOrId },
        .{ "importCollections", A.importCollections },
    }) |item| try engine.method(class, item[0], item[1]);
}

const A = struct {
    fn store(app: *App, call: *Call) !Value {
        return call.engine.wrap(State.of(call.engine).classes.store, app.store());
    }

    fn dataDir(app: *App, _: *Call) Bytes {
        return app.shared.data_dir;
    }

    fn isDev(app: *App, _: *Call) bool {
        return app.shared.dev;
    }

    fn encryptionEnv(app: *App, _: *Call) Bytes {
        return app.shared.encryption_env;
    }

    fn isBootstrapped(_: *App, _: *Call) bool {
        // Both pools are required to construct an App and outlive every engine.
        return true;
    }

    /// The collection of a name, an id or a collection object.
    fn resolve(app: *App, call: *Call, value: Value) !*const Collection {
        const state = State.of(call.engine);
        if (try collectionOf(call.engine, state.arena, value)) |found| return found;
        return collections.findByNameOrId(app.*, state.arena, try call.engine.string(call.arena, value));
    }

    fn findCollectionByNameOrId(app: *App, call: *Call, name: Value) !Value {
        return wrapCollection(call.engine, State.of(call.engine).arena, try resolve(app, call, name));
    }

    fn findRecordById(app: *App, call: *Call, collection: Value, id: Bytes) !Value {
        const arena = State.of(call.engine).arena;
        return wrapRecord(call.engine, try record_query.findRecordById(app.*, arena, try resolve(app, call, collection), id));
    }

    fn findRecordsByIds(app: *App, call: *Call, collection: Value, ids: Value) !Value {
        const arena = State.of(call.engine).arena;
        const list = try (try toStored(call.engine, arena, ids)).toStringSlice(arena);
        return recordList(call.engine, try record_query.findRecordsByIds(app.*, arena, try resolve(app, call, collection), list));
    }

    fn findAllRecords(app: *App, call: *Call, collection: Value) !Value {
        const arena = State.of(call.engine).arena;
        return recordList(call.engine, try record_query.findAllRecords(app.*, arena, try resolve(app, call, collection), &.{}));
    }

    fn findFirstRecordByData(app: *App, call: *Call, collection: Value, key: Bytes, value: Value) !Value {
        const arena = State.of(call.engine).arena;
        const stored = try toStored(call.engine, arena, value);
        const found = try record_query.findFirstRecordByData(app.*, arena, try resolve(app, call, collection), key, try stored.toDb(arena));
        return wrapRecord(call.engine, found);
    }

    fn replacements(call: *Call, arena: Allocator, params: Value) ![]const filter.Replacement {
        if (!params.isObject()) return &.{};
        const object = try call.engine.toJson(arena, params);
        if (object != .object) return &.{};
        const result = try arena.alloc(filter.Replacement, object.object.count());
        for (result, object.object.keys(), object.object.values()) |*to, name, value| to.* = .{ .name = name, .value = value };
        return result;
    }

    fn findRecordsByFilter(app: *App, call: *Call, collection: Value, text: Bytes, sort: Bytes, limit: i64, offset: i64, params: Value) !Value {
        const arena = State.of(call.engine).arena;
        return recordList(call.engine, try record_query.findRecordsByFilter(app.*, arena, try resolve(app, call, collection), .{
            .filter = try arena.dupe(u8, text),
            .sort = try arena.dupe(u8, sort),
            .limit = limit,
            .offset = offset,
            .params = try replacements(call, arena, params),
        }));
    }

    fn findFirstRecordByFilter(app: *App, call: *Call, collection: Value, text: Bytes, params: Value) !Value {
        const arena = State.of(call.engine).arena;
        const found = try record_query.findFirstRecordByFilter(app.*, arena, try resolve(app, call, collection), try arena.dupe(u8, text), try replacements(call, arena, params));
        return wrapRecord(call.engine, found);
    }

    fn countRecords(app: *App, call: *Call, collection: Value) !i64 {
        const arena = State.of(call.engine).arena;
        return record_query.countRecords(app.*, arena, try resolve(app, call, collection), &.{});
    }

    fn findAuthRecordByEmail(app: *App, call: *Call, collection: Value, email: Bytes) !Value {
        const arena = State.of(call.engine).arena;
        return wrapRecord(call.engine, try record_query.findAuthRecordByEmail(app.*, arena, try resolve(app, call, collection), email));
    }

    fn database(_: *App, call: *Call) !Value {
        return callGlobal(call.engine, "__pbDb", &.{call.engine.dup(call.this)});
    }

    fn recordQuery(app: *App, call: *Call, collection: Value) !Value {
        const state = State.of(call.engine);
        const found = try resolve(app, call, collection);
        const object = try wrapCollection(call.engine, state.arena, found);
        return callGlobal(call.engine, "__pbRecordQuery", &.{ call.engine.dup(call.this), object });
    }

    fn findAllCollections(app: *App, call: *Call, types: []const Value) !Value {
        const state = State.of(call.engine);
        const names = try call.arena.alloc(Bytes, types.len);
        for (names, types) |*to, value| to.* = try call.engine.string(call.arena, value);
        const array = try call.engine.newArray();
        errdefer call.engine.free(array);
        for (try collections.findAll(app.*, state.arena, names), 0..) |found, i| {
            const index = std.math.cast(u32, i) orelse return error.TooLarge;
            try call.engine.setIndex(array, index, try wrapCollection(call.engine, state.arena, found));
        }
        return array;
    }

    fn write(app: *App, call: *Call, value: Value, comptime action: fn (App, Allocator, events.Model, *events.Failure) anyerror!void) !void {
        const state = State.of(call.engine);
        if (try call.engine.unwrap(state.classes.services.settings, value)) |config| {
            try config.read(state.arena, .{ .object = try call.engine.fieldsJson(state.arena, value, 0) });
            return act(app.*, call, config.model(), action);
        }
        if (try call.engine.unwrap(state.classes.record, value)) |record|
            return act(app.*, call, .{ .record = record }, action);
        if (try collectionOf(call.engine, state.arena, value) == null)
            return call.engine.throw(try call.engine.newString("only records and collections can be saved"));

        // What the object says now, over what was read when the app gave it.
        const saved = try call.engine.get(value, "__saved");
        defer call.engine.free(saved);
        const id = try call.engine.string(state.arena, saved);
        const made = try state.arena.create(Collection);
        made.* = .{};
        if (id.len > 0) made.* = (try collections.findByNameOrId(app.*, state.arena, id)).*;
        try made.fromJson(state.arena, state.io, try library.parsed(call.engine, state.arena, value));
        const checks = try call.engine.get(value, "__integrityChecks");
        defer call.engine.free(checks);
        if (checks.isBool()) made.integrity_checks = try call.engine.toBool(checks);
        try act(app.*, call, .{ .collection = made }, action);
        if (action == deleteAny or action == validateAny) return;
        const ref = try collectionRef(call.engine, state.arena, made);
        errdefer call.engine.free(ref);
        const last = try call.engine.newString(made.id);
        call.engine.free(try callGlobal(call.engine, "__pbSaved", &.{ call.engine.dup(value), ref, last }));
    }

    fn act(app: App, call: *Call, model: events.Model, comptime action: fn (App, Allocator, events.Model, *events.Failure) anyerror!void) !void {
        const state = State.of(call.engine);
        var failure: events.Failure = .{};
        action(app, state.arena, model, &failure) catch |err| {
            state.failure = failure;
            const described = err == error.Validation or failure.message.len != 0;
            return raise(call.engine, err, if (described) try db.describe(state.arena, err, failure) else null, failure.api);
        };
    }

    fn saveAny(app: App, arena: Allocator, model: events.Model, failure: *events.Failure) anyerror!void {
        return db.save(app, arena, model, failure);
    }
    fn saveNoValidateAny(app: App, arena: Allocator, model: events.Model, failure: *events.Failure) anyerror!void {
        return db.saveNoValidate(app, arena, model, failure);
    }
    fn deleteAny(app: App, arena: Allocator, model: events.Model, failure: *events.Failure) anyerror!void {
        return db.delete(app, arena, model, failure);
    }
    fn validateAny(app: App, arena: Allocator, model: events.Model, failure: *events.Failure) anyerror!void {
        return db.validate(app, arena, model, failure);
    }

    fn save(app: *App, call: *Call, record: Value) !void {
        return write(app, call, record, saveAny);
    }
    fn saveNoValidate(app: *App, call: *Call, record: Value) !void {
        return write(app, call, record, saveNoValidateAny);
    }
    fn delete(app: *App, call: *Call, record: Value) !void {
        return write(app, call, record, deleteAny);
    }
    fn validate(app: *App, call: *Call, record: Value) !void {
        return write(app, call, record, validateAny);
    }

    fn runInTransaction(app: *App, call: *Call, callee: Value) !void {
        const Run = struct {
            engine: *Engine,
            callee: Value,

            fn run(r: @This(), inner: App) anyerror!void {
                const state = State.of(r.engine);
                const held = try state.arena.create(App);
                held.* = inner;
                const object = try r.engine.wrap(state.classes.app, held);
                defer r.engine.free(object);
                const result = try r.engine.call(r.callee, .undef, &.{object});
                defer r.engine.free(result);
                try r.engine.rejection(result);
            }
        };
        try app.runInTransaction(Run{ .engine = call.engine, .callee = callee }, Run.run);
    }

    fn importCollections(app: *App, call: *Call, list: Value, delete_missing: bool) !void {
        const state = State.of(call.engine);
        const items = try library.parsed(call.engine, state.arena, list);
        if (items != .array) return error.InvalidCollection;
        var failure: events.Failure = .{};
        collection_import.importCollections(app.*, state.arena, items.array, delete_missing, &failure) catch |err| {
            state.failure = failure;
            const described = err == error.Validation or failure.message.len != 0;
            return raise(call.engine, err, if (described) try db.describe(state.arena, err, failure) else null, failure.api);
        };
    }

    fn isTransactional(app: *App, _: *Call) bool {
        return app.isTransactional();
    }
};
