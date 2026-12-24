// Partial port of: plugins/jsvm/binds.go (the parts of BindCore, BindDbx, BindSecurity, BindOS and BindFilepath that
// need Zig: collections and fields as JSON, the query builder, the other $security and Record methods, $os, time
// zones; missing: full form validation errors, full os.Root operations, Go context channels and Cobra command execution)
//! The natives behind js/library.js, and what else `$security`, records and dates have.
const std = @import("std");
const builtin = @import("builtin");
const Engine = @import("engine.zig");
const bindings = @import("bindings.zig");
const json = @import("../../tools/json.zig");
const DateTime = @import("../../tools/types/DateTime.zig");
const cron = @import("../../tools/cron.zig");
const random = @import("../../tools/security/random.zig");
const jwt = @import("../../tools/security/jwt.zig");
const encrypt = @import("../../tools/security/encrypt.zig");
const bcrypt = @import("../../tools/security/bcrypt.zig");
const regex = @import("../../tools/security/random_by_regex.zig");
const expression = @import("../../db/expression.zig");
const query = @import("../../db/query.zig");
const DbValue = @import("../../db/value.zig").Value;
const Record = @import("../../core/Record.zig");
const Collection = @import("../../core/Collection.zig");
const Field = @import("../../core/field.zig").Field;
const record_query = @import("../../core/record_query.zig");
const record_tokens = @import("../../core/record_tokens.zig");
const superusers = @import("../../core/record_model_superusers.zig");
const App = @import("../../core/App.zig");
const State = bindings.State;
const Value = Engine.Value;
const Call = Engine.Call;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Dir = std.Io.Dir;

const script = @embedFile("js/library.js");

/// Defines the classes and namespaces of js/library.js in the engine.
pub fn bind(engine: *Engine) !void {
    const natives = try engine.newObject();
    defer engine.free(natives);
    inline for (.{
        .{ "drySubmit", drySubmit }, .{ "appleSecret", appleSecret }, .{ "testStorage", testStorage },
        .{ "testMail", testMail }, .{ "encode", encode }, .{ "read", readValue },
        .{ "openRoot", @import("net_binds.zig").openRoot }, .{ "dirFile", @import("net_binds.zig").dirFile },
        .{ "field", field },                 .{ "crc32", crc32 },
        .{ "newCollection", newCollection }, .{ "collectionJson", collectionJson },
        .{ "collectionIndex", collectionIndex }, .{ "collectionBytes", collectionBytes },
        .{ "collectionRead", collectionRead },
        .{ "collectionKey", collectionKey }, .{ "build", buildExpression },
        .{ "query", runQuery },              .{ "sql", querySql },
        .{ "exists", exists },               .{ "readDir", readDir },
        .{ "stat", stat },                   .{ "readFile", readFile },
        .{ "writeFile", writeFile },         .{ "args", args },
        .{ "exit", exit },                   .{ "getenv", getenv },
        .{ "tempDir", tempDir },             .{ "truncate", truncate },
        .{ "getwd", getwd },                 .{ "mkdir", mkdir },
        .{ "mkdirAll", mkdirAll },           .{ "rename", rename },
        .{ "remove", remove },               .{ "removeAll", removeAll },
        .{ "run", run },                     .{ "zone", zoneName },
        .{ "decodeText", decodeText },       .{ "encodeText", encodeText },
    }) |item| try engine.setFunction(natives, item[0], item[1]);
    const function = try engine.compileFunction(script, "library.js");
    defer engine.free(function);
    engine.free(try engine.call(function, .undef, &.{natives}));
}

/// `$security`, without what bindings.zig has.
pub fn bindSecurity(engine: *Engine, security: Value) !void {
    inline for (.{
        .{ "randomStringByRegex", randomStringByRegex },                       .{ "pseudorandomString", pseudorandomString },
        .{ "pseudorandomStringWithAlphabet", pseudorandomStringWithAlphabet }, .{ "parseUnverifiedJWT", parseUnverifiedJwt },
        .{ "parseJWT", parseJwt },                                             .{ "createJWT", createJwt },
        .{ "encrypt", encryptText },                                           .{ "decrypt", decryptText },
    }) |item| try engine.setFunction(security, item[0], item[1]);
}

/// A script value as the parser of the app gives it, which is what reads fields and collections.
pub fn parsed(engine: *Engine, arena: Allocator, value: Value) !json.Value {
    var out: std.Io.Writer.Allocating = .init(arena);
    try (try engine.toJson(arena, value)).writeOrdered(arena, &out.writer, true);
    return json.parse(arena, out.written(), .strict);
}

fn object(call: *Call, value: Value) !json.Object {
    return switch (try parsed(call.engine, call.arena, value)) {
        .object => |map| map,
        else => .empty,
    };
}

// Fields and collections.

/// The JSON of a field of `kind` with what `data` names, the rest as a new one has it.
fn field(call: *Call, kind: Bytes, data: Value) !Bytes {
    var source = try object(call, data);
    try source.put(call.arena, "type", .{ .string = kind });
    const made = try Field.fromJson(call.arena, .{ .object = source });
    var out: std.Io.Writer.Allocating = .init(call.arena);
    try made.write(call.arena, &out.writer);
    return out.written();
}

fn crc32(_: *Call, text: Bytes) !i64 {
    return std.hash.Crc32.hash(text);
}

fn collectionText(arena: Allocator, collection: *const Collection) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try collection.writeJson(arena, &out.writer);
    return out.written();
}

