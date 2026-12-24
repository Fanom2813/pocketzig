// Ported from: core/field.go
//! A field is a tagged union with one struct for each type, in core/field/.
//! Go's optional interfaces (setter and getter finder, driver valuer, interceptor) are methods of the union.
const std = @import("std");
const json = @import("../tools/json.zig");
const validation = @import("../tools/validation/validation.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const options = @import("options.zig");
const Value = @import("value.zig").Value;
const App = @import("App.zig");
const Record = @import("Record.zig");
const Collection = @import("Collection.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const Text = @import("field/text.zig").Text;
pub const Number = @import("field/number.zig").Number;
pub const Bool = @import("field/bool.zig").Bool;
pub const Email = @import("field/email.zig").Email;
pub const Url = @import("field/url.zig").Url;
pub const Editor = @import("field/editor.zig").Editor;
pub const Date = @import("field/date.zig").Date;
pub const Autodate = @import("field/autodate.zig").Autodate;
pub const Select = @import("field/select.zig").Select;
pub const Json = @import("field/json.zig").Json;
pub const Password = @import("field/password.zig").Password;
pub const Relation = @import("field/relation.zig").Relation;
pub const File = @import("field/file.zig").File;
pub const GeoPoint = @import("field/geo_point.zig").GeoPoint;

pub const max_safe_json_int: i64 = (1 << 53) - 1;
pub const name_id = "id";
pub const name_collection_id = "collectionId";
pub const name_collection_name = "collectionName";
pub const name_expand = "expand";
pub const name_email = "email";
pub const name_email_visibility = "emailVisibility";
pub const name_verified = "verified";
pub const name_token_key = "tokenKey";
pub const name_password = "password";
/// Custom record values with this prefix are never exported.
pub const internal_prefix = "@pbInternal";

pub const Type = enum {
    text,
    number,
    bool,
    email,
    url,
    editor,
    date,
    autodate,
    select,
    json,
    password,
    relation,
    file,
    geo_point,

    pub fn name(t: Type) Bytes {
        return if (t == .geo_point) "geoPoint" else @tagName(t);
    }

    pub fn fromName(text: Bytes) ?Type {
        for (std.enums.values(Type)) |t| if (std.mem.eql(u8, t.name(), text)) return t;
        return null;
    }
};

/// What a key given to `Record.set` asks for: "name", "name+", "+name", "name-" or "name:autogenerate".
pub const Modifier = enum { set, append, prepend, subtract, autogenerate };

/// The record actions that fields take part in (Go's InterceptorAction constants).
pub const Action = enum {
    validate,
    delete,
    delete_execute,
    after_delete,
    after_delete_error,
    create,
    create_execute,
    after_create,
    after_create_error,
    update,
    update_execute,
    after_update,
    after_update_error,
};

pub const Field = union(Type) {
    text: Text,
    number: Number,
    bool: Bool,
    email: Email,
    url: Url,
    editor: Editor,
    date: Date,
    autodate: Autodate,
    select: Select,
    json: Json,
    password: Password,
    relation: Relation,
    file: File,
    geo_point: GeoPoint,

    /// A field of the type with every option at its zero value.
    pub fn init(t: Type) Field {
        return switch (t) {
            inline else => |tag| @unionInit(Field, @tagName(tag), .{}),
        };
    }

    pub fn name(field: *const Field) Bytes {
        return switch (field.*) {
            inline else => |*f| f.name,
        };
    }
    pub fn id(field: *const Field) Bytes {
        return switch (field.*) {
            inline else => |*f| f.id,
        };
    }
    pub fn system(field: *const Field) bool {
        return switch (field.*) {
            inline else => |*f| f.system,
        };
    }
    pub fn hidden(field: *const Field) bool {
        return switch (field.*) {
            inline else => |*f| f.hidden,
        };
    }
    pub fn setName(field: *Field, value: Bytes) void {
        switch (field.*) {
            inline else => |*f| f.name = value,
        }
    }
    pub fn setId(field: *Field, value: Bytes) void {
        switch (field.*) {
            inline else => |*f| f.id = value,
        }
    }
    pub fn setSystem(field: *Field, value: bool) void {
        switch (field.*) {
            inline else => |*f| f.system = value,
        }
    }
    pub fn setHidden(field: *Field, value: bool) void {
        switch (field.*) {
            inline else => |*f| f.hidden = value,
        }
    }

    pub fn isMultiple(field: *const Field) bool {
        return switch (field.*) {
            inline .select, .relation, .file => |*f| f.max_select > 1,
            else => false,
        };
    }

    pub fn columnType(field: *const Field) Bytes {
        return switch (field.*) {
            inline else => |*f| f.columnType(),
        };
    }

    /// The raw value as the field holds it. Text of `raw` is borrowed, what is converted lives in `arena`.
    pub fn prepareValue(field: *const Field, arena: Allocator, raw: Value) !Value {
        return switch (field.*) {
            inline else => |*f| f.prepareValue(arena, raw),
        };
    }

    /// The value that is stored in the database (Go's DriverValue, or the raw value).
    pub fn driverValue(field: *const Field, arena: Allocator, value: Value) !Value {
        switch (field.*) {
            .file => {
                // The names of the new files stand for them.
                const items = try value.fileItems(arena);
                const names = try arena.alloc(Bytes, items.len);
                for (names, items) |*to, item| to.* = item.fileName();
                if (field.isMultiple()) return .{ .list = names };
                return .{ .text = if (names.len == 0) "" else names[names.len - 1] };
            },
            .select, .relation => {
                const items = try value.toStringSlice(arena);
                if (field.isMultiple()) return .{ .list = items };
                return .{ .text = if (items.len == 0) "" else items[items.len - 1] };
            },
            .password => return .{ .text = switch (value) {
                .password => |p| if (p.last_error) |err| return err else p.hash,
                .text => |text| if (std.mem.startsWith(u8, text, "$2")) text else "",
                else => "",
            } },
            else => return value,
        }
    }

    /// Null when the value of the record is fine. `error.NotPorted` for the types still to be written.
    pub fn validateValue(field: *const Field, app: App, record: *Record) !?validation.Error {
        return switch (field.*) {
            inline else => |*f| f.validateValue(app, record),
        };
    }

    /// The problems of the options, keyed by their JSON names. Everything lives in `arena`.
    pub fn validateSettings(field: *const Field, arena: Allocator, app: App, collection: *const Collection) !validation.Errors {
        var errors: validation.Errors = .{};
        switch (field.*) {
            inline else => |*f| try f.validateSettings(arena, app, collection, &errors),
        }
        return errors;
    }

    /// Null when the key is not for this field.
    pub fn matchSetter(field: *const Field, key: Bytes) ?Modifier {
        const own = field.name();
        if (std.mem.eql(u8, key, own)) return .set;
        const suffix = if (key.len > own.len and std.mem.startsWith(u8, key, own)) key[own.len..] else "";
        const prefixed = key.len == own.len + 1 and key[0] == '+' and std.mem.eql(u8, key[1..], own);
        switch (field.*) {
            .number => {
                if (std.mem.eql(u8, suffix, "+")) return .append;
                if (std.mem.eql(u8, suffix, "-")) return .subtract;
            },
            .select, .relation, .file => {
                if (prefixed) return .prepend;
                if (std.mem.eql(u8, suffix, "+")) return .append;
                if (std.mem.eql(u8, suffix, "-")) return .subtract;
            },
            .text => if (std.mem.eql(u8, suffix, ":autogenerate")) return .autogenerate,
            else => {},
        }
        return null;
    }

    /// Runs the setter that `matchSetter` found. A password is hashed here, which takes a while.
    pub fn set(field: *const Field, record: *Record, modifier: Modifier, raw: Value) !void {
        const arena = record.arena;
        const own = field.name();
        switch (modifier) {
            .set => switch (field.*) {
                .autodate => {},
                .password => |*f| try f.set(record, raw),
                // A point that can not be read is Go's zero point.
                else => try record.setRaw(own, field.prepareValue(arena, raw) catch |err| switch (err) {
                    error.InvalidPoint, error.InvalidJson => Value{ .geo = .{} },
                    else => return err,
                }),
            },
            .autogenerate => try field.text.autogenerate(record, raw),
            .append, .prepend, .subtract => {
                const current = record.getRaw(own);
                if (field.* == .number) {
                    const delta = if (modifier == .subtract) -raw.toFloat() else raw.toFloat();
                    return record.setRaw(own, .{ .float = current.toFloat() + delta });
                }
                if (field.* == .file) return record.setRaw(own, try field.file.modify(arena, current, modifier, raw));
                const old = try current.toStringSlice(arena);
                const change = try raw.toStringSlice(arena);
                var items: std.ArrayList(Bytes) = .empty;
                switch (modifier) {
                    .append => for ([_][]const Bytes{ old, change }) |part| try items.appendSlice(arena, part),
                    .prepend => for ([_][]const Bytes{ change, old }) |part| try items.appendSlice(arena, part),
                    else => for (old) |item| {
                        for (change) |other| {
                            if (std.mem.eql(u8, item, other)) break;
                        } else try items.append(arena, item);
                    },
                }
                try record.setRaw(own, try field.prepareValue(arena, .{ .list = items.items }));
            },
        }
    }

    /// The part of Go's `Intercept` before the action runs.
    pub fn interceptBefore(field: *const Field, record: *Record, action: Action) !void {
        switch (field.*) {
            inline .text, .autodate, .password => |*f| try f.interceptBefore(record, action),
            else => {},
        }
    }

    /// The part of Go's `Intercept` after the action succeeded.
    pub fn interceptAfter(field: *const Field, record: *Record, action: Action) !void {
        switch (field.*) {
            .autodate => |*f| try f.interceptAfter(record, action),
            else => {},
        }
    }

    /// The options in byte order of their names, with "type", as a list of fields is written.
    pub fn write(field: *const Field, arena: Allocator, writer: *Writer) !void {
        switch (field.*) {
            inline else => |*f| {
                const T = @TypeOf(f.*);
                const type_name = std.meta.activeTag(field.*).name();
                var first = true;
                var typed = false;
                try writer.writeByte('{');
                inline for (comptime options.sortedNames(T)) |member| {
                    const key = comptime options.jsonName(member);
                    if (!typed and std.mem.lessThan(u8, "type", key)) {
                        try options.writeKey(writer, "type", &first);
                        try json.writeString(writer, type_name);
                        typed = true;
                    }
                    try options.writeKey(writer, key, &first);
                    try options.writeValue(@field(f, member), arena, writer, false);
                }
                if (!typed) {
                    try options.writeKey(writer, "type", &first);
                    try json.writeString(writer, type_name);
                }
                try writer.writeByte('}');
            },
        }
    }

    /// A field from its JSON object; "type" picks the struct. Strings borrow `source`.
    pub fn fromJson(arena: Allocator, source: json.Value) !Field {
        const type_value = source.get("type") orelse return error.UnknownFieldType;
        if (type_value != .string) return error.UnknownFieldType;
        var field: Field = .init(Type.fromName(type_value.string) orelse return error.UnknownFieldType);
        switch (field) {
            inline else => |*f| try options.read(@TypeOf(f.*), arena, f, source),
        }
        return field;
    }
};

/// The checks of the id, name and help options that every field type shares.
pub fn validateCommon(arena: Allocator, errors: *validation.Errors, field_id: Bytes, field_name: Bytes, help: ?Bytes) !void {
    try errors.field(arena, "id", validation.required(field_id.len == 0) orelse
        try validation.length(arena, field_id.len, 1, 100));
    try errors.field(arena, "name", try checkName(arena, field_name));
    if (help) |text| try errors.field(arena, "help", try validation.length(arena, text.len, 1, 300));
}

/// Go's DefaultFieldNameValidationRule.
pub fn checkName(arena: Allocator, field_name: Bytes) !?validation.Error {
    if (validation.required(field_name.len == 0)) |issue| return issue;
    if (try validation.length(arena, field_name.len, 1, 100)) |issue| return issue;
    for (field_name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') {
        return validation.newError("validation_match_invalid", "must be in a valid format");
    };
    const reserved = [_]Bytes{ "null", "true", "false", "_rowid_", name_collection_id, name_collection_name, name_expand };
    if (validation.membership(field_name, &reserved, true)) |issue| return issue;
    if (std.ascii.findIgnoreCase(field_name, "_via_") != null) {
        return validation.newError("validation_found_via", "The value cannot contain \"_via_\".");
    }
    return null;
}

pub const unsupported_value = validation.newError("validation_unsupported_value_type", "Invalid or unsupported value type.");


test {
    _ = @import("field/tests.zig");
}
