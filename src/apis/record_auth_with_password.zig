// Ported from: apis/record_auth_with_password.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const ApiEvent = @import("ApiEvent.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const records = @import("../core/record_query.zig");
const expression = @import("../db/expression.zig");
const dbutils = @import("../tools/dbutils.zig");
const inflector = @import("../tools/inflector.zig");
const validation = @import("../tools/validation/validation.zig");
const is = @import("../tools/validation/is.zig");
const Bytes = []const u8;

const Form = struct {
    identity: Bytes = "",
    password: Bytes = "",
    /// The field to search the identity in; empty to try each.
    identity_field: Bytes = "",

    pub const form_names = .{ .identity_field = "identityField" };
    pub const json_names = .{ .identity_field = "identityField" };

    fn check(form: *const Form, arena: std.mem.Allocator, fields: []const Bytes) !validation.Errors {
        var errors: validation.Errors = .{};
        const identity = form.identity;
        try errors.field(arena, "identity", validation.required(identity.len == 0) orelse try validation.length(arena, identity.len, 1, 255));
        const password = form.password;
        try errors.field(arena, "password", validation.required(password.len == 0) orelse try validation.length(arena, password.len, 1, 255));
        const field = form.identity_field;
        try errors.field(arena, "identityField", try validation.length(arena, field.len, 1, 255) orelse validation.membership(field, fields, false));
        return errors;
    }
};

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    const config = &collection.auth.password_auth;
    if (!config.enabled) return e.forbiddenError("The collection is not configured to allow password authentication.", .none);

    var form: Form = .{};
    try auth.readForm(e, &form);
    try auth.checkForm(e, try form.check(e.arena, config.identity_fields));
    try e.set("infoContext", .{ .string = "password" });

    const found = find(a, collection, form) catch |err| return e.internalServerError("", .{ .cause = err });
    var request: events.WithPassword = .{
        .api = a,
        .collection = collection,
        .record = found,
        .identity = form.identity,
        .identity_field = form.identity_field,
        .password = form.password,
    };
    try hooks.trigger("on_record_auth_with_password_request", &request, &auth.tags(collection), finish);
}

fn find(a: *ApiEvent, collection: *const Collection, form: Form) !?*Record {
    if (form.identity_field.len != 0) return byIdentity(a, collection, form.identity_field, form.identity);
    // "email" first, as earlier versions did.
    for ([_]bool{ true, false }) |email_turn| {
        for (collection.auth.password_auth.identity_fields) |name| {
            const is_email = std.mem.eql(u8, name, "email");
            if (is_email != email_turn) continue;
            if (is_email and !is.emailFormat(form.identity)) continue;
            if (try byIdentity(a, collection, name, form.identity)) |record| return record;
        }
    }
    return null;
}

fn byIdentity(a: *ApiEvent, collection: *const Collection, field: Bytes, value: Bytes) !?*Record {
    const arena = a.event.arena;
    for (collection.auth.password_auth.identity_fields) |name| {
        if (std.mem.eql(u8, name, field)) break;
    } else return error.InvalidIdentityField;
    const index = try dbutils.findSingleColumnUniqueIndex(arena, collection.indexes.items, field) orelse return error.MissingUniqueIndex;
    const column = try inflector.columnify(arena, field);
    var select = try records.recordQuery(arena, collection);
    // A single column index has one column.
    if (std.ascii.eqlIgnoreCase(index.columns[0].collate, "nocase")) {
        select.where = .{ .raw = .{
            .sql = try arena.print("[[{s}]] = {{:identity}} COLLATE NOCASE", .{column}),
            .params = try arena.dupe(expression.Param, &.{expression.param("identity", value)}),
        } };
    } else {
        select.where = .{ .hash = try arena.dupe(expression.Field, &.{expression.field(column, value)}) };
    }
    select.limit = 1;
    return records.one(a.app, arena, collection, select) catch |err| switch (err) {
        error.NoRows => null,
        else => err,
    };
}

/// As much work as a wrong password, so that the time of the answer does not tell whether the account exists.
fn dummyCheck(a: *ApiEvent, collection: *const Collection) void {
    var select = records.recordQuery(a.event.arena, collection) catch return;
    select.limit = 1;
    const record = records.one(a.app, a.event.arena, collection, select) catch return;
    _ = auth.validPassword(a, record, "") catch return;
}

fn finish(request: *events.WithPassword) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record orelse {
        dummyCheck(a, request.collection);
        return e.badRequestError("Failed to authenticate.", .{ .text = "invalid login credentials" });
    };
    const valid = auth.validPassword(a, record, request.password) catch |err| return auth.failed(e, err);
    if (!valid) return e.badRequestError("Failed to authenticate.", .{ .text = "invalid login credentials" });
    try auth.respond(a, record, "password", .null);
}
