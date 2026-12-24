// Ported from: core/collection_validate_test.go
const std = @import("std");
const testing = std.testing;
const validation = @import("../tools/validation/validation.zig");
const events = @import("events.zig");
const db = @import("db.zig");
const collections = @import("collections.zig");
const fields = @import("field.zig");
const FieldsList = @import("fields_list.zig").FieldsList;
const App = @import("App.zig");
const Collection = @import("Collection.zig");
const TestApp = @import("test_app.zig").TestApp;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Make = *const fn (App, Allocator) anyerror!*Collection;

pub fn new(app: App, a: Allocator, kind: Bytes, name: Bytes) !*Collection {
    const c = try a.create(Collection);
    c.* = try .init(a, app.io(), kind, name, "");
    return c;
}

fn find(app: App, a: Allocator, name: Bytes) !*Collection {
    return collections.findByNameOrId(app, a, name);
}

/// TestValidationErrors: the problems are exactly of these keys.
pub fn expectKeys(errors: validation.Errors, expected: []const Bytes) !void {
    errdefer for (errors.entries.items) |entry| std.debug.print("got key {s}\n", .{entry.name});
    try testing.expectEqual(expected.len, errors.entries.items.len);
    for (expected) |key| {
        for (errors.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, key)) break;
        } else return error.TestExpectedKey;
    }
}

pub fn expectValidation(app: App, a: Allocator, c: *Collection, expected: []const Bytes) !void {
    var failure: events.Failure = .{};
    db.validate(app, a, .{ .collection = c }, &failure) catch |err| {
        if (err != error.Validation) {
            std.debug.print("{s}\n", .{failure.message});
            return err;
        }
    };
    try expectKeys(failure.errors, expected);
}

const Case = struct { name: Bytes, make: Make, keys: []const Bytes = &.{} };

pub fn runCases(comptime list: []const Case) !void {
    for (list) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var t: TestApp = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        try expectValidation(t.app, a, try case.make(t.app, a), case.keys);
    }
}

/// A new base, view or auth collection, changed by `change`.
fn created(comptime kind: Bytes, comptime name: Bytes, comptime change: fn (Allocator, *Collection) anyerror!void) Make {
    return struct {
        fn make(app: App, a: Allocator) anyerror!*Collection {
            const c = try new(app, a, kind, name);
            try change(a, c);
            return c;
        }
    }.make;
}

/// A collection of the test data, changed by `change`.
fn loaded(comptime name: Bytes, comptime change: fn (Allocator, *Collection) anyerror!void) Make {
    return struct {
        fn make(app: App, a: Allocator) anyerror!*Collection {
            const c = try find(app, a, name);
            try change(a, c);
            return c;
        }
    }.make;
}

/// demo2 saved with a system "title", then changed.
fn systemTitle(comptime change: fn (Allocator, *Collection) anyerror!void) Make {
    return struct {
        fn make(app: App, a: Allocator) anyerror!*Collection {
            const c = try find(app, a, "demo2");
            c.fields.getByName("title").?.setSystem(true);
            var failure: events.Failure = .{};
            try db.save(app, a, .{ .collection = c }, &failure);
            const saved = try find(app, a, "demo2");
            try change(a, saved);
            return saved;
        }
    }.make;
}

fn keep(_: Allocator, _: *Collection) !void {}

const invalid_rule: Bytes = "missing = '123'";

fn allRules(c: *Collection, rule: Bytes) void {
    c.list_rule = rule;
    c.view_rule = rule;
    c.create_rule = rule;
    c.update_rule = rule;
    c.delete_rule = rule;
}

fn text(name: Bytes) fields.Field {
    return .{ .text = .{ .name = name } };
}

fn idField() fields.Field {
    return .{ .text = .{ .name = "id", .primary_key = true, .required = true, .pattern = "\\w+" } };
}

fn addField(comptime field: fields.Field) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn add(a: Allocator, c: *Collection) anyerror!void {
            try c.fields.add(a, field);
        }
    }.add;
}

fn setIndexes(comptime list: []const Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(a: Allocator, c: *Collection) anyerror!void {
            c.indexes = .empty;
            try c.indexes.appendSlice(a, list);
        }
    }.set;
}

fn setName(comptime name: Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(_: Allocator, c: *Collection) anyerror!void {
            c.name = name;
        }
    }.set;
}

fn setId(comptime id: Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(_: Allocator, c: *Collection) anyerror!void {
            c.id = id;
        }
    }.set;
}

fn setType(comptime kind: Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(_: Allocator, c: *Collection) anyerror!void {
            c.type = kind;
        }
    }.set;
}

fn viewQuery(comptime select: Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(_: Allocator, c: *Collection) anyerror!void {
            c.view.view_query = select;
        }
    }.set;
}

