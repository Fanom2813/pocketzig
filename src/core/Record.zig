// Partial port of: core/record_model.go (missing: the model and record hooks, onRecordValidate, onRecordSaveExecute,
// onRecordDeleteExecute and the cascade, which go with saving; FindFileFieldByFile)
// Partial port of: core/record_model_auth.go (missing: SetPassword's token refresh, ValidatePassword, the token
// makers; they go with logins)
//! A record of a collection: one value for each field, at the field's index. It lives in its arena.
//! `original` shares the memory of `values` until the first change.
const std = @import("std");
const json = @import("../tools/json.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const GeoPoint = @import("../tools/types/json.zig").GeoPoint;
const expression = @import("../db/expression.zig");
const Value = @import("value.zig").Value;
const FileItem = @import("value.zig").FileItem;
const Collection = @import("Collection.zig");
const fields = @import("field.zig");
const Field = fields.Field;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

const Record = @This();

/// `value` is what a script or a request put there without records.
pub const Expanded = union(enum) { one: *Record, many: []const *Record, value: json.Value };

arena: Allocator,
io: std.Io,
/// Must outlive the record: from a snapshot that is held, or in the arena.
collection: *const Collection,
values: []Value,
original_values: []Value,
id: Bytes = "",
last_saved_pk: Bytes = "",
/// Values under names that are no fields.
custom: std.StringArrayHashMapUnmanaged(Value) = .empty,
/// Null until something is expanded.
expanded: ?std.StringArrayHashMapUnmanaged(Expanded) = null,
/// Names that `hide` and `unhide` decided on: true is shown.
visibility: std.StringArrayHashMapUnmanaged(bool) = .empty,
/// Hidden fields are shown, unless `visibility` says otherwise.
show_hidden: bool = false,
export_custom: bool = false,
ignore_email_visibility: bool = false,
ignore_unchanged_fields: bool = false,

/// NewRecord: every field at its default.
pub fn init(arena: Allocator, io: std.Io, collection: *const Collection) !*Record {
    const list = collection.fields.items();
    const values = try arena.alloc(Value, list.len);
    for (values, list) |*value, *field| {
        value.* = if (std.mem.eql(u8, field.name(), fields.name_id))
            .{ .text = "" }
        else
            try field.prepareValue(arena, .null);
    }
    const record = try arena.create(Record);
    record.* = .{ .arena = arena, .io = io, .collection = collection, .values = values, .original_values = values };
    return record;
}

pub fn isNew(r: *const Record) bool {
    return r.last_saved_pk.len == 0;
}
pub fn markAsNew(r: *Record) void {
    r.last_saved_pk = "";
}
pub fn markAsNotNew(r: *Record) void {
    r.last_saved_pk = r.id;
}
pub fn tableName(r: *const Record) Bytes {
    return r.collection.name;
}

/// What the app does after a save or a load: not new, and the current values become the original ones.
pub fn postScan(r: *Record) !void {
    if (r.id.len == 0) return error.MissingPrimaryKey;
    r.markAsNotNew();
    const copy = try r.arena.alloc(Value, r.values.len);
    for (copy, r.collection.fields.items()) |*value, *field| value.* = r.get(field.name());
    r.original_values = copy;
}

/// The value at the index of its field.
pub fn at(r: *const Record, index: u32) Value {
    return r.values[index];
}

/// GetRaw: `.null` for an unknown name.
pub fn getRaw(r: *const Record, name: Bytes) Value {
    if (std.mem.eql(u8, name, fields.name_id)) return .{ .text = r.id };
    if (r.collection.indexOf(name)) |i| return r.values[i];
    return r.custom.get(name) orelse .null;
}

/// Sets a value as it is. Its memory must live as long as the record.
pub fn setRaw(r: *Record, name: Bytes, value: Value) !void {
    const index = r.collection.indexOf(name);
    var stored = value;
    if (std.mem.eql(u8, name, fields.name_id)) {
        r.id = try value.toString(r.arena);
        if (index == null) return;
        stored = .{ .text = r.id };
    }
    if (index) |i| try r.setAt(i, stored) else {
        // The name may be a temporary one.
        const entry = try r.custom.getOrPut(r.arena, name);
        if (!entry.found_existing) entry.key_ptr.* = try r.arena.dupe(u8, name);
        entry.value_ptr.* = stored;
    }
}

/// Does for all the records at once, in `arena`, what the first `set` does for each: the values get apart from the
/// original ones. For lists that go through hooks, which often set something.
pub fn separateValues(arena: Allocator, records: []const *Record) !void {
    var count: usize = 0;
    for (records) |r| count += r.values.len;
    var rest = try arena.alloc(Value, count);
    for (records) |r| {
        if (r.values.ptr != r.original_values.ptr) continue;
        const own = rest[0..r.values.len];
        rest = rest[own.len..];
        @memcpy(own, r.values);
        r.values = own;
    }
}

fn setAt(r: *Record, index: u32, value: Value) !void {
    if (r.values.ptr == r.original_values.ptr) r.values = try r.arena.dupe(Value, r.values);
    r.values[index] = value;
}

/// Set: through the setter of the field, also for "name+", "+name", "name-" and "name:autogenerate".
/// Other names are kept as custom values. "expand" replaces the expand with the members of an object.
pub fn set(r: *Record, key: Bytes, value: Value) !void {
    if (std.mem.eql(u8, key, fields.name_expand)) {
        r.expanded = .empty;
        if (value == .any and value.any == .object) {
            for (value.any.object.keys(), value.any.object.values()) |name, item| try r.setExpand(name, .{ .value = item });
        }
        return;
    }
    // The usual types have no setter of their own.
    if (r.collection.indexOf(key)) |i| if (!std.mem.eql(u8, key, fields.name_id) and try r.setPlain(i, value)) return;
    if (try r.setIfFieldExists(key, value) == null) try r.setRaw(key, value);
}

/// `set` for the field at `index`, which is not the id. False, with nothing done, if its type has a setter of its own.
pub fn setPlain(r: *Record, index: u32, value: Value) !bool {
    try r.setAt(index, switch (r.collection.fields.items()[index]) {
        .text, .editor, .email, .url => .{ .text = try value.toString(r.arena) },
        .number => .{ .float = value.toFloat() },
        .bool => .{ .bool = value.toBool() },
        else => return false,
    });
    return true;
}

/// The field that took the value, or null.
pub fn setIfFieldExists(r: *Record, key: Bytes, value: Value) !?*const Field {
    const field = r.collection.field(key) orelse r.modifiedField(key) orelse return null;
    try field.set(r, field.matchSetter(key).?, value);
    return field;
}

fn modifiedField(r: *const Record, key: Bytes) ?*const Field {
    if (key.len < 2) return null;
    const name = if (key[0] == '+')
        key[1..]
    else if (key[key.len - 1] == '+' or key[key.len - 1] == '-')
        key[0 .. key.len - 1]
    else
        key[0 .. std.mem.findScalar(u8, key, ':') orelse return null];
    const field = r.collection.field(name) orelse return null;
    return if (field.matchSetter(key) != null) field else null;
}

/// Get: the raw value, but the plain text of a password, its hash for "name:hash", and the new files of a file
/// field for "name:unsaved" (or the old "name:uploaded").
pub fn get(r: *const Record, key: Bytes) Value {
    if (r.collection.indexOf(key)) |i| {
        if (r.collection.fields.items()[i] == .password) return .{ .text = switch (r.values[i]) {
            .password => |p| p.plain,
            else => "",
        } };
        return if (std.mem.eql(u8, key, fields.name_id)) .{ .text = r.id } else r.values[i];
    }
    for ([_]Bytes{ ":unsaved", ":uploaded" }) |suffix| {
        if (!std.mem.endsWith(u8, key, suffix)) continue;
        const name = key[0 .. key.len - suffix.len];
        const field = r.collection.field(name) orelse continue;
        // `get` returns a plain value everywhere; without memory the list reads as empty.
        if (field.* == .file) return .{ .files = r.unsavedFiles(name) catch &.{} };
    }
    if (std.mem.endsWith(u8, key, ":hash")) {
        const name = key[0 .. key.len - ":hash".len];
        if (r.collection.field(name)) |field| if (field.* == .password) return .{ .text = switch (r.getRaw(name)) {
            .password => |p| p.hash,
            .text => |text| if (std.mem.startsWith(u8, text, "$2")) text else "",
            else => "",
        } };
    }
    return r.getRaw(key);
}

/// GetUnsavedFiles: the new files of a file field, as items that are all files.
pub fn unsavedFiles(r: *const Record, key: Bytes) ![]const FileItem {
    const suffix = ":unsaved";
    const name = if (std.mem.endsWith(u8, key, suffix)) key[0 .. key.len - suffix.len] else key;
    var result: std.ArrayList(FileItem) = .empty;
    for (try r.getRaw(name).fileItems(r.arena)) |item| {
        if (item == .file) try result.append(r.arena, item);
    }
    return result.items;
}

pub fn findFileFieldByFile(r: *const Record, filename: Bytes) !?*const Field {
    for (r.collection.fields.items()) |*field| {
        if (field.* != .file) continue;
        for (try r.getStringSlice(field.name())) |name| {
            if (std.mem.eql(u8, filename, name)) return field;
        }
    }
    return null;
}

pub fn getBool(r: *const Record, key: Bytes) bool {
    return r.get(key).toBool();
}
pub fn getString(r: *const Record, key: Bytes) !Bytes {
    return r.get(key).toString(r.arena);
}
pub fn getInt(r: *const Record, key: Bytes) i64 {
    return r.get(key).toInt();
}
pub fn getFloat(r: *const Record, key: Bytes) f64 {
    return r.get(key).toFloat();
}
pub fn getDateTime(r: *const Record, key: Bytes) !DateTime {
    return r.get(key).toDateTime(r.arena);
}
pub fn getStringSlice(r: *const Record, key: Bytes) ![]const Bytes {
    return r.get(key).toStringSlice(r.arena);
}
pub fn getGeoPoint(r: *const Record, key: Bytes) !GeoPoint {
    const value = r.get(key);
    if (value == .geo) return value.geo;
    var point: GeoPoint = .{};
    point.scan(r.arena, try value.toString(r.arena)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    return point;
}

/// The value that the field had when the record was loaded.
pub fn originalValue(r: *const Record, name: Bytes) Value {
    return r.original_values[r.collection.indexOf(name) orelse return .null];
}

/// Original: a record with the loaded values only.
pub fn original(r: *const Record) !*Record {
    const record = try r.arena.create(Record);
    const values = try r.arena.dupe(Value, r.original_values);
    record.* = .{ .arena = r.arena, .io = r.io, .collection = r.collection, .values = values, .original_values = values };
    if (r.collection.indexOf(fields.name_id)) |i| {
        record.id = try values[i].toString(r.arena);
        record.last_saved_pk = record.id;
    }
    return record;
}

/// Fresh: the original with the current field values, without custom values, flags and expand.
pub fn fresh(r: *const Record) !*Record {
    const record = try r.original();
    for (r.collection.fields.items()) |*field| try record.setRaw(field.name(), r.getRaw(field.name()));
    return record;
}

/// Clone: a copy with everything. Expanded records are shared.
pub fn clone(r: *const Record) !*Record {
    const record = try r.original();
    record.id = r.id;
    record.values = try r.arena.dupe(Value, r.values);
    record.custom = try r.custom.clone(r.arena);
    record.visibility = try r.visibility.clone(r.arena);
    if (r.expanded) |map| record.expanded = try map.clone(r.arena);
    record.show_hidden = r.show_hidden;
    record.export_custom = r.export_custom;
    record.ignore_email_visibility = r.ignore_email_visibility;
    record.ignore_unchanged_fields = r.ignore_unchanged_fields;
    return record;
}

/// Load: `set` for each member.
pub fn load(r: *Record, data: json.Object) !void {
    for (data.keys(), data.values()) |key, value| try r.set(key, .fromJson(value));
}

/// CustomData: without the internal values.
pub fn customData(r: *const Record) !std.StringArrayHashMapUnmanaged(Value) {
    var result: std.StringArrayHashMapUnmanaged(Value) = .empty;
    for (r.custom.keys(), r.custom.values()) |key, value| {
        if (!std.mem.startsWith(u8, key, fields.internal_prefix)) try result.put(r.arena, key, value);
    }
    return result;
}

pub fn setExpand(r: *Record, name: Bytes, value: Expanded) !void {
    if (r.expanded == null) r.expanded = .empty;
    try r.expanded.?.put(r.arena, name, value);
}

pub fn clearExpand(r: *Record) void {
    r.expanded = .empty;
}

pub fn expandedOne(r: *const Record, name: Bytes) ?*Record {
    const value = (r.expanded orelse return null).get(name) orelse return null;
    return switch (value) {
        .one => |record| record,
        .many => |records| if (records.len > 0) records[0] else null,
        .value => null,
    };
}

pub fn expandedAll(r: *const Record, name: Bytes) !?[]const *Record {
    const value = (r.expanded orelse return null).get(name) orelse return null;
    return switch (value) {
        .one => |record| try r.arena.dupe(*Record, &.{record}),
        .many => |records| records,
        .value => null,
    };
}

/// MergeExpand: records with a known id get their expands merged, others are added.
pub fn mergeExpand(r: *Record, other: std.StringArrayHashMapUnmanaged(Expanded)) !void {
    for (other.keys(), other.values()) |name, new| {
        const old = (if (r.expanded) |map| map.get(name) else null) orelse {
            try r.setExpand(name, new);
            continue;
        };
        if (old == .value) {
            try r.setExpand(name, new);
            continue;
        }
        if (new == .value) continue;
        var list: std.ArrayList(*Record) = .empty;
        try list.appendSlice(r.arena, switch (old) {
            .one => |*record| record[0..1],
            .many => |records| records,
            .value => unreachable,
        });
        const added: []const *Record = switch (new) {
            .one => |*record| record[0..1],
            .many => |records| records,
            .value => unreachable,
        };
        for (added) |record| {
            for (list.items) |known| {
                if (!std.mem.eql(u8, known.id, record.id)) continue;
                if (record.expanded) |map| try known.mergeExpand(map);
                break;
            } else try list.append(r.arena, record);
        }
        const many = old == .many or new == .many or list.items.len == 0;
        try r.setExpand(name, if (many) .{ .many = list.items } else .{ .one = list.items[0] });
    }
}

pub fn hide(r: *Record, names: []const Bytes) !void {
    for (names) |name| try r.visibility.put(r.arena, name, false);
}

pub fn unhide(r: *Record, names: []const Bytes) !void {
    for (names) |name| try r.visibility.put(r.arena, name, true);
}

/// `unhide` for every field.
pub fn unhideAll(r: *Record) !void {
    r.show_hidden = true;
    // What was decided before gives way, as with `unhide`.
    if (r.visibility.count() > 0) for (r.collection.fields.items()) |*field| {
        if (r.visibility.getPtr(field.name())) |visible| visible.* = true;
    };
}

fn shown(r: *const Record, name: Bytes, default: bool) bool {
    if (r.visibility.count() == 0) return default;
    return r.visibility.get(name) orelse default;
}

/// The record as the API answers it (Go's PublicExport and MarshalJSON): the keys in byte order.
pub fn writeJson(r: *const Record, writer: *Writer) anyerror!void {
    return r.writePicked(writer, null);
}

/// `writeJson` with only the members named in `only`; the same bytes as the picker gives for the whole.
pub fn writePicked(r: *const Record, writer: *Writer, only: ?[]const Bytes) anyerror!void {
    const collection = r.collection;
    const order = if (collection.order.len > 0) collection.order else try collection.exportOrder(r.arena);
    const is_auth = collection.isAuth();
    const show_email = !is_auth or r.ignore_email_visibility or r.getBool(fields.name_email_visibility);

    var extra: []const Bytes = &.{};
    if (r.export_custom and r.custom.count() > 0) {
        var names: std.ArrayList(Bytes) = .empty;
        for (r.custom.keys()) |name| {
            if (std.mem.startsWith(u8, name, fields.internal_prefix) or !r.shown(name, true)) continue;
            for ([_]Bytes{ fields.name_collection_id, fields.name_collection_name, fields.name_expand }) |meta| {
                if (std.mem.eql(u8, name, meta)) break;
            } else {
                if (is_auth and isSecret(name)) continue;
                if (!show_email and std.mem.eql(u8, name, fields.name_email)) continue;
                try names.append(r.arena, name);
            }
        }
        std.mem.sort(Bytes, names.items, {}, lessThan);
        extra = names.items;
    }

    var first = true;
    try writer.writeByte('{');
    for (order) |entry| {
        while (extra.len > 0 and lessThan({}, extra[0], entry.key)) : (extra = extra[1..]) {
            if (!isPicked(only, extra[0])) continue;
            try writeKey(writer, extra[0], &first);
            try r.writeValue(writer, r.custom.get(extra[0]).?, only != null);
        }
        if (!isPicked(only, entry.key)) continue;
        switch (entry.what) {
            .field => |i| {
                const field = &collection.fields.items()[i];
                if (!r.shown(entry.key, r.show_hidden or !field.hidden())) continue;
                if (is_auth and isSecret(entry.key)) continue;
                if (!show_email and std.mem.eql(u8, entry.key, fields.name_email)) continue;
                try writer.writeAll(entry.encoded[@intFromBool(first)..]);
                first = false;
                // A password reads differently from its raw value, and the id can be set on its own.
                const value = if (field.* == .password or std.mem.eql(u8, entry.key, fields.name_id)) r.get(entry.key) else r.values[i];
                try r.writeValue(writer, value, only != null);
            },
            .collection_id, .collection_name => {
                if (!r.shown(entry.key, true)) continue;
                try writer.writeAll(entry.encoded[@intFromBool(first)..]);
                first = false;
                try json.writeString(writer, if (entry.what == .collection_id) collection.id else collection.name);
            },
            .expand => {
                if (r.expanded == null or !r.shown(entry.key, true)) continue;
                try writer.writeAll(entry.encoded[@intFromBool(first)..]);
                first = false;
                if (only == null) {
                    try r.writeExpand(writer);
                } else {
                    var out: Writer.Allocating = .init(r.arena);
                    try r.writeExpand(&out.writer);
                    try (try json.parse(r.arena, out.written(), .{})).write(r.arena, writer);
                }
            },
        }
    }
    for (extra) |name| {
        if (!isPicked(only, name)) continue;
        try writeKey(writer, name, &first);
        try r.writeValue(writer, r.custom.get(name).?, only != null);
    }
    try writer.writeByte('}');
}

fn isPicked(only: ?[]const Bytes, name: Bytes) bool {
    for (only orelse return true) |wanted| {
        if (std.mem.eql(u8, wanted, name) or std.mem.eql(u8, wanted, "*")) return true;
    }
    return false;
}

/// The picker decodes the JSON and writes it again, which sorts members and changes some numbers.
fn writeValue(r: *const Record, writer: *Writer, value: Value, picked: bool) !void {
    if (picked) switch (value) {
        .geo, .json, .any, .file, .files => {
            var out: Writer.Allocating = .init(r.arena);
            try value.write(r.arena, &out.writer);
            return (try json.parse(r.arena, out.written(), .{})).write(r.arena, writer);
        },
        else => {},
    };
    try value.write(r.arena, writer);
}

fn writeExpand(r: *const Record, writer: *Writer) !void {
    const map = r.expanded.?;
    const names = try r.arena.dupe(Bytes, map.keys());
    std.mem.sort(Bytes, names, {}, lessThan);
    var first = true;
    try writer.writeByte('{');
    for (names) |name| {
        try writeKey(writer, name, &first);
        switch (map.get(name).?) {
            .one => |record| try record.writeJson(writer),
            .value => |v| try v.writeOrdered(r.arena, writer, true),
            .many => |records| {
                try writer.writeByte('[');
                for (records, 0..) |record, i| {
                    if (i > 0) try writer.writeByte(',');
                    try record.writeJson(writer);
                }
                try writer.writeByte(']');
            },
        }
    }
    try writer.writeByte('}');
}

fn writeKey(writer: *Writer, key: Bytes, first: *bool) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try json.writeString(writer, key);
    try writer.writeByte(':');
}

fn lessThan(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isSecret(name: Bytes) bool {
    return std.mem.eql(u8, name, fields.name_password) or std.mem.eql(u8, name, fields.name_token_key);
}

/// PublicExport as a tree, for hooks and the picker. In the record's arena.
pub fn publicExport(r: *const Record) !json.Value {
    var out: Writer.Allocating = .init(r.arena);
    try r.writeJson(&out.writer);
    return json.parse(r.arena, out.written(), .{});
}

/// ReplaceModifiers: `data` with "name+" and the like replaced by the resulting value under "name".
/// Shorter keys are applied first.
pub fn replaceModifiers(r: *const Record, data: json.Object) !json.Object {
    if (data.count() == 0) return data;
    var result = try data.clone(r.arena);
    const copy = try r.fresh();
    const keys = try r.arena.dupe(Bytes, data.keys());
    std.mem.sort(Bytes, keys, {}, struct {
        fn shorter(_: void, a: Bytes, b: Bytes) bool {
            return a.len < b.len;
        }
    }.shorter);
    for (keys) |key| {
        const field = try copy.setIfFieldExists(key, .fromJson(data.get(key).?)) orelse continue;
        _ = result.orderedRemove(key);
        try result.put(r.arena, field.name(), try copy.get(field.name()).toJson(r.arena));
    }
    return result;
}

/// DBExport: the columns to write. With `ignore_unchanged_fields` a saved record leaves out what did not change.
pub fn dbExport(r: *const Record) ![]const expression.Field {
    var result: std.ArrayList(expression.Field) = .empty;
    const compare = !r.isNew() and r.ignore_unchanged_fields;
    const old = if (compare) try r.original() else null;
    for (r.collection.fields.items()) |*field| {
        const name = field.name();
        const value = try field.driverValue(r.arena, r.getRaw(name));
        if (old) |before| {
            if (!std.mem.eql(u8, name, fields.name_id) and value.eql(try field.driverValue(r.arena, before.getRaw(name)))) continue;
        }
        try result.append(r.arena, .{ .name = name, .term = .{ .value = try value.toDb(r.arena) } });
    }
    return result.items;
}

/// The field interceptors around an action of the record.
pub fn interceptBefore(r: *Record, action: fields.Action) !void {
    for (r.collection.fields.items()) |*field| try field.interceptBefore(r, action);
}
pub fn interceptAfter(r: *Record, action: fields.Action) !void {
    for (r.collection.fields.items()) |*field| try field.interceptAfter(r, action);
}

// The auth getters and setters of record_model_auth.go.
pub fn email(r: *const Record) !Bytes {
    return r.getString(fields.name_email);
}
pub fn setEmail(r: *Record, value: Bytes) !void {
    try r.set(fields.name_email, .{ .text = value });
}
pub fn verified(r: *const Record) bool {
    return r.getBool(fields.name_verified);
}
pub fn setVerified(r: *Record, value: bool) !void {
    try r.set(fields.name_verified, .{ .bool = value });
}
pub fn emailVisibility(r: *const Record) bool {
    return r.getBool(fields.name_email_visibility);
}
pub fn tokenKey(r: *const Record) !Bytes {
    return r.getString(fields.name_token_key);
}
pub fn setTokenKey(r: *Record, value: Bytes) !void {
    try r.set(fields.name_token_key, .{ .text = value });
}
pub fn refreshTokenKey(r: *Record) !void {
    try r.set(fields.name_token_key ++ ":autogenerate", .{ .text = "" });
}
pub fn setPassword(r: *Record, plain: Bytes) !void {
    try r.set(fields.name_password, .{ .text = plain });
}

test {
    _ = @import("record_test.zig");
}
