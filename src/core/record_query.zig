// Partial port of: core/record_query.go (missing: record proxies)
//! Reading records. The columns are matched to the fields once for each statement.
//! The records and their values live in `arena`; `collection` must outlive them.
const std = @import("std");
const query = @import("../db/query.zig");
const expression = @import("../db/expression.zig");
const sqlite = @import("../db/sqlite.zig");
const DbValue = @import("../db/value.zig").Value;
const inflector = @import("../tools/inflector.zig");
const dbutils = @import("../tools/dbutils.zig");
const jwt = @import("../tools/security/jwt.zig");
const fexpr = @import("../tools/fexpr.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const filters = @import("../tools/search/filter.zig");
const sorting = @import("../tools/search/sort.zig");
const fields = @import("field.zig");
const record_tokens = @import("record_tokens.zig");
const RequestInfo = @import("request_info.zig");
const Snapshot = @import("collections.zig").Snapshot;
const RecordFieldResolver = @import("record_field_resolver.zig").RecordFieldResolver;
const Value = @import("value.zig").Value;
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// RecordQuery: `SELECT name.* FROM name`, to add conditions, an order and a limit to.
pub fn recordQuery(arena: Allocator, collection: *const Collection) !query.Select {
    return .{
        .columns = try arena.dupe(Bytes, &.{try std.mem.concat(arena, u8, &.{ collection.name, ".*" })}),
        .from = try arena.dupe(Bytes, &.{collection.name}),
    };
}

/// Makes records of the rows of one statement.
pub const RowReader = struct {
    collection: *const Collection,
    /// For each field where its value comes from.
    plan: []const Source,
    /// Room for the next records, their values and their text: taken for several rows at once, twice as many each time.
    records: []Record = &.{},
    values: []Value = &.{},
    text: []u8 = &.{},
    rows: usize = 0,

    const most_rows = 32;

    const Source = struct {
        /// None when the statement does not have it.
        column: ?u32 = null,
        kind: enum {
            /// Text from the database is the value as it is.
            text,
            number,
            bool,
            other,
        },
        is_id: bool,
    };

    pub fn init(arena: Allocator, collection: *const Collection, statement: *sqlite.Statement) !RowReader {
        const list = collection.fields.items();
        const plan = try arena.alloc(Source, list.len);
        for (plan, list) |*source, *field| source.* = .{
            .kind = switch (field.*) {
                .text, .editor, .email, .url => .text,
                .number => .number,
                .bool => .bool,
                else => .other,
            },
            .is_id = std.mem.eql(u8, field.name(), "id"),
        };
        for (0..statement.columnCount()) |column| {
            // SQLite has at most 32767 columns, so the cast can not fail.
            if (collection.indexOf(statement.columnName(column))) |i| plan[i].column = @intCast(column);
        }
        return .{ .collection = collection, .plan = plan };
    }

    /// The current row, as loaded: not new, with no changes.
    pub fn read(reader: *RowReader, arena: Allocator, io: std.Io, statement: *sqlite.Statement) !*Record {
        const list = reader.collection.fields.items();
        if (reader.records.len == 0) {
            reader.rows = @min(@max(reader.rows * 2, 1), most_rows);
            reader.values = try arena.alloc(Value, list.len * reader.rows);
            reader.records = try arena.alloc(Record, reader.rows);
        }
        const values = reader.values[0..list.len];
        reader.values = reader.values[list.len..];
        const record = &reader.records[0];
        reader.records = reader.records[1..];
        record.* = .{ .arena = arena, .io = io, .collection = reader.collection, .values = values, .original_values = values };
        // The text of a row is copied into one piece of memory.
        var size: usize = 0;
        for (values, reader.plan) |*value, source| {
            value.* = if (source.column) |i| switch (statement.column(i)) {
                .text, .blob => |bytes| .{ .text = bytes },
                else => |other| .fromDb(other),
            } else .null;
            if (value.* == .text) size += value.text.len;
        }
        // Rows of one table are often about as long as each other.
        if (size > reader.text.len) reader.text = try arena.alloc(u8, size * (reader.records.len + 1));
        for (values, list, reader.plan) |*value, *field, source| {
            if (value.* == .text) {
                const copy = reader.text[0..value.text.len];
                reader.text = reader.text[copy.len..];
                @memcpy(copy, value.text);
                value.text = copy;
            }
            switch (source.kind) {
                .text => if (value.* != .text) {
                    value.* = try field.prepareValue(arena, value.*);
                },
                // Read before the assignment, which is written in place.
                .number => {
                    const number = value.toFloat();
                    value.* = .{ .float = number };
                },
                .bool => {
                    const yes = value.toBool();
                    value.* = .{ .bool = yes };
                },
                .other => value.* = try field.prepareValue(arena, value.*),
            }
            if (source.is_id) record.id = try value.toString(arena);
        }
        record.markAsNotNew();
        return record;
    }
};

/// The records of a query made by `recordQuery`.
pub fn all(app: App, arena: Allocator, collection: *const Collection, select: query.Select) ![]*Record {
    const compiled = try (try select.build(arena)).compile(arena);
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    // Built after the first step: a cached statement names the columns of an older schema until then.
    var found: ?RowReader = null;
    var records: std.ArrayList(*Record) = .empty;
    while (try statement.step()) {
        if (found == null) found = try .init(arena, collection, statement);
        try records.append(arena, try found.?.read(arena, app.io(), statement));
    }
    return records.items;
}

/// The first record; `error.NoRows` when there is none.
pub fn one(app: App, arena: Allocator, collection: *const Collection, select: query.Select) !*Record {
    var limited = select;
    limited.limit = 1;
    const records = try all(app, arena, collection, limited);
    return if (records.len > 0) records[0] else error.NoRows;
}

fn idColumn(arena: Allocator, collection: *const Collection) !Bytes {
    return std.mem.concat(arena, u8, &.{ collection.name, ".id" });
}

pub fn findRecordById(app: App, arena: Allocator, collection: *const Collection, id: Bytes) !*Record {
    var select = try recordQuery(arena, collection);
    select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(try idColumn(arena, collection), id)}) };
    return one(app, arena, collection, select);
}

