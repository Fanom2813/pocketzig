// Ported from: core/collection_validate.go
// Partial port of: core/validators/db.go (only UniqueId), core/validators/equal.go (only Equal)
//! What a collection must satisfy before it is saved. The keys and codes of the problems are PocketBase's.
const std = @import("std");
const validation = @import("../tools/validation/validation.zig");
const dbutils = @import("../tools/dbutils.zig");
const table = @import("../db/table.zig");
const filters = @import("../tools/search/filter.zig");
const fexpr = @import("../tools/fexpr.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const events = @import("events.zig");
const view = @import("view.zig");
const collections = @import("collections.zig");
const collection_model = @import("collection_model.zig");
const auth_options = @import("collection_model_auth_options.zig");
const fields_module = @import("field.zig");
const FieldsList = @import("fields_list.zig").FieldsList;
const RecordFieldResolver = @import("record_field_resolver.zig").RecordFieldResolver;
const RequestInfo = @import("request_info.zig");
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Errors = validation.Errors;
const Issue = validation.Error;
const Failure = validation.Failure;
const newError = validation.newError;

/// onCollectionValidate: `error.Validation` with the problems in `failure.errors`.
pub fn onCollectionValidate(app: App, arena: Allocator, collection: *Collection, failure: *events.Failure) !void {
    var original: ?*const Collection = null;
    if (!collection.isNew()) original = collections.findByNameOrId(app, arena, collection.last_saved_id) catch |err| {
        failure.message = try arena.print("failed to fetch old collection state: {s}", .{@errorName(err)});
        return err;
    };
    const errors = try run(app, arena, collection, original);
    if (errors.entries.items.len == 0) return;
    failure.errors = errors;
    return error.Validation;
}

/// newCollectionValidator(app, new, original).run(). Without an original it stands for a new collection.
/// It also sets the id of a new collection and the fields of a view, as Go does.
pub fn run(app: App, arena: Allocator, new: *Collection, original: ?*const Collection) !Errors {
    const previous = original orelse blk: {
        const fresh = try arena.create(Collection);
        fresh.* = try .init(arena, app.io(), new.type, "", "");
        break :blk fresh;
    };
    var v: Validator = .{ .app = app, .arena = arena, .new = new, .original = previous };
    // The fields may have changed since the shape was built.
    new.shape = .empty;
    new.order = &.{};
    if (previous.isNew()) try collection_model.updateGeneratedId(app, arena, new);
    if (new.isView()) {
        var ignored: events.Failure = .{};
        new.fields = .{};
        view.addViewFields(app, arena, new.view.view_query, &new.fields, &ignored) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // The check of the query reports it.
            else => {},
        };
    }

    var errors: Errors = .{};
    try errors.field(arena, "id", try v.checkId());
    if (!previous.isNew() and new.system != previous.system) try errors.field(arena, "system", newError("validation_collection_system_flag_change", "System collection state cannot be changed."));
    try errors.field(arena, "type", v.checkType());
    try errors.field(arena, "name", try v.checkName());
    if (try v.checkFields()) |problem| try errors.put(arena, "fields", problem);
    inline for (.{
        .{ "listRule", "list_rule", false }, .{ "viewRule", "view_rule", false },     .{ "createRule", "create_rule", true },
        .{ "updateRule", "update_rule", true }, .{ "deleteRule", "delete_rule", true },
    }) |item| {
        const rule: ?Bytes = @field(new, item[1]);
        const issue: ?Issue = if (item[2] and new.isView() and rule != null)
            newError("validation_nil", "must be blank")
        else
            try v.checkRule(rule orelse "") orelse v.ensureNoSystemRuleChange(rule, @field(previous, item[1]));
        try errors.field(arena, item[0], issue);
    }
    if (try v.checkIndexes()) |problem| try errors.put(arena, "indexes", problem);

    if (new.isAuth()) try auth_options.validate(&v, &errors);
    if (new.isView()) try errors.field(arena, "viewQuery", try v.checkViewQuery(new.view.view_query));
    return errors;
}

/// `{"<index>": problem}`.
fn at(arena: Allocator, index: usize, problem: Failure) !Failure {
    var errors: Errors = .{};
    try errors.put(arena, try arena.print("{d}", .{index}), problem);
    return .{ .nested = errors };
}

fn under(arena: Allocator, name: Bytes, issue: Issue) !Failure {
    var errors: Errors = .{};
    try errors.field(arena, name, issue);
    return .{ .nested = errors };
}

