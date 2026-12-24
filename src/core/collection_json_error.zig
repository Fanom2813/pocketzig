// Ported from: encoding/json/v2 as far as the import shows its errors to a client (no file of PocketBase)
//! Why the JSON of a collection could not be read, in the words of Go. Asked only after `Collection.fromJson`
//! failed, so that reading itself keeps no paths. It names the first wrong value in the order of the input; Go
//! writes the input as a map in any order, so with several wrong values it names any of them.
const std = @import("std");
const json = @import("../tools/json.zig");
const options = @import("options.zig");
const Collection = @import("Collection.zig");
const Field = @import("field.zig").Field;
const DateTime = @import("../tools/types/DateTime.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The error of json.Unmarshal into a collection of `type_name`, or null when no value is wrong.
pub fn explain(arena: Allocator, type_name: Bytes, source: json.Value) Allocator.Error!?Bytes {
    if (source != .object) return null;
    var keys = source.object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        const eql = std.mem.eql;
        const found: ?Bytes = if (eql(u8, key, "fields"))
            try fields(arena, value)
        else if (eql(u8, key, "indexes"))
            if (value != .array and value != .null)
                try mismatch(arena, value, "types.JSONArray[string]", "/indexes")
            else
                try check([]const Bytes, "int", arena, value, "/indexes")
        else if (eql(u8, key, "system"))
            try check(bool, "int", arena, value, "/system")
        else if (eql(u8, key, "id") or eql(u8, key, "name") or eql(u8, key, "type") or eql(u8, key, "created") or
            eql(u8, key, "updated") or std.mem.endsWith(u8, key, "Rule") and !(eql(u8, type_name, "auth") and
            (eql(u8, key, "authRule") or eql(u8, key, "manageRule"))))
            try check(Bytes, "int", arena, value, try arena.print("/{s}", .{key}))
        else if (eql(u8, type_name, "auth"))
            try member(Collection.AuthOptions, arena, key, value, "")
        else if (eql(u8, type_name, "view"))
            try member(Collection.ViewOptions, arena, key, value, "")
        else
            null;
        if (found) |message| return message;
    }
    return null;
}

fn kind(value: json.Value) Bytes {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .string => "string",
        .array => "array",
        .object => "object",
        else => "number",
    };
}

fn mismatch(arena: Allocator, value: json.Value, comptime go_type: Bytes, path: Bytes) Allocator.Error!Bytes {
    // The type is an argument, not part of the format: its name may have braces.
    return arena.print("json: cannot unmarshal JSON {s} into Go {s} within \"{s}\"", .{ kind(value), go_type, path });
}

fn goName(comptime T: type) Bytes {
    return switch (T) {
        Collection.TokenConfig => "core.TokenConfig",
        Collection.AuthAlertConfig => "core.AuthAlertConfig",
        Collection.EmailTemplate => "core.EmailTemplate",
        Collection.OtpConfig => "core.OTPConfig",
        Collection.MfaConfig => "core.MFAConfig",
        Collection.PasswordAuthConfig => "core.PasswordAuthConfig",
        Collection.OAuth2Config => "core.OAuth2Config",
        Collection.OAuth2KnownFields => "core.OAuth2KnownFields",
        Collection.OAuth2ProviderConfig => "core.OAuth2ProviderConfig",
        else => @compileError("no Go name for " ++ @typeName(T)),
    };
}

/// The member `key` of a struct that `options.read` fills, if it has one of that name.
fn member(comptime T: type, arena: Allocator, key: Bytes, value: json.Value, path: Bytes) Allocator.Error!?Bytes {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Member| {
        const json_name = comptime options.jsonName(name);
        if (std.mem.eql(u8, key, json_name)) {
            const int = comptime if (std.mem.eql(u8, name, "duration") or std.mem.eql(u8, name, "max_size")) "int64" else "int";
            return check(Member, int, arena, value, try arena.print("{s}/{s}", .{ path, json_name }));
        }
    }
    return null;
}

/// As `options.readValue`, which accepts null everywhere. `int` is Go's type of an integer here.
fn check(comptime T: type, comptime int: Bytes, arena: Allocator, value: json.Value, path: Bytes) Allocator.Error!?Bytes {
    if (value == .null) return null;
    if (T == json.Value) {
        return if (value == .object) null else try mismatch(arena, value, "map[string]interface {{}}", path);
    } else if (T == bool) {
        return if (value == .bool) null else try mismatch(arena, value, "bool", path);
    } else if (T == Bytes or T == DateTime) {
        return if (value == .string) null else try mismatch(arena, value, "string", path);
    } else if (T == i64) {
        if (value == .integer) return null;
        if (value == .float) return try arena.print("json: cannot unmarshal JSON number {d} into Go " ++ int ++
            " within \"{s}\": invalid syntax", .{ value.float, path });
        return try mismatch(arena, value, int, path);
    } else if (T == f64) {
        return if (value.number() != null) null else try mismatch(arena, value, "float64", path);
    } else switch (@typeInfo(T)) {
        .optional => |optional| return check(optional.child, int, arena, value, path),
        .pointer => |pointer| {
            const go_type = comptime if (pointer.child == Bytes) "[]string" else "[]" ++ goName(pointer.child);
            if (value != .array) return try mismatch(arena, value, go_type, path);
            for (value.array, 0..) |item, i| {
                const at = try arena.print("{s}/{d}", .{ path, i });
                if (try check(pointer.child, int, arena, item, at)) |message| return message;
            }
            return null;
        },
        .@"struct" => {
            if (value != .object) return try mismatch(arena, value, comptime goName(T), path);
            var keys = value.object.iterator();
            while (keys.next()) |entry| {
                if (try member(T, arena, entry.key_ptr.*, entry.value_ptr.*, path)) |message| return message;
            }
            return null;
        },
        else => @compileError("no JSON reading for " ++ @typeName(T)),
    }
}

fn fields(arena: Allocator, value: json.Value) Allocator.Error!?Bytes {
    if (value == .null) return null;
    if (value != .array) return try mismatch(arena, value, "[]core.fieldWithType", "/fields");
    for (value.array, 0..) |item, i| {
        const head = "json: cannot unmarshal JSON {s} into Go core.fieldWithType within \"/fields/{d}\": ";
        if (item != .object) {
            if (item == .null) return try arena.print(head ++ "missing or unknown field type in null", .{ "null", i });
            return try arena.print(head ++ "failed to unmarshal field type: json: cannot unmarshal JSON {s} into " ++
                "Go core.onlyFieldType", .{ kind(item), i, kind(item) });
        }
        const given: json.Value = item.object.get("type") orelse .null;
        if (given != .string and given != .null) {
            return try arena.print(head ++ "failed to unmarshal field type: {s}", .{
                "object", i, try mismatch(arena, given, "string", "/type"),
            });
        }
        const type_name: Bytes = if (given == .string) given.string else "";
        const found = @import("field.zig").Type.fromName(type_name) orelse {
            var out: std.Io.Writer.Allocating = .init(arena);
            item.writeOrdered(arena, &out.writer, true) catch return error.OutOfMemory;
            return try arena.print(head ++ "missing or unknown field type in {s}", .{ "object", i, out.written() });
        };
        const empty: Field = .init(found);
        switch (empty) {
            inline else => |of_type| {
                var keys = item.object.iterator();
                while (keys.next()) |entry| {
                    if (try member(@TypeOf(of_type), arena, entry.key_ptr.*, entry.value_ptr.*, "")) |message| {
                        return try arena.print(head ++ "failed to unmarshal field: {s}", .{ "object", i, message });
                    }
                }
            },
        }
    }
    return null;
}