/// The query of `findRecordsByIds`, to add conditions to.
pub fn byIdsQuery(arena: Allocator, collection: *const Collection, ids: []const Bytes) !query.Select {
    const terms = try arena.alloc(expression.Term, ids.len);
    for (terms, ids) |*term, id| term.* = expression.term(id);
    var select = try recordQuery(arena, collection);
    select.where = .{ .in = .{ .column = try idColumn(arena, collection), .values = terms } };
    return select;
}

pub fn findRecordsByIds(app: App, arena: Allocator, collection: *const Collection, ids: []const Bytes) ![]*Record {
    if (ids.len == 0) return &.{};
    return all(app, arena, collection, try byIdsQuery(arena, collection, ids));
}

pub fn findAllRecords(app: App, arena: Allocator, collection: *const Collection, conditions: []const expression.Expression) ![]*Record {
    var select = try recordQuery(arena, collection);
    for (conditions) |condition| try select.andWhere(arena, condition);
    return all(app, arena, collection, select);
}

/// `key` must be a field of the collection.
pub fn findFirstRecordByData(app: App, arena: Allocator, collection: *const Collection, key: Bytes, value: DbValue) !*Record {
    if (collection.indexOf(key) == null) return error.UnknownField;
    var select = try recordQuery(arena, collection);
    const column = try inflector.columnify(arena, key);
    select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(column, value)}) };
    return one(app, arena, collection, select);
}

