// Ported from: core/view.go
// Partial port of: core/collection_query.go (only normalizeViewQueryId)
//! View collections: the SQL view and the fields that its query gives. The query is SQL of a superuser.
const std = @import("std");
const query = @import("../db/query.zig");
const table = @import("../db/table.zig");
const sqlite = @import("../db/sqlite.zig");
const expression = @import("../db/expression.zig");
const random = @import("../tools/security/random.zig");
const inflector = @import("../tools/inflector.zig");
const dbutils = @import("../tools/dbutils.zig");
const Regexp = @import("../tools/regexp/Regexp.zig");
const Tokenizer = @import("../tools/tokenizer.zig").Tokenizer;
const events = @import("events.zig");
const collections = @import("collections.zig");
const record_query = @import("record_query.zig");
const fields_module = @import("field.zig");
const Field = fields_module.Field;
const FieldsList = @import("fields_list.zig").FieldsList;
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Failure = events.Failure;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Sets the message and gives the error of a query that can not be a view.
fn invalid(arena: Allocator, failure: *Failure, comptime format: []const u8, args: anytype) (Allocator.Error || error{InvalidViewQuery}) {
    failure.message = try arena.print(format, args);
    return error.InvalidViewQuery;
}

/// Runs one statement on the connection of the transaction. SQLite's message goes into `failure`.
fn execute(app: App, arena: Allocator, sql: Bytes, failure: *Failure) !void {
    const compiled = query.raw(sql).compile(arena) catch |err| {
        failure.message = @errorName(err);
        return err;
    };
    var lease = try app.reader();
    defer lease.release();
    const statement = lease.connection.prepare(compiled.sql) catch |err| {
        failure.message = try arena.dupe(u8, lease.connection.errorMessage());
        if (err == error.MultipleStatements) failure.message = "multiple statements are not supported";
        return err;
    };
    defer statement.finish();
    try statement.bindAll(compiled.values);
    while (statement.step() catch |err| {
        failure.message = try arena.dupe(u8, lease.connection.errorMessage());
        return err;
    }) {}
}

fn tableInfo(app: App, arena: Allocator, name: Bytes, failure: *Failure) ![]const table.Column {
    var lease = try app.reader();
    defer lease.release();
    return table.info(arena, lease.connection, name) catch |err| {
        failure.message = try arena.dupe(u8, lease.connection.errorMessage());
        return err;
    };
}

/// DeleteView. A missing view is fine, a table is an error.
pub fn deleteView(app: App, arena: Allocator, name: Bytes, failure: *Failure) !void {
    const Run = struct {
        arena: Allocator,
        name: Bytes,
        failure: *Failure,

        fn run(r: @This(), tx: App) anyerror!void {
            try execute(tx, r.arena, try r.arena.print("DROP VIEW IF EXISTS {{{{{s}}}}}", .{r.name}), r.failure);
        }
    };
    try app.runInTransaction(Run{ .arena = arena, .name = name, .failure = failure }, Run.run);
}

/// SaveView: creates the view anew.
pub fn saveView(app: App, arena: Allocator, name: Bytes, select_query: Bytes, failure: *Failure) !void {
    const Run = struct {
        arena: Allocator,
        name: Bytes,
        select_query: Bytes,
        failure: *Failure,

        fn run(r: @This(), tx: App) anyerror!void {
            try deleteView(tx, r.arena, r.name, r.failure);
            const select = try normalizeSelectQuery(r.arena, r.select_query, r.failure);
            const sql = try r.arena.print("CREATE VIEW {{{{{s}}}}} AS SELECT * FROM ({s})", .{ r.name, select });
            try execute(tx, r.arena, sql, r.failure);
            _ = tableInfo(tx, r.arena, r.name, r.failure) catch |err| {
                // The first error is the one to report.
                var ignored: Failure = .{};
                deleteView(tx, r.arena, r.name, &ignored) catch {};
                return err;
            };
        }
    };
    try app.runInTransaction(Run{ .arena = arena, .name = name, .select_query = select_query, .failure = failure }, Run.run);
}

fn queryTableInfo(app: App, arena: Allocator, select_query: Bytes, failure: *Failure) ![]const table.Column {
    var suffix: [6]u8 = undefined;
    const source: std.Random.IoSource = .{ .io = app.io() };
    try random.pseudorandomString(source.interface(), &suffix, random.default_alphabet);
    const Run = struct {
        arena: Allocator,
        name: Bytes,
        select_query: Bytes,
        failure: *Failure,
        out: *[]const table.Column,

        fn run(r: @This(), tx: App) anyerror!void {
            try saveView(tx, r.arena, r.name, r.select_query, r.failure);
            const info = tableInfo(tx, r.arena, r.name, r.failure);
            try deleteView(tx, r.arena, r.name, r.failure);
            r.out.* = try info;
        }
    };
    var out: []const table.Column = &.{};
    const name = try std.mem.concat(arena, u8, &.{ "_temp_", &suffix });
    try app.runInTransaction(Run{ .arena = arena, .name = name, .select_query = select_query, .failure = failure, .out = &out }, Run.run);
    return out;
}