fn newCollection(call: *Call, data: Value) !Bytes {
    var made: Collection = .{};
    try made.fromJson(call.arena, State.of(call.engine).io, .{ .object = try object(call, data) });
    return collectionText(call.arena, &made);
}

pub fn inputBytes(call: *Call, value: Value) !Bytes {
    return @import("http_binds.zig").bytesOf(call.engine, call.arena, value);
}

fn collectionBytes(call: *Call, value: Value, as_string: bool) !Value {
    var made: Collection = .{};
    try made.fromJson(call.arena, State.of(call.engine).io, try call.engine.toJson(call.arena, value));
    const bytes = try collectionText(call.arena, &made);
    return if (as_string) call.engine.newString(bytes) else call.engine.newBytes(bytes);
}

fn collectionRead(call: *Call, value: Value, input: Value) !Bytes {
    var made: Collection = .{};
    const runtime = State.of(call.engine).io;
    try made.fromJson(call.arena, runtime, try call.engine.toJson(call.arena, value));
    try made.fromJson(call.arena, runtime, try json.parse(call.arena, try inputBytes(call, input), .strict));
    return collectionText(call.arena, &made);
}

fn collectionIndex(call: *Call, table: Bytes, indexes: Value, operation: Bytes, name: Bytes, unique: bool, columns: Bytes, condition: Bytes) !Value {
    var made: Collection = .{ .name = table };
    try made.indexes.appendSlice(call.arena, try texts(call.arena, try call.engine.toJson(call.arena, indexes)));
    if (std.mem.eql(u8, operation, "get")) return call.engine.newString(try made.getIndex(call.arena, name));
    if (std.mem.eql(u8, operation, "add")) {
        try made.addIndex(call.arena, name, unique, columns, condition);
    } else try made.removeIndex(call.arena, name);
    const result = try call.engine.newArray();
    errdefer call.engine.free(result);
    for (made.indexes.items, 0..) |item, i| {
        const index = std.math.cast(u32, i) orelse return error.TooLarge;
        try call.engine.setIndex(result, index, try call.engine.newString(item));
    }
    return result;
}

fn collectionJson(call: *Call, ref: Value) !Bytes {
    return collectionText(call.arena, try bindings.refOf(call.engine, ref));
}

fn collectionKey(call: *Call, ref: Value, name: Bytes) !Value {
    const collection = try bindings.refOf(call.engine, ref);
    if (std.mem.eql(u8, name, "system")) return .boolean(collection.system);
    inline for (.{ "id", "name", "type" }) |key| {
        if (std.mem.eql(u8, name, key)) return call.engine.newString(@field(collection, key));
    }
    return .undef;
}

// $dbx and the query builder. Expressions and statements come as the plain objects of js/library.js.

fn get(source: json.Value, name: Bytes) json.Value {
    return source.get(name) orelse .null;
}

fn str(source: json.Value) Bytes {
    return if (source == .string) source.string else "";
}

fn truth(source: json.Value) bool {
    return source == .bool and source.bool;
}

fn items(source: json.Value) []const json.Value {
    return if (source == .array) source.array else &.{};
}

fn texts(arena: Allocator, source: json.Value) ![]const Bytes {
    const list = items(source);
    const result = try arena.alloc(Bytes, list.len);
    for (result, list) |*to, item| to.* = str(item);
    return result;
}

/// Numbers with no fraction are integers, as goja passes them.
fn dbValue(arena: Allocator, source: json.Value) !DbValue {
    return switch (source) {
        .null => .null,
        .bool => |x| .{ .boolean = x },
        .integer => |x| .{ .integer = x },
        .float => |x| .{ .float = x },
        .string => |x| .{ .text = x },
        else => blk: {
            var out: std.Io.Writer.Allocating = .init(arena);
            try source.writeOrdered(arena, &out.writer, true);
            break :blk .{ .text = out.written() };
        },
    };
}

fn params(arena: Allocator, source: json.Value) ![]const expression.Param {
    if (source != .object) return &.{};
    const result = try arena.alloc(expression.Param, source.object.count());
    for (result, source.object.keys(), source.object.values()) |*to, name, value| to.* = .{ .name = name, .value = try dbValue(arena, value) };
    return result;
}

fn terms(arena: Allocator, source: json.Value) ![]const expression.Term {
    const list = items(source);
    const result = try arena.alloc(expression.Term, list.len);
    for (result, list) |*to, item| to.* = .{ .value = try dbValue(arena, item) };
    return result;
}

fn pointer(arena: Allocator, source: json.Value, depth: u8) anyerror!*const expression.Expression {
    const made = try arena.create(expression.Expression);
    made.* = try expressionOf(arena, source, depth) orelse .new("");
    return made;
}