pub fn countRecords(app: App, arena: Allocator, collection: *const Collection, conditions: []const expression.Expression) !i64 {
    var select = try recordQuery(arena, collection);
    select.columns = &.{"count(*)"};
    for (conditions) |condition| try select.andWhere(arena, condition);
    const compiled = try (try select.build(arena)).compile(arena);
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    if (!try statement.step()) return error.NoRows;
    return statement.column(0).integer;
}

pub const FilterOptions = struct {
    /// Empty takes all records.
    filter: Bytes = "",
    /// As in the API: "-created,title".
    sort: Bytes = "",
    /// Zero or less is no limit.
    limit: i64 = 0,
    offset: i64 = 0,
    /// The values of `{:name}` in the filter: untrusted input goes here, not into the text.
    params: []const filters.Replacement = &.{},
    /// Gets the reason of `error.InvalidQuery`. Its message lives in the arena.
    diagnostic: ?*fexpr.Diagnostic = null,
};

/// FindRecordsByFilter. Hidden fields can be used.
pub fn findRecordsByFilter(app: App, arena: Allocator, collection: *const Collection, options: FilterOptions) ![]*Record {
    var local: fexpr.Diagnostic = .{};
    const diagnostic = options.diagnostic orelse &local;
    const snapshot = try app.collections();
    defer snapshot.release();

    var names: filters.Names = .{};
    const now: DateTime = .now(app.io());
    var resolver: RecordFieldResolver = .{
        .arena = arena,
        .collections = snapshot,
        .base_collection = collection,
        .allow_hidden_fields = true,
        .names = &names,
        .now = now,
    };
    var select = try recordQuery(arena, collection);
    if (options.filter.len > 0) {
        try select.andWhere(arena, try filters.buildExpr(options.filter, .{
            .arena = arena,
            .resolver = resolver.fieldResolver(),
            .names = &names,
            .now = now,
            .diagnostic = diagnostic,
            .replacements = options.params,
        }));
    }
    if (options.sort.len > 0) {
        for (try sorting.parseSortFromString(arena, options.sort)) |sort_field| {
            const order = try sort_field.buildExpr(arena, resolver.fieldResolver(), diagnostic);
            if (order.len > 0) try select.andOrderBy(arena, &.{order});
        }
    }
    try resolver.updateQuery(&select, diagnostic);
    if (options.offset > 0) select.offset = options.offset;
    if (options.limit > 0) select.limit = options.limit;
    return all(app, arena, collection, select);
}

/// FindFirstRecordByFilter; `error.NoRows` when there is none.
pub fn findFirstRecordByFilter(app: App, arena: Allocator, collection: *const Collection, filter: Bytes, params: []const filters.Replacement) !*Record {
    const records = try findRecordsByFilter(app, arena, collection, .{ .filter = filter, .params = params, .limit = 1 });
    return if (records.len > 0) records[0] else error.NoRows;
}

/// FindAuthRecordByToken. An empty `valid_types` allows every type; `now` is the Unix time in seconds.
/// The record uses a collection of `snapshot`.
pub fn findAuthRecordByToken(app: App, arena: Allocator, snapshot: *const Snapshot, token: Bytes, valid_types: []const Bytes, now: i64) !*Record {
    if (token.len == 0) return error.MissingToken;
    var claims: @import("../tools/json.zig").Object = .empty;
    const parts = try jwt.parseUnverified(arena, token, now, &claims);

    var values: [3]Bytes = undefined;
    const names = [_]Bytes{ record_tokens.claim_id, record_tokens.claim_collection_id, record_tokens.claim_type };
    for (&values, names) |*value, name| {
        const claim = claims.get(name) orelse return error.InvalidTokenClaims;
        if (claim != .string or claim.string.len == 0) return error.InvalidTokenClaims;
        value.* = claim.string;
    }
    const id, const collection_id, const token_type = values;

    if (valid_types.len > 0) {
        for (valid_types) |valid| {
            if (std.mem.eql(u8, valid, token_type)) break;
        } else return error.InvalidTokenType;
    }

    const collection = snapshot.find(collection_id) orelse return error.NoRows;
    const record = try findRecordById(app, arena, collection, id);
    if (!collection.isAuth()) return error.NotAuthRecord;

    const auth = &collection.auth;
    const secret = if (std.mem.eql(u8, token_type, record_tokens.type_auth))
        auth.auth_token.secret
    else if (std.mem.eql(u8, token_type, record_tokens.type_file))
        auth.file_token.secret
    else if (std.mem.eql(u8, token_type, record_tokens.type_verification))
        auth.verification_token.secret
    else if (std.mem.eql(u8, token_type, record_tokens.type_password_reset))
        auth.password_reset_token.secret
    else if (std.mem.eql(u8, token_type, record_tokens.type_email_change))
        auth.email_change_token.secret
    else
        return error.InvalidTokenType;

    try parts.verify(claims, try std.mem.concat(arena, u8, &.{ try record.tokenKey(), secret }), now);
    return record;
}