/// CreateViewFields: the fields of a view with this query, in the order of its columns.
pub fn createViewFields(app: App, arena: Allocator, select_query: Bytes, failure: *Failure) !FieldsList {
    var result: FieldsList = .{};
    try addViewFields(app, arena, select_query, &result, failure);
    return result;
}

/// Adds them to `result`. Like Go's, the list is filled also when the only problem is that no column is the id.
pub fn addViewFields(app: App, arena: Allocator, select_query: Bytes, result: *FieldsList, failure: *Failure) !void {
    const suggested = try parseQueryToFields(app, arena, select_query, failure);
    const info = try queryTableInfo(app, arena, select_query, failure);
    var has_id = false;
    for (info) |row| {
        if (std.mem.eql(u8, row.name, fields_module.name_id)) has_id = true;
        try result.add(arena, if (suggested.get(row.name)) |found| found.field else defaultField(row.name));
    }
    if (!has_id) return invalid(arena, failure, "missing required id column (you can use `(ROW_NUMBER() OVER()) as id` if you don't have one)", .{});
}

pub const DryRun = struct { fields: FieldsList, sample: []const *Record };

/// DryRunView. A negative `sample_size` takes all rows.
pub fn dryRunView(app: App, arena: Allocator, select_query: Bytes, sample_size: i64, failure: *Failure) !DryRun {
    var select_text = try normalizeSelectQuery(arena, select_query, failure);
    const fields = try createViewFields(app, arena, select_text, failure);

    var suffix: [5]u8 = undefined;
    try random.randomString(app.io(), &suffix, random.default_alphabet);
    const name = try std.mem.concat(arena, u8, &.{ "temp_view_", &suffix });
    const temp = try arena.create(Collection);
    temp.* = try .init(arena, app.io(), Collection.type_view, name, "");
    temp.fields = fields;
    for (fields.items(), 0..) |*f, i| {
        const errors = try f.validateSettings(arena, app, temp);
        if (errors.filter() != null) return invalid(arena, failure, "invalid field \"{s}\" ({d}): {s}", .{ f.name(), i, try errors.render(arena) });
    }

    select_text = try normalizeViewQueryId(app, arena, select_text, failure);
    var records: std.ArrayList(*Record) = .empty;
    if (sample_size != 0) {
        var select = try record_query.recordQuery(arena, temp);
        select.from = try arena.dupe(Bytes, &.{try arena.print("(SELECT * FROM ({s})) as {s}", .{ select_text, name })});
        select.limit = sample_size;
        const compiled = try (try select.build(arena)).compile(arena);
        var lease = try app.reader();
        defer lease.release();
        const statement = lease.connection.prepare(compiled.sql) catch |err| {
            failure.message = try arena.print("failed to retrieve query records: {s}", .{lease.connection.errorMessage()});
            return err;
        };
        defer statement.finish();
        try statement.bindAll(compiled.values);
        // Built after the first step, which refreshes the column names of a cached statement.
        var found: ?record_query.RowReader = null;
        while (statement.step() catch |err| {
            failure.message = try arena.print("failed to retrieve query records: {s}", .{lease.connection.errorMessage()});
            return err;
        }) {
            if (found == null) found = try .init(arena, temp, statement);
            try records.append(arena, try found.?.read(arena, app.io(), statement));
        }
    }

    var ids: std.StringHashMapUnmanaged(void) = .empty;
    for (records.items) |record| {
        if (record.id.len == 0) return invalid(arena, failure, "the query could return records with empty or invalid ids", .{});
        if ((try ids.getOrPut(arena, record.id)).found_existing) {
            return invalid(arena, failure, "the query could return records with non-unique ids", .{});
        }
    }
    return .{ .fields = fields, .sample = records.items };
}