/// Null for no expression. `depth` ends a script's expression that holds itself.
fn expressionOf(arena: Allocator, source: json.Value, depth: u8) anyerror!?expression.Expression {
    if (source != .object) return null;
    if (depth == 100) return error.InvalidExpression;
    const kind = str(get(source, "kind"));
    const is = struct {
        fn is(a: Bytes, b: Bytes) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    if (is(kind, "raw")) return .{ .raw = .{ .sql = str(get(source, "sql")), .params = try params(arena, get(source, "params")) } };
    if (is(kind, "hash")) {
        const data = get(source, "data");
        if (data != .object) return .{ .hash = &.{} };
        const fields = try arena.alloc(expression.Field, data.object.count());
        for (fields, data.object.keys(), data.object.values()) |*to, name, value| to.* = .{ .name = name, .term = switch (value) {
            .array => .{ .list = try terms(arena, value) },
            .object => if (value.get("kind") != null) .{ .expression = try pointer(arena, value, depth + 1) } else .{ .value = try dbValue(arena, value) },
            else => .{ .value = try dbValue(arena, value) },
        } };
        return .{ .hash = try expression.sortedByName(arena, fields) };
    }
    if (is(kind, "not")) return .{ .not = try pointer(arena, get(source, "expression"), depth + 1) };
    if (is(kind, "and") or is(kind, "or")) {
        const list = items(get(source, "list"));
        const parts = try arena.alloc(?expression.Expression, list.len);
        for (parts, list) |*to, item| to.* = try expressionOf(arena, item, depth + 1);
        return if (is(kind, "and")) .{ .all = parts } else .{ .any = parts };
    }
    if (is(kind, "in")) return .{ .in = .{ .column = str(get(source, "column")), .values = try terms(arena, get(source, "values")), .negate = truth(get(source, "negate")) } };
    if (is(kind, "like")) {
        var like: expression.Like = .{
            .column = str(get(source, "column")),
            .values = try texts(arena, get(source, "values")),
            .operator = str(get(source, "operator")),
            .either = truth(get(source, "either")),
            .left = truth(get(source, "left")),
            .right = truth(get(source, "right")),
        };
        const pairs = try texts(arena, get(source, "pairs"));
        if (pairs.len > 0) {
            const escape = try arena.alloc([2]Bytes, pairs.len / 2);
            for (escape, 0..) |*to, i| to.* = .{ pairs[2 * i], pairs[2 * i + 1] };
            like.escape = escape;
        }
        return .{ .like = like };
    }
    if (is(kind, "exists")) return .{ .exists = .{ .expression = try pointer(arena, get(source, "expression"), depth + 1), .negate = truth(get(source, "negate")) } };
    if (is(kind, "between")) return .{ .between = .{
        .column = str(get(source, "column")),
        .from = try dbValue(arena, get(source, "from")),
        .to = try dbValue(arena, get(source, "to")),
        .negate = truth(get(source, "negate")),
    } };
    return error.InvalidExpression;
}

/// The SQL of an expression and the parameters that it names.
fn buildExpression(call: *Call, source: Value) !json.Value {
    var builder: expression.Builder = .{ .arena = call.arena };
    if (try expressionOf(call.arena, try call.engine.toJson(call.arena, source), 0)) |made| try made.build(&builder);
    var named: json.Object = .empty;
    for (builder.params.keys(), builder.params.values()) |name, value| try named.put(call.arena, name, jsonOf(value));
    const result = try call.arena.alloc(json.Value, 2);
    result[0] = .{ .string = builder.sql.items };
    result[1] = .{ .object = named };
    return .{ .array = result };
}

fn jsonOf(value: DbValue) json.Value {
    return switch (value) {
        .null => .null,
        .boolean => |x| .{ .bool = x },
        .integer => |x| .{ .integer = x },
        .float => |x| .{ .float = x },
        .text, .blob => |x| .{ .string = x },
    };
}

fn selectOf(arena: Allocator, source: json.Value, named: json.Value) !query.Select {
    const joins = items(get(source, "joins"));
    const made = try arena.alloc(query.Join, joins.len);
    for (made, joins) |*to, join| to.* = .{ .type = str(get(join, "type")), .table = str(get(join, "table")), .on = try expressionOf(arena, get(join, "on"), 0) };
    const limit = get(source, "limit");
    const offset = get(source, "offset");
    return .{
        .columns = try texts(arena, get(source, "columns")),
        .distinct = truth(get(source, "distinct")),
        .from = try texts(arena, get(source, "from")),
        .joins = made,
        .where = try expressionOf(arena, get(source, "where"), 0),
        .having = try expressionOf(arena, get(source, "having"), 0),
        .group_by = try texts(arena, get(source, "groupBy")),
        .order_by = try texts(arena, get(source, "orderBy")),
        .limit = if (limit == .integer) limit.integer else -1,
        .offset = if (offset == .integer) offset.integer else 0,
        .params = try params(arena, named),
    };
}

fn compiledOf(arena: Allocator, spec: json.Value) !query.Compiled {
    const select = get(spec, "select");
    var made = if (select == .object)
        try (try selectOf(arena, select, get(spec, "params"))).build(arena)
    else
        query.raw(str(get(spec, "sql")));
    if (select != .object) try made.bind(arena, try params(arena, get(spec, "params")));
    return made.compile(arena);
}

fn querySql(call: *Call, spec: Value) !Bytes {
    return (try compiledOf(call.arena, try call.engine.toJson(call.arena, spec))).sql;
}

/// `mode`: "execute" gives [rows affected, last id]; "one" and "all" give [columns, rows]; "record" and "records" are
/// for `$app.recordQuery`.
fn runQuery(call: *Call, holder: Value, source: Value, mode: Bytes) !Value {
    const state = State.of(call.engine);
    const app = try call.engine.unwrap(state.classes.app, holder) orelse return error.InvalidExpression;
    const arena = call.arena;
    const spec = try call.engine.toJson(arena, source);
    const one = std.mem.eql(u8, mode, "one");

    if (std.mem.startsWith(u8, mode, "record")) {
        // The records live as long as the event.
        const kept = try call.engine.toJson(state.arena, source);
        const collection = try bindings.findCollection(app.*, state.arena, str(get(kept, "records")));
        const select = try selectOf(state.arena, get(kept, "select"), get(kept, "params"));
        if (mode.len == "record".len) return bindings.wrapRecord(call.engine, try record_query.one(app.*, state.arena, collection, select));
        return bindings.recordList(call.engine, try record_query.all(app.*, state.arena, collection, select));
    }

    const compiled = try compiledOf(arena, spec);
    if (std.mem.eql(u8, mode, "execute")) {
        var changes: i64 = 0;
        var last: i64 = 0;
        if (app.tx) |tx| {
            try tx.exec(compiled.sql, compiled.values);
            changes = tx.connection().changes();
            last = tx.connection().lastInsertRowId();
        } else {
            const written = try app.shared.data.write(compiled.sql, compiled.values, null);
            changes = written.changes;
            last = written.last_insert_row_id;
        }
        const result = try arena.alloc(json.Value, 2);
        result[0] = .{ .integer = changes };
        result[1] = .{ .integer = last };
        return call.engine.fromJson(.{ .array = result });
    }

    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    var rows: std.ArrayList(json.Value) = .empty;
    var names: []json.Value = &.{};
    while (try statement.step()) {
        if (names.len == 0) {
            names = try arena.alloc(json.Value, statement.columnCount());
            for (names, 0..) |*name, i| name.* = .{ .string = try arena.dupe(u8, statement.columnName(i)) };
        }
        const row = try arena.alloc(json.Value, names.len);
        for (row, 0..) |*cell, i| cell.* = switch (statement.column(i)) {
            .text, .blob => |x| .{ .string = try arena.dupe(u8, x) },
            else => |other| jsonOf(other),
        };
        try rows.append(arena, .{ .array = row });
        if (one) break;
    }
    if (one and rows.items.len == 0) return error.NoRows;
    const result = try arena.alloc(json.Value, 2);
    result[0] = .{ .array = names };
    result[1] = .{ .array = rows.items };
    return call.engine.fromJson(.{ .array = result });
}

// $security.

fn randomStringByRegex(call: *Call, pattern: Bytes) !Bytes {
    return regex.randomStringByRegex(call.arena, State.of(call.engine).io, pattern, .perl);
}

fn pseudorandom(call: *Call, length: i64, alphabet: Bytes) !Bytes {
    const size = std.math.cast(usize, @max(0, length)) orelse return error.OutOfMemory;
    if (size > 1 << 20) return error.OutOfMemory;
    const source: std.Random.IoSource = .{ .io = State.of(call.engine).io };
    const out = try call.arena.alloc(u8, size);
    try random.pseudorandomString(source.interface(), out, alphabet);
    return out;
}

fn pseudorandomString(call: *Call, length: i64) !Bytes {
    return pseudorandom(call, length, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789");
}

fn pseudorandomStringWithAlphabet(call: *Call, length: i64, alphabet: Bytes) !Bytes {
    return pseudorandom(call, length, alphabet);
}

fn seconds(call: *Call) i64 {
    return @intCast(@divFloor(std.Io.Clock.now(.real, State.of(call.engine).io).nanoseconds, std.time.ns_per_s));
}

fn parseUnverifiedJwt(call: *Call, token: Bytes) !json.Value {
    var claims: json.Object = .empty;
    _ = try jwt.parseUnverified(call.arena, token, seconds(call), &claims);
    return .{ .object = claims };
}

fn parseJwt(call: *Call, token: Bytes, key: Bytes) !json.Value {
    return .{ .object = try jwt.verify(call.arena, token, key, seconds(call)) };
}

fn createJwt(call: *Call, payload: Value, key: Bytes, duration: i64) !Bytes {
    return jwt.create(call.arena, try object(call, payload), key, seconds(call), duration);
}

fn encryptText(call: *Call, message: Bytes, key: Bytes) !Bytes {
    return encrypt.encrypt(call.arena, State.of(call.engine).io, message, key);
}

fn decryptText(call: *Call, encoded: Bytes, key: Bytes) !Bytes {
    return encrypt.decrypt(call.arena, encoded, key);
}

// BindForms.

const settings_api = @import("../../apis/settings.zig");

fn formApp(call: *Call, value: Value) !App {
    const state = State.of(call.engine);
    return (try call.engine.unwrap(state.classes.app, value) orelse return error.InvalidApp).*;
}

const Dry = struct {
    engine: *Engine,
    record: *Record,
    callback: Value,
    nested: bool,

    fn run(dry: Dry, app: App) anyerror!void {
        const db = @import("../../core/db.zig");
        const state = State.of(dry.engine);
        const arena = state.arena;
        const fresh = dry.record.isNew();
        const clone = try dry.record.clone();
        if (fresh and clone.id.len == 0) {
            const suffix = try db.generateDefaultRandomId(app.io());
            try clone.set("id", .{ .text = try arena.print("_temp_{s}", .{suffix}) });
        }
        var failure: @import("../../core/events.zig").Failure = .{};
        db.saveNoValidate(app, arena, .{ .record = clone }, &failure) catch |err| {
            const fields = clone.collection.fields.items();
            const names = try arena.alloc(Bytes, fields.len);
            for (fields, names) |*item, *name| name.* = item.name();
            const problem = db.normalizeUniqueError(arena, err, &failure, clone.collection.name, names);
            state.failure = failure;
            return bindings.raise(dry.engine, problem, try db.describe(arena, problem, failure), failure.api);
        };
        const result = dry.invoke(app, clone);
        if (!dry.nested) {
            try result;
            return error.DryRollback;
        }
        if (fresh) {
            try db.delete(app, arena, .{ .record = clone }, &failure);
        } else {
            const original = try dry.record.original();
            try db.saveNoValidate(app, arena, .{ .record = original }, &failure);
        }
        try result;
    }

    fn invoke(dry: Dry, app: App, clone: *Record) !void {
        if (dry.callback.isNil()) return;
        const engine = dry.engine;
        const class = State.of(engine).classes.app;
        const tx_object = try engine.wrapAimed(class);
        defer engine.free(tx_object);
        var tx = app;
        Engine.aim(class, tx_object, &tx);
        defer Engine.aim(class, tx_object, null);
        const record = try bindings.wrapRecord(engine, clone);
        defer engine.free(record);
        const result = try engine.call(dry.callback, .undef, &.{ tx_object, record });
        defer engine.free(result);
        try engine.rejection(result);
    }
};

fn drySubmit(call: *Call, value: Value, model: Value, callback: Value) !void {
    var app = try formApp(call, value);
    app.without_hooks = true;
    const record = try call.engine.unwrap(State.of(call.engine).classes.record, model) orelse return error.NotARecord;
    const dry: Dry = .{ .engine = call.engine, .record = record, .callback = callback, .nested = app.tx != null };
    app.runInTransaction(dry, Dry.run) catch |err| if (err != error.DryRollback) return err;
}

fn appleSecret(call: *Call, value: Value, client: Bytes, team: Bytes, key: Bytes, pem: Bytes, duration: i64) !Bytes {
    const app = try formApp(call, value);
    if (duration < 1 or duration > 15777000) return error.InvalidDuration;
    return @import("../../tools/auth/apple_secret.zig").create(call.arena, app.io(), .{
        .client_id = client, .team_id = team, .key_id = key, .private_key = pem,
        .duration = duration, .now = std.Io.Timestamp.now(app.io(), .real).toSeconds(),
    });
}

fn testStorage(call: *Call, value: Value, backups: bool) !void {
    const app = try formApp(call, value);
    const settings = app.settings();
    defer settings.release();
    const config = if (backups) settings.value.backups.s3 else settings.value.s3;
    if (!config.enabled) return bindings.raise(call.engine, error.Disabled, "S3 storage filesystem is not enabled", null);
    try settings_api.probe(app, call.arena, backups);
}

fn testMail(call: *Call, value: Value, collection: Bytes, email: Bytes, template: Bytes, submit: bool) !void {
    const app = try formApp(call, value);
    const snapshot = try app.collections();
    defer snapshot.release();
    const auth = snapshot.find(if (collection.len == 0) "_superusers" else collection);
    if (auth == null or !(auth orelse return error.InvalidCollection).isAuth() or collection.len > 255)
        return bindings.raise(call.engine, error.InvalidCollection, "collection: Must be a valid auth collection id or name.", null);
    if (email.len > 255 or !@import("../../tools/validation/is.zig").emailFormat(email))
        return bindings.raise(call.engine, error.InvalidEmail, "email: must be a valid email address.", null);
    if (submit) try settings_api.send(app, call.arena, auth orelse return error.InvalidCollection, .{
        .collection = collection, .email = email, .template = template,
    });
}

fn readValue(call: *Call, value: Value, max: i64) !Value {
    if (try @import("net_binds.zig").readValue(call, value, max)) |bytes| return call.engine.newArrayBuffer(bytes);
    if (try call.engine.unwrap(State.of(call.engine).classes.json, value)) |raw| return call.engine.newArrayBuffer(raw.text);
    return .undef;
}

fn encode(call: *Call, text: Bytes) !Value {
    return call.engine.newArrayBuffer(text);
}

// Buffer.

const Encoding = enum { utf8, hex, base64, base64url };

/// The bytes of a text in an encoding, in an ArrayBuffer. As Node, hex ends at the first pair that is none, and
/// base64 takes both alphabets, skips what is not of them and ends at "=".
fn decodeText(call: *Call, text: Bytes, encoding: Bytes) !Value {
    const kind = std.meta.stringToEnum(Encoding, encoding) orelse return error.UnknownEncoding;
    if (kind == .utf8) return call.engine.newArrayBuffer(text);
    // Both give fewer bytes than the text has.
    const out = try call.arena.alloc(u8, text.len);
    var length: usize = 0;
    if (kind == .hex) {
        var i: usize = 0;
        while (i + 1 < text.len) : (i += 2) {
            const high = std.fmt.charToDigit(text[i], 16) catch break;
            const low = std.fmt.charToDigit(text[i + 1], 16) catch break;
            out[length] = high << 4 | low;
            length += 1;
        }
    } else {
        var bits: u32 = 0;
        var count: u5 = 0;
        for (text) |char| {
            const digit: u32 = switch (char) {
                'A'...'Z' => char - 'A',
                'a'...'z' => char - 'a' + 26,
                '0'...'9' => char - '0' + 52,
                '+', '-' => 62,
                '/', '_' => 63,
                '=' => break,
                else => continue,
            };
            bits = (bits << 6 | digit) & 0xffffff;
            count += 6;
            if (count >= 8) {
                count -= 8;
                out[length] = @truncate(bits >> count);
                length += 1;
            }
        }
    }
    return call.engine.newArrayBuffer(out[0..length]);
}

/// The text of the bytes of a view or buffer.
fn encodeText(call: *Call, value: Value, encoding: Bytes) !Value {
    const kind = std.meta.stringToEnum(Encoding, encoding) orelse return error.UnknownEncoding;
    const bytes = try @import("http_binds.zig").bytesOf(call.engine, call.arena, value);
    switch (kind) {
        .utf8 => return call.engine.newString(bytes),
        .hex => {
            const out = try call.arena.alloc(u8, try std.math.mul(usize, bytes.len, 2));
            for (bytes, 0..) |byte, i| out[2 * i ..][0..2].* = std.fmt.hex(byte);
            return call.engine.newString(out);
        },
        .base64, .base64url => {
            const encoder = if (kind == .base64) std.base64.standard.Encoder else std.base64.url_safe_no_pad.Encoder;
            const out = try call.arena.alloc(u8, encoder.calcSize(bytes.len));
            return call.engine.newString(encoder.encode(out, bytes));
        },
    }
}

// $os. Paths are relative to the working directory.

fn io(call: *Call) std.Io {
    return State.of(call.engine).io;
}

fn exists(call: *Call, path: Bytes) !bool {
    _ = Dir.cwd().statFile(io(call), path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// [name, is a directory] of each entry, by name.
fn readDir(call: *Call, path: Bytes) !json.Value {
    var dir = try Dir.cwd().openDir(io(call), path, .{ .iterate = true });
    defer dir.close(io(call));
    var list: std.ArrayList(json.Value) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io(call))) |entry| {
        const pair = try call.arena.alloc(json.Value, 2);
        pair[0] = .{ .string = try call.arena.dupe(u8, entry.name) };
        pair[1] = .{ .bool = entry.kind == .directory };
        try list.append(call.arena, .{ .array = pair });
    }
    std.mem.sort(json.Value, list.items, {}, struct {
        fn less(_: void, a: json.Value, b: json.Value) bool {
            return std.mem.lessThan(u8, a.array[0].string, b.array[0].string);
        }
    }.less);
    return .{ .array = list.items };
}

/// [name, size, mode, modification time, is a directory].
fn stat(call: *Call, path: Bytes) !json.Value {
    const found = try Dir.cwd().statFile(io(call), path, .{});
    const result = try call.arena.alloc(json.Value, 5);
    var buffer: [48]u8 = undefined;
    const modified: DateTime = .{ .ns = found.mtime.nanoseconds };
    result[0] = .{ .string = std.fs.path.basename(path) };
    result[1] = .{ .integer = std.math.cast(i64, found.size) orelse std.math.maxInt(i64) };
    result[2] = .{ .integer = if (builtin.os.tag == .windows) 0 else @backingInt(found.permissions) & 0o777 };
    result[3] = .{ .string = try call.arena.dupe(u8, modified.string(&buffer)) };
    result[4] = .{ .bool = found.kind == .directory };
    return .{ .array = result };
}

fn readFile(call: *Call, path: Bytes) !Value {
    const bytes = try Dir.cwd().readFileAlloc(io(call), path, call.arena, .limited(64 << 20));
    return call.engine.newArrayBuffer(bytes);
}

fn writeFile(call: *Call, path: Bytes, data: Value, mode: i64) !void {
    const bytes: Bytes = if (data.isString()) try call.engine.string(call.arena, data) else blk: {
        const list = items(try call.engine.toJson(call.arena, data));
        const out = try call.arena.alloc(u8, list.len);
        for (out, list) |*to, item| to.* = if (item == .integer) @truncate(@as(u64, @bitCast(item.integer))) else 0;
        break :blk out;
    };
    var options: Dir.CreateFileOptions = .{};
    if (builtin.os.tag != .windows and mode != 0) options.permissions = .fromMode(@truncate(@as(u64, @bitCast(mode))));
    try Dir.cwd().writeFile(io(call), .{ .sub_path = path, .data = bytes, .flags = options });
}

/// What started the process, where the system can say.
fn args(call: *Call) !json.Value {
    const all = Dir.cwd().readFileAlloc(io(call), "/proc/self/cmdline", call.arena, .limited(1 << 20)) catch "";
    var list: std.ArrayList(json.Value) = .empty;
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all, "\x00"), 0);
    while (parts.next()) |part| if (all.len > 0) try list.append(call.arena, .{ .string = part });
    return .{ .array = list.items };
}