fn replaceTitleIndex(comptime name: Bytes, comptime unique: bool, comptime columns: Bytes, comptime where: Bytes) fn (Allocator, *Collection) anyerror!void {
    return struct {
        fn set(a: Allocator, c: *Collection) anyerror!void {
            try c.removeIndex(a, "idx_unique_demo2_title");
            try c.addIndex(a, name, unique, columns, where);
        }
    }.set;
}

fn empty(_: App, a: Allocator) !*Collection {
    const c = try a.create(Collection);
    c.* = .{};
    return c;
}

fn unknownWithAllInvalid(_: App, a: Allocator) !*Collection {
    const c = try empty(undefined, a);
    c.id = "invalid_id ?!@#$";
    c.name = "invalid_name ?!@#$";
    c.type = "invalid_type";
    allRules(c, invalid_rule);
    try c.indexes.append(a, "create index '' on '' ()");
    c.view.view_query = "invalid";
    c.auth.auth_rule = invalid_rule;
    return c;
}

const invalid_index: []const Bytes = &.{"create index '' on '' ()"};

fn typeFields(a: Allocator, c: *Collection) !void {
    try setIndexes(invalid_index)(a, c);
    c.view.view_query = "invalid";
}

test "collection validation: all fields and types" { // TestCollectionValidate
    try runCases(&.{
        .{ .name = "empty collection", .make = empty, .keys = &.{ "id", "name", "type", "fields" } },
        .{ .name = "unknown type with all invalid fields", .make = unknownWithAllInvalid, .keys = &.{ "id", "name", "type", "indexes", "listRule", "viewRule", "createRule", "updateRule", "deleteRule", "fields" } },
        .{ .name = "base with invalid fields", .make = created("base", "invalid_name ?!@#$", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try typeFields(a, c);
                c.auth.auth_rule = invalid_rule;
            }
        }.f), .keys = &.{ "name", "indexes" } },
        .{ .name = "view with invalid fields", .make = created("view", "invalid_name ?!@#$", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try typeFields(a, c);
                c.auth.auth_rule = invalid_rule;
            }
        }.f), .keys = &.{ "indexes", "name", "fields", "viewQuery" } },
        .{ .name = "auth with invalid fields", .make = created("auth", "invalid_name ?!@#$", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try typeFields(a, c);
                c.auth.auth_rule = invalid_rule;
            }
        }.f), .keys = &.{ "indexes", "name", "authRule" } },
        .{ .name = "empty type", .make = created("base", "test", setType("")), .keys = &.{"type"} },
        .{ .name = "unknown type", .make = created("base", "test", setType("unknown")), .keys = &.{"type"} },
        .{ .name = "base type", .make = created("base", "test", keep) },
        .{ .name = "view type", .make = created("view", "test", viewQuery("select 1 as id")) },
        .{ .name = "auth type", .make = created("auth", "test", keep) },
        .{ .name = "changing type", .make = loaded("users", setType("base")), .keys = &.{"type"} },
    });
}

test "collection validation: system, id and name" {
    try runCases(&.{
        .{ .name = "change from system to regular", .make = loaded("_superusers", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.system = false;
            }
        }.f), .keys = &.{"system"} },
        .{ .name = "change from regular to system", .make = loaded("demo1", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.system = true;
            }
        }.f), .keys = &.{"system"} },
        .{ .name = "create system", .make = created("base", "new_system", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.system = true;
            }
        }.f) },
        .{ .name = "empty id", .make = created("base", "test", setId("")), .keys = &.{"id"} },
        .{ .name = "invalid id", .make = created("base", "test", setId("!invalid")), .keys = &.{"id"} },
        .{ .name = "existing id", .make = created("base", "test", setId("_pb_users_auth_")), .keys = &.{"id"} },
        .{ .name = "changing id", .make = loaded("demo3", setId("anything")), .keys = &.{"id"} },
        .{ .name = "valid id", .make = created("base", "test", setId("anything")) },
        .{ .name = "empty name", .make = created("base", "", setId("test")), .keys = &.{"name"} },
        .{ .name = "invalid name", .make = created("base", "!invalid", keep), .keys = &.{"name"} },
        .{ .name = "name with _via_", .make = created("base", "a_via_b", keep), .keys = &.{"name"} },
        .{ .name = "create with existing collection name", .make = created("base", "demo1", keep), .keys = &.{"name"} },
        .{ .name = "create with existing internal table name", .make = created("base", "_collections", keep), .keys = &.{"name"} },
        .{ .name = "update with existing collection name", .make = loaded("users", setName("demo1")), .keys = &.{"name"} },
        .{ .name = "update with existing internal table name", .make = loaded("users", setName("_collections")), .keys = &.{"name"} },
        .{ .name = "system collection name change", .make = loaded("_superusers", setName("superusers_new")), .keys = &.{"name"} },
        .{ .name = "create with valid name", .make = created("base", "new_col", keep) },
        .{ .name = "update with valid name", .make = loaded("demo1", setName("demo1_new")) },
    });
}