/// The query with its id column cast to text, if it is not text already.
pub fn normalizeViewQueryId(app: App, arena: Allocator, select_query: Bytes, failure: *Failure) !Bytes {
    const trimmed = trimQuery(select_query);
    for (try queryTableInfo(app, arena, trimmed, failure)) |row| {
        if (std.ascii.eqlIgnoreCase(row.name, fields_module.name_id) and std.ascii.eqlIgnoreCase(row.type, "TEXT")) return trimmed;
    }
    // Parsed from the text to keep the order of the columns.
    const parsed = try parseIdentifiers(arena, trimmed, failure);
    var columns: std.ArrayList(u8) = .empty;
    for (parsed.columns, 0..) |column, i| {
        if (i > 0) try columns.append(arena, ',');
        if (std.mem.eql(u8, column.alias, fields_module.name_id)) {
            try columns.print(arena, "CAST([[{s}]] as TEXT) [[{s}]]", .{ column.alias, column.alias });
        } else try columns.print(arena, "[[{s}]]", .{column.alias});
    }
    return arena.print("SELECT {s} FROM ({s})", .{ columns.items, trimmed });
}

/// FindRecordByViewFile: the record of the underlying collection that holds the file of a view's field.
pub fn findRecordByViewFile(app: App, arena: Allocator, view_identifier: Bytes, field_name: Bytes, filename: Bytes, failure: *Failure) !*Record {
    var view: *const Collection = try collections.findByNameOrId(app, arena, view_identifier);
    if (!view.isView()) return invalid(arena, failure, "not a view collection", .{});

    var wanted = field_name;
    var level: usize = 1;
    const found: QueryField = search: while (true) : (level += 1) {
        if (level > 5) return invalid(arena, failure, "reached the max recursion level of view collection file field queries", .{});
        const items = try parseQueryToFields(app, arena, view.view.view_query, failure);
        for (items.values()) |item| {
            const source = item.collection orelse continue;
            const original = item.original orelse continue;
            if (!std.mem.eql(u8, item.field.name(), wanted)) continue;
            if (source.isView()) {
                view = source;
                wanted = original.name();
                continue :search;
            }
            break :search item;
        }
        return invalid(arena, failure, "no query file field found", .{});
    };

    // Both are set for what the loop gives.
    const source = found.collection orelse return error.NoRows;
    const original = found.original orelse return error.NoRows;
    const column = try inflector.columnify(arena, original.name());
    var select = try record_query.recordQuery(arena, source);
    if (!original.isMultiple()) {
        try select.andWhere(arena, .{ .hash = try arena.dupe(expression.Field, &.{expression.field(column, filename)}) });
    } else {
        try select.innerJoin(arena, try arena.print("{s} as {{{{_je_file}}}}", .{try dbutils.jsonEach(arena, column)}), .{
            .hash = try arena.dupe(expression.Field, &.{expression.field("_je_file.value", filename)}),
        });
    }
    return record_query.one(app, arena, source, select);
}

fn trimQuery(text: Bytes) Bytes {
    return std.mem.trim(u8, std.mem.trim(u8, text, " \t\n\x0b\x0c\r"), ";");
}

fn normalizeSelectQuery(arena: Allocator, select_query: Bytes, failure: *Failure) !Bytes {
    const trimmed = trimQuery(select_query);
    var tokenizer: Tokenizer = try .init(arena, trimmed);
    tokenizer.separators = ";";
    // Like Go, a query that does not tokenize is left to SQLite.
    var parts: usize = 0;
    while (tokenizer.scan() catch null) |_| parts += 1;
    if (parts > 1) return invalid(arena, failure, "multiple statements are not supported", .{});
    return trimmed;
}

const QueryField = struct {
    field: Field,
    collection: ?*const Collection = null,
    /// The field of `collection` that `field` is a copy of.
    original: ?Field = null,
};

fn defaultIdField() Field {
    return .{ .text = .{
        .name = fields_module.name_id,
        .system = true,
        .required = true,
        .primary_key = true,
        .pattern = @import("field/text.zig").lowercase_id_pattern,
    } };
}

fn defaultField(name: Bytes) Field {
    if (std.mem.eql(u8, name, fields_module.name_id)) return defaultIdField();
    // The size is unused for views.
    return .{ .json = .{ .name = name, .max_size = 1 } };
}

/// The type of `cast(... as type)`, from a lower case column.
fn castType(arena: Allocator, column: Bytes) !?Bytes {
    var re = Regexp.compile(arena, "(?is)^cast\\s*\\(.*\\s+as\\s+(\\w+)\\s*\\)$") catch return error.OutOfMemory;
    var offsets: [4]usize = undefined;
    if (!try re.findSubmatch(arena, column, &offsets)) return null;
    return column[offsets[2]..offsets[3]];
}