fn exit(_: *Call, code: i64) !void {
    std.process.exit(@truncate(@as(u64, @bitCast(code))));
}

fn environment(arena: Allocator, name: Bytes) !Bytes {
    // The environment of the process is only reachable through libc here.
    const value = std.c.getenv(try arena.dupeSentinel(u8, name, 0)) orelse return "";
    return arena.dupe(u8, std.mem.span(value));
}

fn getenv(call: *Call, name: Bytes) !Bytes {
    return environment(call.arena, name);
}

fn tempDir(call: *Call) !Bytes {
    const set = try environment(call.arena, "TMPDIR");
    return if (set.len > 0) set else "/tmp";
}

fn truncate(call: *Call, path: Bytes, size: i64) !void {
    var file = try Dir.cwd().openFile(io(call), path, .{ .mode = .read_write });
    defer file.close(io(call));
    try file.setLength(io(call), std.math.cast(u64, size) orelse return error.InvalidSize);
}

fn getwd(call: *Call) !Bytes {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    return call.arena.dupe(u8, buffer[0..try std.process.currentPath(io(call), &buffer)]);
}

fn mkdir(call: *Call, path: Bytes) !void {
    try Dir.cwd().createDir(io(call), path, .default_dir);
}

fn mkdirAll(call: *Call, path: Bytes) !void {
    try Dir.cwd().createDirPath(io(call), path);
}