pub const Validator = struct {
    app: App,
    arena: Allocator,
    new: *Collection,
    original: *const Collection,

    fn checkId(v: *Validator) !?Issue {
        const id = v.new.id;
        if (validation.required(id.len == 0)) |issue| return issue;
        if (!v.original.isNew()) {
            return if (std.mem.eql(u8, id, v.original.id)) null else newError("validation_values_mismatch", "Values don't match.");
        }
        if (try validation.length(v.arena, id.len, 1, 100)) |issue| return issue;
        if (!isWord(id)) return newError("validation_match_invalid", "must be in a valid format");
        var lease = try v.app.reader();
        defer lease.release();
        const statement = try lease.connection.prepare("SELECT 1 FROM `_collections` WHERE `id` = ? LIMIT 1");
        defer statement.finish();
        try statement.bind(1, .{ .text = id });
        return if (try statement.step()) newError("validation_invalid_or_existing_id", "The model id is invalid or already exists.") else null;
    }

    fn checkType(v: *Validator) ?Issue {
        const kind = v.new.type;
        if (validation.required(kind.len == 0)) |issue| return issue;
        if (validation.membership(kind, &.{ Collection.type_base, Collection.type_auth, Collection.type_view }, false)) |issue| return issue;
        if (!v.original.isNew() and !std.mem.eql(u8, kind, v.original.type)) {
            return newError("validation_collection_type_change", "Collection type cannot be changed.");
        }
        return null;
    }

    fn checkName(v: *Validator) !?Issue {
        const name = v.new.name;
        if (validation.required(name.len == 0)) |issue| return issue;
        if (try validation.length(v.arena, name.len, 1, 255)) |issue| return issue;
        if (std.ascii.findIgnoreCase(name, "_via_") != null) return newError("validation_found_via", "The value cannot contain \"_via_\".");
        if (!isWord(name)) return newError("validation_match_invalid", "must be in a valid format");
        if (!v.original.isNew() and v.original.system and !std.mem.eql(u8, name, v.original.name)) {
            return newError("validation_collection_system_name_change", "System collection name cannot be changed.");
        }

        if (!collection_model.isNameUnique(v.app, v.arena, name, &.{v.original.id})) {
            return newError("validation_collection_name_exists", "Collection name must be unique (case insensitive).");
        }
        for (try collections.findAll(v.app, v.arena, &.{})) |c| if (std.mem.eql(u8, c.id, name)) {
            return newError("validation_collection_name_id_duplicate", "The name must not match an existing collection id.");
        };
        if (!std.mem.eql(u8, v.original.name, name) and collection_model.isNameUnique(v.app, v.arena, name, &.{})) {
            var lease = try v.app.reader();
            defer lease.release();
            if (table.exists(lease.connection, name)) {
                return newError("validation_collection_name_invalid", "The name shouldn't match with an existing internal table.");
            }
        }
        return null;
    }

    /// The checks of the fields in Go's order; the first that fails is the answer.
    fn checkFields(v: *Validator) !?Failure {
        const list = v.new.fields.items();
        if (try v.checkDuplicates()) |problem| return problem;
        if (try v.checkMinFields()) |problem| return problem;
        if (!v.new.isView()) {
            if (!v.original.isNew()) for (v.original.fields.items()) |*old| {
                if (!old.system()) continue;
                const found = v.new.fields.getById(old.id());
                if (found == null or !std.mem.eql(u8, old.name(), found.?.name())) {
                    return .{ .leaf = newError("validation_system_field_change", "System fields cannot be deleted or renamed.") };
                }
            };
            var errors: Errors = .{};
            for (list, 0..) |*f, i| {
                const old = v.original.fields.getById(f.id()) orelse continue;
                if (std.meta.activeTag(old.*) == std.meta.activeTag(f.*)) continue;
                try errors.field(v.arena, try v.arena.print("{d}", .{i}), newError("validation_field_type_change", "Field type cannot be changed."));
            }
            if (errors.filter()) |problem| return problem;
        }
        if (v.new.isAuth()) {
            var errors: Errors = .{};
            for (list, 0..) |*f, i| {
                if (!std.mem.eql(u8, f.name(), "passwordConfirm") and !std.mem.eql(u8, f.name(), "oldPassword")) continue;
                try errors.put(v.arena, try v.arena.print("{d}", .{i}), try under(v.arena, "name", newError("validation_reserved_field_name", "The field name is reserved and cannot be used.")));
            }
            if (errors.filter()) |problem| return problem;
        }
        var errors: Errors = .{};
        for (list, 0..) |*f, i| {
            const settings = try f.validateSettings(v.arena, v.app, v.new);
            if (settings.filter()) |problem| try errors.put(v.arena, try v.arena.print("{d}", .{i}), problem);
        }
        return errors.filter();
    }

    fn checkDuplicates(v: *Validator) !?Failure {
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (v.new.fields.items(), 0..) |*f, i| {
            if ((try ids.getOrPut(v.arena, f.id())).found_existing) {
                const message = try v.arena.print("Duplicated or invalid field id \"{s}\"", .{f.id()});
                return try at(v.arena, i, try under(v.arena, "id", newError("validation_duplicated_field_id", message)));
            }
            if ((try names.getOrPut(v.arena, try std.ascii.allocLowerString(v.arena, f.name()))).found_existing) {
                const issue = try newError("validation_duplicated_field_name", "Duplicated or invalid field name {{.fieldName}}")
                    .withParam(v.arena, .{ .name = "fieldName", .value = .{ .string = f.name() } });
                return try at(v.arena, i, try under(v.arena, "name", issue));
            }
        }
        return null;
    }

    fn checkMinFields(v: *Validator) !?Failure {
        const list = &v.new.fields;
        if (list.items().len == 0) return .{ .leaf = validation.err_required };
        const id = list.getByName(fields_module.name_id);
        if (id == null or id.?.* != .text or !id.?.text.primary_key) {
            return .{ .leaf = newError("validation_missing_primary_key", "Missing or invalid \"id\" PK field.") };
        }
        if (!v.new.isAuth()) return null;

        const hidden_system = newError("validation_must_be_system_and_hidden", "The field must be marked as \"System\" and \"Hidden\".");
        const system = newError("validation_must_be_system", "The field must be marked as \"System\".");
        inline for (.{
            .{ fields_module.name_password, .password, true },
            .{ fields_module.name_token_key, .text, true },
            .{ fields_module.name_email, .email, false },
            .{ fields_module.name_email_visibility, .bool, false },
            .{ fields_module.name_verified, .bool, false },
        }) |item| {
            const found = list.getByName(item[0]);
            if (found == null or std.meta.activeTag(found.?.*) != item[1]) {
                return .{ .leaf = newError("validation_missing_" ++ item[0] ++ "_field", "System \"" ++ item[0] ++ "\" field is required.") };
            }
            if (item[2]) {
                if (!found.?.hidden() or !found.?.system()) return try under(v.arena, item[0], hidden_system);
            } else if (!found.?.system()) return try under(v.arena, item[0], system);
        }
        return null;
    }

    /// Whether the rule is a filter that can be run against the new collection.
    pub fn checkRule(v: *Validator, rule: Bytes) !?Issue {
        if (rule.len == 0) return null;
        const snapshot = try v.app.collections();
        defer snapshot.release();
        var names: filters.Names = .{};
        var diagnostic: fexpr.Diagnostic = .{};
        const now: DateTime = .now(v.app.io());
        const info: RequestInfo = .{};
        var resolver: RecordFieldResolver = .{
            .arena = v.arena,
            .collections = snapshot,
            .base_collection = v.new,
            .request_info = &info,
            .allow_hidden_fields = true,
            .names = &names,
            .now = now,
        };
        _ = filters.buildExpr(rule, .{
            .arena = v.arena,
            .resolver = resolver.fieldResolver(),
            .names = &names,
            .now = now,
            .diagnostic = &diagnostic,
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            const reason = if (diagnostic.message.len > 0) diagnostic.message else @errorName(err);
            return newError("validation_invalid_rule", try std.mem.concat(v.arena, u8, &.{ "Invalid rule. Raw error: ", reason }));
        };
        return null;
    }

    pub fn ensureNoSystemRuleChange(v: *Validator, rule: ?Bytes, old: ?Bytes) ?Issue {
        if (v.original.isNew() or !v.original.system) return null;
        const same = if (rule) |new_rule| (if (old) |old_rule| std.mem.eql(u8, new_rule, old_rule) else false) else old == null;
        return if (same) null else newError("validation_collection_system_rule_change", "System collection API rule cannot be changed.");
    }

    fn checkIndexes(v: *Validator) !?Failure {
        const arena = v.arena;
        const indexes = v.new.indexes.items;
        if (v.new.isView() and indexes.len > 0) return .{ .leaf = newError("validation_indexes_not_supported", "View collections don't support indexes.") };

        var names: std.StringHashMapUnmanaged(void) = .empty;
        var definitions: std.StringHashMapUnmanaged(void) = .empty;
        for (indexes, 0..) |raw, i| {
            var parsed = try dbutils.parseIndex(arena, raw);
            parsed.table_name = "validator";
            if (!parsed.isValid()) return try at(arena, i, .{ .leaf = newError("validation_invalid_index_expression", "Invalid CREATE INDEX expression.") });
            if ((try names.getOrPut(arena, try std.ascii.allocLowerString(arena, parsed.index_name))).found_existing) {
                return try at(arena, i, .{ .leaf = newError("validation_duplicated_index_name", "The index name already exists.") });
            }
            if (try v.tableOfIndex(parsed.index_name)) |used| {
                const issue = try newError("validation_existing_index_name", "The index name is already used in {{.usedTableName}} collection.")
                    .withParam(arena, .{ .name = "usedTableName", .value = .{ .string = used } });
                return try at(arena, i, .{ .leaf = issue });
            }
            parsed.schema_name = "validator";
            parsed.index_name = "validator";
            if ((try definitions.getOrPut(arena, try parsed.build(arena))).found_existing) {
                return try at(arena, i, .{ .leaf = newError("validation_duplicated_index_definition", "The index definition already exists.") });
            }
        }

        if (!v.original.isNew()) if (try v.checkSystemIndexes()) |issue| return .{ .leaf = issue };

        if (v.new.isAuth()) for ([_]Bytes{ fields_module.name_token_key, fields_module.name_email }) |name| {
            if (try dbutils.findSingleColumnUniqueIndex(arena, indexes, name) == null) {
                const issue = try newError("validation_missing_required_unique_index", "Missing required unique index for field \"{{.fieldName}}\".")
                    .withParam(arena, .{ .name = "fieldName", .value = .{ .string = name } });
                return .{ .leaf = issue };
            }
        };
        return null;
    }

    /// The table, other than the own one, that has an index of this name.
    fn tableOfIndex(v: *Validator, index_name: Bytes) !?Bytes {
        var lease = try v.app.reader();
        defer lease.release();
        const statement = try lease.connection.prepare("SELECT `tbl_name` FROM sqlite_master WHERE `type` = 'index' " ++
            "AND LOWER(`tbl_name`) != LOWER(?) AND LOWER(`tbl_name`) != LOWER(?) AND LOWER(`name`) = LOWER(?) LIMIT 1");
        defer statement.finish();
        try statement.bindAll(&.{ .{ .text = v.original.name }, .{ .text = v.new.name }, .{ .text = index_name } });
        if (!try statement.step()) return null;
        return switch (statement.column(0)) {
            .text => |text| try v.arena.dupe(u8, text),
            else => null,
        };
    }

    /// Unique indexes on system fields must stay, apart from their collation, order and condition.
    fn checkSystemIndexes(v: *Validator) !?Issue {
        const arena = v.arena;
        next: for (v.original.indexes.items) |old_index| {
            var old = try dbutils.parseIndex(arena, old_index);
            if (!old.unique) continue;
            old.columns = try plainColumns(arena, old.columns);
            const old_text = try old.build(arena);
            for (old.columns) |column| for (v.original.fields.items()) |*f| {
                if (!f.system() or !std.ascii.eqlIgnoreCase(column.name, f.name())) continue;
                for (v.new.indexes.items) |new_index| {
                    var parsed = try dbutils.parseIndex(arena, new_index);
                    parsed.schema_name = old.schema_name;
                    parsed.index_name = old.index_name;
                    parsed.table_name = old.table_name;
                    parsed.where = old.where;
                    parsed.columns = try plainColumns(arena, parsed.columns);
                    if (std.mem.eql(u8, old_text, try parsed.build(arena))) continue :next;
                }
                return try newError("validation_invalid_unique_system_field_index", "Unique index definition on system fields ({{.fieldName}}) is invalid or missing.")
                    .withParam(arena, .{ .name = "fieldName", .value = .{ .string = f.name() } });
            };
        }
        return null;
    }

    pub fn checkFieldsForUniqueIndex(v: *Validator, names: []const Bytes) !?Issue {
        for (names) |name| {
            const issue: Issue = if (v.new.fields.getByName(name) == null)
                newError("validation_missing_field", "Invalid or missing field {{.fieldName}}")
            else if (try dbutils.findSingleColumnUniqueIndex(v.arena, v.new.indexes.items, name) == null)
                newError("validation_missing_unique_constraint", "The field {{.fieldName}} doesn't have a UNIQUE constraint.")
            else
                continue;
            return try issue.withParam(v.arena, .{ .name = "fieldName", .value = .{ .string = name } });
        }
        return null;
    }

    fn checkViewQuery(v: *Validator, select_query: Bytes) !?Issue {
        if (validation.required(select_query.len == 0)) |issue| return issue;
        var failure: events.Failure = .{};
        _ = view.dryRunView(v.app, v.arena, select_query, 10, &failure) catch |err| {
            if (err == error.OutOfMemory) return err;
            var reason: Bytes = if (failure.message.len > 0) failure.message else @errorName(err);
            reason = reason[0..@min(reason.len, 500)];
            return newError("validation_invalid_view_query", try std.mem.concat(v.arena, u8, &.{ "Invalid query - ", reason }));
        };
        return null;
    }
};

fn plainColumns(arena: Allocator, columns: []const dbutils.IndexColumn) ![]const dbutils.IndexColumn {
    const copy = try arena.dupe(dbutils.IndexColumn, columns);
    for (copy) |*column| {
        column.collate = "";
        column.sort = "";
    }
    return copy;
}

/// `^\w+$` of Go.
fn isWord(text: Bytes) bool {
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return text.len > 0;
}