fn castField(kind: Bytes, name: Bytes) ?Field {
    const eql = struct {
        fn any(value: Bytes, options: []const Bytes) bool {
            for (options) |option| if (std.mem.eql(u8, value, option)) return true;
            return false;
        }
    };
    if (eql.any(kind, &.{ "real", "decimal", "numeric" })) return .{ .number = .{ .name = name } };
    if (eql.any(kind, &.{ "int", "integer" })) return .{ .number = .{ .name = name, .only_int = true } };
    if (std.mem.eql(u8, kind, "text")) return .{ .text = .{ .name = name } };
    if (eql.any(kind, &.{ "boolean", "bool" })) return .{ .bool = .{ .name = name } };
    return null;
}

/// For each column of the query the field it stands for, by its alias.
fn parseQueryToFields(app: App, arena: Allocator, select_query: Bytes, failure: *Failure) !std.StringArrayHashMapUnmanaged(QueryField) {
    const parsed = try parseIdentifiers(arena, select_query, failure);
    const by_alias = try findByIdentifiers(app, arena, parsed.tables);
    const main_alias: Bytes = if (parsed.tables.len > 0) parsed.tables[0].alias else "";

    var result: std.StringArrayHashMapUnmanaged(QueryField) = .empty;
    for (parsed.columns) |column| {
        const alias = column.alias;
        if (std.mem.eql(u8, alias, "*")) {
            return invalid(arena, failure, "wildcard columns (*) are not supported - manually type the collection field names you want the view query to have", .{});
        }
        if (std.mem.eql(u8, alias, fields_module.name_id)) {
            try result.put(arena, alias, .{ .field = defaultIdField() });
            continue;
        }
        const lower = try std.ascii.allocLowerString(arena, column.original);
        if (std.mem.startsWith(u8, lower, "count(")) {
            try result.put(arena, alias, .{ .field = .{ .number = .{ .name = alias, .only_int = true } } });
            continue;
        }
        if (std.mem.startsWith(u8, lower, "total(")) {
            try result.put(arena, alias, .{ .field = .{ .number = .{ .name = alias } } });
            continue;
        }
        if (try castType(arena, lower)) |kind| if (castField(kind, alias)) |f| {
            try result.put(arena, alias, .{ .field = f });
            continue;
        };

        var parts = std.mem.splitScalar(u8, column.original, '.');
        const first = parts.first();
        const second = parts.next();
        const qualified = second != null and parts.next() == null;
        const field_name = if (qualified) second orelse first else first;
        const source = by_alias.get(if (qualified) first else main_alias) orelse {
            try result.put(arena, alias, .{ .field = defaultField(alias) });
            continue;
        };
        const original: *const Field = for (source.fields.items()) |*f| {
            if (std.ascii.eqlIgnoreCase(f.name(), field_name)) break f;
        } else {
            try result.put(arena, alias, .{ .field = defaultField(alias), .collection = source });
            continue;
        };
        if (std.ascii.eqlIgnoreCase(field_name, fields_module.name_id)) {
            try result.put(arena, alias, .{
                .field = .{ .relation = .{ .name = alias, .max_select = 1, .collection_id = source.id } },
                .collection = source,
            });
            continue;
        }
        var suffix: [4]u8 = undefined;
        const random_source: std.Random.IoSource = .{ .io = app.io() };
        try random.pseudorandomString(random_source.interface(), &suffix, random.default_alphabet);
        var copy = original.*;
        copy.setId(try std.mem.concat(arena, u8, &.{ "_clone_", &suffix }));
        copy.setName(alias);
        try result.put(arena, alias, .{ .field = copy, .collection = source, .original = original.* });
    }
    return result;
}

/// The collections of the tables, by their alias.
fn findByIdentifiers(app: App, arena: Allocator, tables: []const Identifier) !std.StringHashMapUnmanaged(*const Collection) {
    var result: std.StringHashMapUnmanaged(*const Collection) = .empty;
    if (tables.len == 0) return result;
    const all = try collections.findAll(app, arena, &.{});
    for (tables) |item| {
        if (std.mem.findScalar(u8, item.alias, '(') != null) continue; // an expression
        for (all) |c| if (std.mem.eql(u8, c.name, item.original)) try result.put(arena, item.alias, c);
    }
    return result;
}

const Identifier = struct { original: Bytes, alias: Bytes };
const Identifiers = struct { columns: []const Identifier, tables: []const Identifier };

fn replace(arena: Allocator, pattern: Bytes, input: Bytes, replacement: Bytes) !Bytes {
    var re = Regexp.compile(arena, pattern) catch return error.OutOfMemory;
    return re.replaceAll(arena, input, replacement);
}