fn rename(call: *Call, from: Bytes, to: Bytes) !void {
    try Dir.cwd().rename(from, Dir.cwd(), to, io(call));
}

/// A file or an empty directory.
fn remove(call: *Call, path: Bytes) !void {
    Dir.cwd().deleteFile(io(call), path) catch |err| switch (err) {
        error.IsDir => try Dir.cwd().deleteDir(io(call), path),
        else => return err,
    };
}

fn removeAll(call: *Call, path: Bytes) !void {
    try Dir.cwd().deleteTree(io(call), path);
}

/// [exit code, stdout, stderr] of a command, which is not run by a shell.
fn run(call: *Call, command: Value) !Value {
    const argv = try texts(call.arena, try call.engine.toJson(call.arena, command));
    const done = try std.process.run(call.arena, io(call), .{ .argv = argv, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(16 << 20) });
    const array = try call.engine.newArray();
    errdefer call.engine.free(array);
    const code: i64 = switch (done.term) {
        .exited => |status| status,
        else => -1,
    };
    try call.engine.setIndex(array, 0, .integer(code));
    try call.engine.setIndex(array, 1, try call.engine.newArrayBuffer(done.stdout));
    try call.engine.setIndex(array, 2, try call.engine.newArrayBuffer(done.stderr));
    return array;
}

