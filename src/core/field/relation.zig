// Ported from: core/field_relation.go
//! The setters with modifiers and the driver value are in core/field.zig.
const std = @import("std");
const fields = @import("../field.zig");
const expression = @import("../../db/expression.zig");
const record_query = @import("../record_query.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Relation = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    collection_id: Bytes = "",
    cascade_delete: bool = false,
    min_select: i64 = 0,
    max_select: i64 = 0,
    required: bool = false,

    pub fn columnType(f: *const Relation) Bytes {
        return if (f.max_select > 1) "JSON DEFAULT '[]' NOT NULL" else "TEXT DEFAULT '' NOT NULL";
    }

    /// One text, the last selected one, or the list of them without repetitions.
    pub fn prepareValue(f: *const Relation, arena: Allocator, raw: Value) !Value {
        const items = try raw.toStringSlice(arena);
        if (f.max_select > 1) return .{ .list = items };
        return .{ .text = if (items.len == 0) "" else items[items.len - 1] };
    }

    pub fn validateValue(f: *const Relation, app: App, record: *Record) !?validation.Error {
        const arena = record.arena;
        const ids = try record.getRaw(f.name).toStringSlice(arena);
        if (ids.len == 0) return if (f.required) validation.err_required else null;
        if (f.min_select > 0 and ids.len < f.min_select) {
            return try validation.newError("validation_not_enough_values", "Select at least {{.minSelect}}")
                .withParam(arena, .{ .name = "minSelect", .value = .{ .integer = f.min_select } });
        }
        const max_select = @max(f.max_select, 1);
        if (ids.len > max_select) {
            return try validation.newError("validation_too_many_values", "Select no more than {{.maxSelect}}")
                .withParam(arena, .{ .name = "maxSelect", .value = .{ .integer = max_select } });
        }

        const snapshot = try app.collections();
        defer snapshot.release();
        const related = snapshot.find(f.collection_id) orelse return validation.newError(
            "validation_missing_rel_collection",
            "Relation connection is missing or cannot be accessed",
        );
        const terms = try arena.alloc(expression.Term, ids.len);
        for (terms, ids) |*term, id| term.* = expression.term(id);
        // As in Go, a query that fails counts no records.
        const total = record_query.countRecords(app, arena, related, &.{.{ .in = .{ .column = "id", .values = terms } }}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => 0,
        };
        if (total != ids.len) {
            return validation.newError("validation_missing_rel_records", "Failed to find all relation records with the provided ids");
        }
        return null;
    }

    pub fn validateSettings(f: *const Relation, arena: Allocator, app: App, collection: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try errors.field(arena, "collectionId", validation.required(f.collection_id.len == 0) orelse
            try f.checkCollectionId(app, collection));
        try errors.field(arena, "minSelect", try validation.threshold(arena, f.min_select, .min, 0));
        try errors.field(arena, "maxSelect", validation.required(f.min_select > 0 and f.max_select == 0) orelse
            try validation.threshold(arena, f.max_select, .min, f.min_select));
    }

    fn checkCollectionId(f: *const Relation, app: App, collection: *const Collection) !?validation.Error {
        const snapshot = try app.collections();
        defer snapshot.release();
        if (!collection.isNew()) {
            const old = snapshot.find(collection.id) orelse return error.NoRows;
            if (old.fields.getById(f.id)) |field| {
                if (field.* == .relation and !std.mem.eql(u8, field.relation.collection_id, f.collection_id)) {
                    return validation.newError("validation_field_relation_change", "The relation collection cannot be changed.");
                }
            }
        }
        const missing = validation.newError("validation_field_relation_missing_collection", "The relation collection doesn't exist.");
        const related = snapshot.find(f.collection_id) orelse return missing;
        // A name is not enough: it must be the id.
        if (!std.mem.eql(u8, related.id, f.collection_id)) return missing;
        // Only views may have relations to views.
        if (!collection.isView() and related.isView()) {
            return validation.newError("validation_relation_field_non_view_base_collection", "Only view collections are allowed to have relations to other views.");
        }
        return null;
    }
};