/// The selected columns and the tables of a query, read from its text.
fn parseIdentifiers(arena: Allocator, select_query: Bytes, failure: *Failure) !Identifiers {
    var text = trimQuery(select_query);
    text = try replace(arena, "(?m)(\\/\\*[\\s\\S]*?\\*\\/)|(--.+$)", text, " ");
    text = try replace(arena, "(?im)\\s+(full\\s+outer\\s+join|left\\s+outer\\s+join|right\\s+outer\\s+join|full\\s+join|cross\\s+join|" ++
        "inner\\s+join|outer\\s+join|left\\s+join|right\\s+join|join)\\s+?", text, " __pb_join__ ");
    text = try replace(arena, "(?im)\\s+(where|group\\s+by|having|order|limit|with)\\s+?", text, " __pb_discard__ ");

    var tokenizer: Tokenizer = try .init(arena, text);
    tokenizer.separators = ", \n\t";
    tokenizer.keep_separator = true;

    const Part = enum { none, select, from, join };
    var part: Part = .none;
    var skip = false;
    var select: std.ArrayList(u8) = .empty;
    var from: std.ArrayList(u8) = .empty;
    var joins: std.ArrayList(u8) = .empty;
    while (tokenizer.scan() catch |err| return invalid(arena, failure, "{s}", .{@errorName(err)})) |token| {
        const word = try std.ascii.allocLowerString(arena, std.mem.trim(u8, token, " \t\n\x0b\x0c\r"));
        if (std.mem.eql(u8, word, "select")) {
            skip = false;
            part = .select;
        } else if (std.mem.eql(u8, word, "distinct")) {
            continue;
        } else if (std.mem.eql(u8, word, "from")) {
            skip = false;
            part = .from;
        } else if (std.mem.eql(u8, word, "__pb_join__")) {
            skip = false;
            if (part == .join) try joins.append(arena, ',');
            part = .join;
        } else if (std.mem.eql(u8, word, "__pb_discard__")) {
            skip = true;
        } else {
            if (part == .join and std.mem.eql(u8, word, "on")) skip = true;
            if (skip) continue;
            const builder = switch (part) {
                .none => continue,
                .select => &select,
                .from => &from,
                .join => &joins,
            };
            try builder.append(arena, ' ');
            try builder.appendSlice(arena, token);
        }
    }

    var tables: std.ArrayList(Identifier) = .empty;
    try extractIdentifiers(arena, from.items, &tables, failure);
    try extractIdentifiers(arena, joins.items, &tables, failure);
    var columns: std.ArrayList(Identifier) = .empty;
    try extractIdentifiers(arena, select.items, &columns, failure);
    return .{ .columns = columns.items, .tables = tables.items };
}

fn extractIdentifiers(arena: Allocator, raw: Bytes, out: *std.ArrayList(Identifier), failure: *Failure) !void {
    var list: Tokenizer = try .init(arena, raw);
    while (list.scan() catch |err| return invalid(arena, failure, "{s}", .{@errorName(err)})) |item| {
        var words: Tokenizer = try .init(arena, item);
        words.separators = " \n\t";
        var parts: [3]Bytes = undefined;
        var count: usize = 0;
        while (words.scan() catch |err| return invalid(arena, failure, "{s}", .{@errorName(err)})) |word| {
            if (count == parts.len) return invalid(arena, failure, "invalid identifier parts in \"{s}\"", .{item});
            parts[count] = word;
            count += 1;
        }
        var original: Bytes = undefined;
        var alias: Bytes = undefined;
        switch (count) {
            3 => {
                if (!std.ascii.eqlIgnoreCase(parts[1], "as")) return invalid(arena, failure, "invalid identifier part - expected \"as\", got {s}", .{parts[1]});
                original = parts[0];
                alias = parts[2];
            },
            2 => {
                original = parts[0];
                alias = parts[1];
            },
            1 => {
                original = parts[0];
                alias = if (std.mem.findScalarLast(u8, parts[0], '.')) |dot| parts[0][dot + 1 ..] else parts[0];
            },
            else => return invalid(arena, failure, "invalid identifier parts in \"{s}\"", .{item}),
        }
        try out.append(arena, .{
            .original = try trimIdentifier(arena, original, "`\"[];"),
            .alias = try trimIdentifier(arena, alias, "`\"[];'"),
        });
    }
}

fn trimIdentifier(arena: Allocator, raw: Bytes, chars: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, raw, '.');
    var first = true;
    while (parts.next()) |part| {
        if (!first) try out.append(arena, '.');
        first = false;
        try out.appendSlice(arena, std.mem.trim(u8, part, chars));
    }
    return out.items;
}