// Time zones.

/// The files of the names that systems without the old links lack.
const old_zones = std.StaticStringMap(Bytes).initComptime(.{
    .{ "EET", "Europe/Athens" },    .{ "CET", "Europe/Brussels" }, .{ "MET", "Europe/Brussels" },
    .{ "WET", "Europe/Lisbon" },    .{ "EST", "America/Panama" },  .{ "MST", "America/Phoenix" },
    .{ "HST", "Pacific/Honolulu" },
});

/// Go's LoadLocation from the zone files of the system, in `arena`; null for an unknown name.
pub fn loadZone(arena: Allocator, system: std.Io, name: Bytes) !?cron.Zone {
    if (name.len == 0 or std.mem.eql(u8, name, "UTC")) return .utc;
    if (name[0] == '/' or name[0] == '\\' or std.mem.indexOf(u8, name, "..") != null) return null;
    for ([_]Bytes{ name, old_zones.get(name) orelse name }) |file| {
        const path = try std.fs.path.join(arena, &.{ "/usr/share/zoneinfo", file });
        const bytes = Dir.cwd().readFileAlloc(system, path, arena, .limited(1 << 20)) catch continue;
        var reader: std.Io.Reader = .fixed(bytes);
        const tz = try arena.create(std.tz.Tz);
        tz.* = std.tz.Tz.parse(arena, &reader) catch continue;
        return .{ .tz = tz };
    }
    return null;
}