test "collection validation: rules" {
    try runCases(&.{
        .{ .name = "invalid base rules", .make = created("base", "new", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.list_rule = "!invalid";
                c.view_rule = "missing = 123";
                c.create_rule = "id = 123 && missing = 456";
                c.update_rule = "@request.body.missing:changed = false";
                c.delete_rule = "(id=123";
            }
        }.f), .keys = &.{ "listRule", "viewRule", "createRule", "updateRule", "deleteRule" } },
        .{ .name = "valid base rules", .make = created("base", "new", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try c.fields.add(a, text("f1"));
                c.list_rule = "";
                c.view_rule = "f1 = 123";
                c.create_rule = "id = 123 && f1 = 456";
                c.update_rule = "(id = 123 && @request.body.f1:changed = false)";
                c.delete_rule = "f1 = 123";
            }
        }.f) },
        .{ .name = "view with non-nil create/update/delete rules", .make = created("view", "new", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.view.view_query = "select 1 as id, 'text' as f1";
                c.list_rule = "id = 123";
                c.view_rule = "f1 = 456";
                c.create_rule = "";
                c.update_rule = "";
                c.delete_rule = "";
            }
        }.f), .keys = &.{ "createRule", "updateRule", "deleteRule" } },
        .{ .name = "view with nil create/update/delete rules", .make = created("view", "new", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.view.view_query = "select 1 as id, 'text' as f1";
                c.list_rule = "id = 1";
                c.view_rule = "f1 = 456";
            }
        }.f) },
        .{ .name = "changing api rules", .make = loaded("users", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try c.fields.add(a, text("f1"));
                c.list_rule = "id = 1";
                c.view_rule = "f1 = 456";
                c.create_rule = "id = 123 && f1 = 456";
                c.update_rule = "(id = 123)";
                c.delete_rule = "f1 = 123";
            }
        }.f) },
        .{ .name = "changing system collection api rules", .make = loaded("_superusers", struct {
            fn f(_: Allocator, c: *Collection) !void {
                allRules(c, "1 = 1");
                c.auth.manage_rule = "1 = 1";
                c.auth.auth_rule = "1 = 1";
            }
        }.f), .keys = &.{ "listRule", "viewRule", "createRule", "updateRule", "deleteRule", "manageRule", "authRule" } },
    });
}

test "collection validation: indexes" {
    try runCases(&.{
        .{ .name = "invalid index expression", .make = loaded("demo1", setIndexes(&.{ "create index invalid", "create index idx_test_demo2 on anything (text)" })), .keys = &.{"indexes"} },
        .{ .name = "index name used in other table", .make = loaded("demo1", setIndexes(&.{ "create index `idx_test_demo1` on demo1 (id)", "create index `__pb_USERS_auth__username_idx` on anything (text)" })), .keys = &.{"indexes"} },
        .{ .name = "duplicated index names", .make = loaded("demo1", setIndexes(&.{ "create index idx_test_demo1 on demo1 (id)", "create index idx_test_demo1 on anything (text)" })), .keys = &.{"indexes"} },
        .{ .name = "duplicated index definitions", .make = loaded("demo1", setIndexes(&.{ "create index idx_test_demo1 on demo1 (id)", "create index idx_test_demo2 on demo1 (id)" })), .keys = &.{"indexes"} },
        .{ .name = "try to add index to a view collection", .make = loaded("view1", setIndexes(&.{"create index idx_test_view1 on view1 (id)"})), .keys = &.{"indexes"} },
        .{ .name = "replace old with new indexes", .make = loaded("demo1", setIndexes(&.{ "create index idx_test_demo1 on demo1 (id)", "create index idx_test_demo2 on anything (text)" })) },
        .{ .name = "old + new indexes", .make = loaded("demo1", setIndexes(&.{ "CREATE INDEX `_wsmn24bux7wo113_created_idx` ON `demo1` (`created`)", "create index idx_test_demo1 on anything (id)" })) },
        .{ .name = "index for missing field", .make = loaded("demo1", setIndexes(&.{"create index idx_test_demo1 on anything (missing)"})) },
        .{ .name = "auth with missing required unique indexes", .make = created("auth", "new_auth", setIndexes(&.{})), .keys = &.{ "indexes", "passwordAuth" } },
        .{ .name = "auth with non-unique required indexes", .make = created("auth", "new_auth", setIndexes(&.{ "create index test_idx1 on new_auth (tokenKey)", "create index test_idx2 on new_auth (email)" })), .keys = &.{ "indexes", "passwordAuth" } },
        .{ .name = "auth with unique required indexes", .make = created("auth", "new_auth", setIndexes(&.{ "create unique index test_idx1 on new_auth (tokenKey)", "create unique index test_idx2 on new_auth (email)" })) },
        .{ .name = "removing index on system field", .make = systemTitle(struct {
            fn f(a: Allocator, c: *Collection) !void {
                try c.removeIndex(a, "idx_unique_demo2_title");
            }
        }.f), .keys = &.{"indexes"} },
        .{ .name = "changing partial constraint on system field", .make = systemTitle(replaceTitleIndex("idx_new_demo2_title", true, "title", "1 = 1")) },
        .{ .name = "changing sort and collate on system field", .make = systemTitle(replaceTitleIndex("idx_new_demo2_title", true, "title COLLATE test ASC", "")) },
        .{ .name = "adding new column to index on system field", .make = systemTitle(replaceTitleIndex("idx_new_title", false, "title, id", "")), .keys = &.{"indexes"} },
        .{ .name = "changing index type on system field", .make = systemTitle(replaceTitleIndex("idx_new_title", false, "title", "1=1")), .keys = &.{"indexes"} },
        .{ .name = "changing index on non-system field", .make = loaded("demo2", struct {
            fn f(a: Allocator, c: *Collection) !void {
                try c.removeIndex(a, "idx_demo2_active");
                try c.addIndex(a, "idx_demo2_active", true, "active", "1 = 1");
            }
        }.f) },
    });
}