/// FindAuthRecordByEmail. It ignores the case when the unique index of the email does.
pub fn findAuthRecordByEmail(app: App, arena: Allocator, collection: *const Collection, email: Bytes) !*Record {
    if (!collection.isAuth()) return error.NotAuthCollection;
    var select = try recordQuery(arena, collection);
    const index = try dbutils.findSingleColumnUniqueIndex(arena, collection.indexes.items, fields.name_email);
    // A single column index has one column.
    const no_case = if (index) |found| std.ascii.eqlIgnoreCase(found.columns[0].collate, "nocase") else false;
    if (no_case) {
        select.where = .{ .raw = .{
            .sql = "[[" ++ fields.name_email ++ "]] = {:email} COLLATE NOCASE",
            .params = try arena.dupe(expression.Param, &.{expression.param("email", email)}),
        } };
    } else {
        select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(fields.name_email, email)}) };
    }
    return one(app, arena, collection, select);
}

/// CanAccessRecord: whether `rule` lets the request see the record. A rule of null is for superusers only.
/// Fails for a rule that is not valid; access is then denied.
pub fn canAccessRecord(app: App, arena: Allocator, record: *const Record, info: *const RequestInfo, rule: ?Bytes) !bool {
    if (info.hasSuperuserAuth()) return true;
    const text = rule orelse return false;
    if (text.len == 0) return true;
    return matchesRule(app, arena, record, info, text);
}

/// Whether the record matches `text` for this request, with no shortcut for superusers (the MFA rule).
pub fn matchesRule(app: App, arena: Allocator, record: *const Record, info: *const RequestInfo, text: Bytes) !bool {
    const collection = record.collection;
    const snapshot = try app.collections();
    defer snapshot.release();
    var names: filters.Names = .{};
    var diagnostic: fexpr.Diagnostic = .{};
    const now: DateTime = .now(app.io());
    var resolver: RecordFieldResolver = .{
        .arena = arena,
        .collections = snapshot,
        .base_collection = collection,
        .request_info = info,
        .allow_hidden_fields = true,
        .names = &names,
        .now = now,
    };
    var select = try recordQuery(arena, collection);
    select.columns = &.{"(1)"};
    select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(try idColumn(arena, collection), record.id)}) };
    const built = try filters.buildExpr(text, .{
        .arena = arena,
        .resolver = resolver.fieldResolver(),
        .names = &names,
        .now = now,
        .diagnostic = &diagnostic,
    });
    try resolver.updateQuery(&select, &diagnostic);
    try select.andWhere(arena, built);
    select.limit = 1;

    const compiled = try (try select.build(arena)).compile(arena);
    var lease = try app.reader();
    defer lease.release();
    const statement = try lease.connection.prepare(compiled.sql);
    defer statement.finish();
    try statement.bindAll(compiled.values);
    return try statement.step();
}

test {
    _ = @import("record_query_test.zig");
}