/// The name of the location that `new Timezone(name)` gets: UTC for an unknown one.
fn zoneName(call: *Call, name: Bytes) !Bytes {
    if (try loadZone(call.arena, io(call), name) == null or name.len == 0) return "UTC";
    return call.arena.dupe(u8, name);
}

/// Whether a date text says its own offset.
fn hasOffset(source: Bytes) bool {
    const colon = std.mem.indexOfScalar(u8, source, ':') orelse return false;
    for (source[colon..]) |byte| if (byte == '+' or byte == '-' or std.ascii.isAlphabetic(byte)) return true;
    return false;
}

/// A date without an offset is one of the clock in `zone`; Go's time.Date for the hours that a change skips or repeats.
pub fn parseIn(source: Bytes, zone: cron.Zone) DateTime {
    var time: DateTime = .parse(source);
    if (time.isZero() or hasOffset(source)) return time;
    const local = time.unix();
    const first = zone.offset(local);
    var moved = zone.offset(local - first);
    if (moved == first) moved = first;
    return time.add(-@as(i64, moved) * std.time.ns_per_s);
}

// Record.

pub fn bindRecord(engine: *Engine, class: Engine.Class(Record)) !void {
    inline for (.{
        .{ "setEmailVisibility", R.setEmailVisibility },       .{ "validatePassword", R.validatePassword },
        .{ "setRandomPassword", R.setRandomPassword },         .{ "isSuperuser", R.isSuperuser },
        .{ "baseFilesPath", R.baseFilesPath },                 .{ "setExpand", R.setExpand },
        .{ "mergeExpand", R.mergeExpand },                     .{ "fieldsData", R.fieldsData },
        .{ "customData", R.customData },                       .{ "getGeoPoint", R.getGeoPoint },
        .{ "unmarshalJSONField", R.unmarshalJsonField },       .{ "newStaticAuthToken", R.newStaticAuthToken },
        .{ "newAuthToken", R.newAuthToken },                   .{ "newVerificationToken", R.newVerificationToken },
        .{ "newPasswordResetToken", R.newPasswordResetToken }, .{ "newEmailChangeToken", R.newEmailChangeToken },
        .{ "newFileToken", R.newFileToken },                   .{ "replaceModifiers", R.replaceModifiers },
        .{ "dbExport", R.dbExport },                           .{ "hookTags", R.hookTags },
    }) |item| try engine.method(class, item[0], item[1]);
}