test "collection validation: fields" {
    try runCases(&.{
        .{ .name = "empty fields", .make = created("base", "new_auth", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.fields = .{};
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "no id primary key field", .make = created("base", "new_auth", struct {
            fn f(a: Allocator, c: *Collection) !void {
                c.fields = try .init(a, &.{text("id")});
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "with id primary key field", .make = created("base", "new_auth", struct {
            fn f(a: Allocator, c: *Collection) !void {
                c.fields = try .init(a, &.{idField()});
            }
        }.f) },
        .{ .name = "duplicated field names", .make = created("base", "new_auth", struct {
            fn f(a: Allocator, c: *Collection) !void {
                c.fields = try .init(a, &.{ idField(), .{ .text = .{ .id = "f1", .name = "Test" } }, .{ .bool = .{ .id = "f2", .name = "test" } } });
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "changing field type", .make = loaded("demo1", struct {
            fn f(a: Allocator, c: *Collection) !void {
                const old = c.fields.getByName("text").?;
                try c.fields.add(a, .{ .bool = .{ .id = old.id(), .name = old.name() } });
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "renaming system field", .make = loaded("_authOrigins", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.fields.getByName("fingerprint").?.setName("fingerprint_new");
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "deleting system field", .make = loaded("_authOrigins", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.fields.removeByName("fingerprint");
            }
        }.f), .keys = &.{"fields"} },
        .{ .name = "invalid field setting", .make = created("base", "test_new", addField(.{ .text = .{ .name = "f1", .min = -10 } })), .keys = &.{"fields"} },
        .{ .name = "valid field setting", .make = created("base", "test_new", addField(.{ .text = .{ .name = "f1", .min = 10 } })) },
        .{ .name = "fields view changes should be ignored", .make = loaded("view1", struct {
            fn f(_: Allocator, c: *Collection) !void {
                c.fields = .{};
            }
        }.f) },
        .{ .name = "reserved passwordConfirm", .make = created("auth", "new_auth", addField(text("passwordConfirm"))), .keys = &.{"fields"} },
        .{ .name = "reserved oldPassword", .make = created("auth", "new_auth", addField(text("oldPassword"))), .keys = &.{"fields"} },
        .{ .name = "password as text", .make = created("auth", "new_auth", addField(.{ .text = .{ .name = "password", .system = true, .hidden = true } })), .keys = &.{"fields"} },
        .{ .name = "valid password", .make = created("auth", "new_auth", addField(.{ .password = .{ .name = "password", .system = true, .hidden = true } })) },
        .{ .name = "visible tokenKey", .make = created("auth", "new_auth", addField(.{ .text = .{ .name = "tokenKey", .system = true } })), .keys = &.{"fields"} },
        .{ .name = "valid tokenKey", .make = created("auth", "new_auth", addField(.{ .text = .{ .name = "tokenKey", .system = true, .hidden = true } })) },
        .{ .name = "email as text", .make = created("auth", "new_auth", addField(.{ .text = .{ .name = "email", .system = true } })), .keys = &.{"fields"} },
        .{ .name = "valid email", .make = created("auth", "new_auth", addField(.{ .email = .{ .name = "email", .system = true } })) },
        .{ .name = "verified as text", .make = created("auth", "new_auth", addField(.{ .text = .{ .name = "verified", .system = true } })), .keys = &.{"fields"} },
        .{ .name = "valid verified", .make = created("auth", "new_auth", addField(.{ .bool = .{ .name = "verified", .system = true } })) },
    });
}