const R = struct {
    fn now(call: *Call) i96 {
        return std.Io.Clock.now(.real, State.of(call.engine).io).nanoseconds;
    }
    fn setEmailVisibility(r: *Record, _: *Call, value: bool) !void {
        try r.set("emailVisibility", .{ .bool = value });
    }
    fn validatePassword(r: *Record, call: *Call, plain: Bytes) !bool {
        const value = r.getRaw("password");
        if (value != .password or value.password.hash.len == 0) return false;
        return bcrypt.verify(State.of(call.engine).io, plain, value.password.hash) catch false;
    }
    fn setRandomPassword(r: *Record, call: *Call) !Bytes {
        const plain = try r.arena.alloc(u8, 30);
        try random.randomString(State.of(call.engine).io, plain, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789");
        try r.setPassword(plain);
        try r.refreshTokenKey();
        // Without the plain text the validators of the field have nothing to check.
        const value = r.getRaw("password");
        if (value == .password) value.password.plain = "";
        return plain;
    }
    fn isSuperuser(r: *Record, _: *Call) bool {
        return superusers.isSuperuser(r);
    }
    fn baseFilesPath(r: *Record, call: *Call) !Bytes {
        return std.mem.concat(call.arena, u8, &.{ r.collection.baseFilesPath(), "/", r.id });
    }
    fn hookTags(r: *Record, call: *Call) !json.Value {
        const tags = try call.arena.alloc(json.Value, 2);
        tags[0] = .{ .string = r.collection.id };
        tags[1] = .{ .string = r.collection.name };
        return .{ .array = tags };
    }
    fn expanded(r: *Record, call: *Call, value: Value) !?Record.Expanded {
        const engine = call.engine;
        const class = State.of(engine).classes.record;
        if (try engine.unwrap(class, value)) |record| return .{ .one = record };
        const length = if (value.isObject()) try engine.length(value) else 0;
        const list = try r.arena.alloc(*Record, length);
        for (list, 0..) |*to, i| {
            const item = try engine.getIndex(value, std.math.cast(u32, i) orelse return error.TooLarge);
            defer engine.free(item);
            to.* = try engine.unwrap(class, item) orelse return null;
        }
        return if (value.isNil()) null else .{ .many = list };
    }
    fn setExpand(r: *Record, call: *Call, map: Value) !void {
        r.clearExpand();
        try mergeExpand(r, call, map);
    }
    fn mergeExpand(r: *Record, call: *Call, map: Value) !void {
        if (!map.isObject()) return;
        var added: std.StringArrayHashMapUnmanaged(Record.Expanded) = .empty;
        const names = switch (try call.engine.toJson(call.arena, map)) {
            .object => |found| found.keys(),
            else => return,
        };
        for (names) |name| {
            const value = try call.engine.get(map, name);
            defer call.engine.free(value);
            if (try expanded(r, call, value)) |item| try added.put(r.arena, try r.arena.dupe(u8, name), item);
        }
        try r.mergeExpand(added);
    }
    fn valueMap(call: *Call, r: *Record, map: anytype) !Value {
        const result = try call.engine.newObject();
        errdefer call.engine.free(result);
        for (map.keys(), map.values()) |name, value| try call.engine.set(result, name, try bindings.fromStored(call.engine, r.arena, value));
        return result;
    }
    fn fieldsData(r: *Record, call: *Call) !Value {
        const result = try call.engine.newObject();
        errdefer call.engine.free(result);
        for (r.collection.fields.items()) |*item| try call.engine.set(result, item.name(), try bindings.fromStored(call.engine, r.arena, r.getRaw(item.name())));
        return result;
    }
    fn customData(r: *Record, call: *Call) !Value {
        const map = try r.customData();
        return valueMap(call, r, map);
    }
    fn replaceModifiers(r: *Record, call: *Call, data: Value) !json.Value {
        const source = switch (try call.engine.toJson(r.arena, data)) {
            .object => |map| map,
            else => json.Object.empty,
        };
        return .{ .object = try r.replaceModifiers(source) };
    }
    fn dbExport(r: *Record, call: *Call) !Value {
        const result = try call.engine.newObject();
        errdefer call.engine.free(result);
        for (try r.dbExport()) |item| {
            if (item.term != .value) continue;
            try call.engine.set(result, item.name, try call.engine.fromJson(jsonOf(item.term.value)));
        }
        return result;
    }
    fn getGeoPoint(r: *Record, call: *Call, name: Bytes) !json.Value {
        const point = try r.getGeoPoint(name);
        var map: json.Object = .empty;
        try map.put(call.arena, "lon", .{ .float = point.lon });
        try map.put(call.arena, "lat", .{ .float = point.lat });
        return .{ .object = map };
    }
    /// Reads the JSON of a field into `target`, as `unmarshal` does.
    fn unmarshalJsonField(r: *Record, call: *Call, name: Bytes, target: Value) !void {
        const engine = call.engine;
        const source = try engine.fromJson(try json.parse(call.arena, try r.getString(name), .strict));
        defer engine.free(source);
        const global = engine.global();
        defer engine.free(global);
        const unmarshal = try engine.get(global, "unmarshal");
        defer engine.free(unmarshal);
        engine.free(try engine.call(unmarshal, .undef, &.{ source, target }));
    }
    fn newStaticAuthToken(r: *Record, call: *Call, duration: i64) !Bytes {
        return record_tokens.newStaticAuthToken(r, now(call), std.math.mul(i64, duration, std.time.ns_per_s) catch return error.InvalidDuration);
    }
    fn newAuthToken(r: *Record, call: *Call) !Bytes {
        return record_tokens.newAuthToken(r, now(call));
    }
    fn newVerificationToken(r: *Record, call: *Call) !Bytes {
        return record_tokens.newVerificationToken(r, now(call));
    }
    fn newPasswordResetToken(r: *Record, call: *Call) !Bytes {
        return record_tokens.newPasswordResetToken(r, now(call));
    }
    fn newEmailChangeToken(r: *Record, call: *Call, email: Bytes) !Bytes {
        return record_tokens.newEmailChangeToken(r, now(call), email);
    }
    fn newFileToken(r: *Record, call: *Call) !Bytes {
        return record_tokens.newFileToken(r, now(call));
    }
};
