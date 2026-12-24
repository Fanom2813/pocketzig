// Ported from: tools/router/event.go (BindBody), unmarshal_request_data.go, net/http request.go (ParseForm), net/url (ParseQuery)
// (not ported: encoding.TextUnmarshaler and embedded structs; XML is one level of elements without entities)
const std = @import("std");
const Event = @import("Event.zig");
const multipart = @import("multipart.zig");
const codec = @import("../json.zig");
const Value = codec.Value;
const A = std.mem.Allocator;
const S = []const u8;
const Error = Event.Error;
const Pair = Event.Pair;
const m = std.mem;
const payload_key = "@jsonPayload";

fn eq(x: S, y: S) bool {
    return m.eql(u8, x, y);
}

/// Go's QueryUnescape; null for a "%" that starts no escape.
fn unescape(a: A, s: S) A.Error!?S {
    if (m.findAny(u8, s, "%+") == null) return s;
    const out = try a.alloc(u8, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return null;
            const high = std.fmt.charToDigit(s[i + 1], 16) catch return null;
            const low = std.fmt.charToDigit(s[i + 2], 16) catch return null;
            out[n] = high * 16 + low;
            i += 3;
        } else {
            out[n] = if (s[i] == '+') ' ' else s[i];
            i += 1;
        }
    }
    return out[0..n];
}

/// Go's ParseQuery: appends the pairs that can be read and returns false when some could not.
pub fn parsePairs(a: A, raw: S, out: *Event.Pairs) A.Error!bool {
    var ok = true;
    var it = m.splitScalar(u8, raw, '&');
    while (it.next()) |item| {
        if (item.len == 0) continue;
        if (m.findScalar(u8, item, ';') != null) {
            ok = false;
            continue;
        }
        const i = m.findScalar(u8, item, '=') orelse item.len;
        const key = try unescape(a, item[0..i]);
        const value = try unescape(a, item[@min(i + 1, item.len)..]);
        try out.append(a, .{
            .key = key orelse {
                ok = false;
                continue;
            },
            .value = value orelse {
                ok = false;
                continue;
            },
        });
    }
    return ok;
}

/// Go's inferValue.
pub fn infer(_: A, s: S) Error!Value {
    if (eq(s, "true") or eq(s, "false")) return .{ .bool = s[0] == 't' };
    const text: Value = .{ .string = s };
    if (s.len == 0 or s.len > 400 or (!std.ascii.isDigit(s[0]) and s[0] != '-')) return text;
    if (m.findNone(u8, s, "-.0123456789") != null) return text;
    const n = std.fmt.parseFloat(f64, s) catch return text;
    // Only the shortest form of a number becomes one.
    var buf: [400]u8 = undefined;
    const shortest = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return text;
    return if (eq(s, shortest)) .{ .float = n } else text;
}

const Kind = enum { empty, json, xml, multipart, urlencoded, unsupported };

fn kind(e: *const Event) Kind {
    const length = e.length orelse if (e.body) |b| b.len else @as(?usize, if (e.input == null) 0 else null);
    if (length == 0) return .empty;
    const mime = e.requestHeader("Content-Type");
    if (m.startsWith(u8, mime, "application/json")) return .json;
    if (m.startsWith(u8, mime, "multipart/form-data")) return .multipart;
    if (m.startsWith(u8, mime, "application/x-www-form-urlencoded")) return .urlencoded;
    if (m.startsWith(u8, mime, "text/xml") or m.startsWith(u8, mime, "application/xml")) return .xml;
    return .unsupported;
}

/// The values of a form request as Go's Request.Form has them: a multipart body after the query, the other one before it.
/// Parsed once.
pub fn form(e: *Event) Error![]const Pair {
    if (e.form) |v| return v;
    const a = e.arena;
    var list: Event.Pairs = .empty;
    var query: Event.Pairs = .empty;
    if (!try parsePairs(a, e.query_string, &query)) return error.BadRequest;
    if (kind(e) == .multipart) {
        try list.appendSlice(a, query.items);
        var fixed: std.Io.Reader = .fixed(e.body orelse "");
        const reader = if (e.body != null) &fixed else e.input orelse &fixed;
        try multipart.read(e, reader, e.requestHeader("Content-Type"), &list);
    } else {
        // net/http reads the body of these methods only, and no more than 10 MB of it.
        if (eq(e.method, "POST") or eq(e.method, "PUT") or eq(e.method, "PATCH")) {
            const body = try e.readBody();
            if (body.len > 10 << 20) return error.BadRequest;
            if (!try parsePairs(a, body, &list)) return error.BadRequest;
        }
        try list.appendSlice(a, query.items);
    }
    e.form = list.items;
    return list.items;
}

fn parse(a: A, bytes: S) Error!Value {
    return codec.parse(a, bytes, .strict) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadRequest;
}

/// The first value of a JSON body; what follows it is not looked at.
fn jsonBody(e: *Event) Error!Value {
    const bytes = try e.readBody();
    return parse(e.arena, bytes) catch |err| {
        if (err != error.BadRequest) return err;
        const first = firstValue(bytes);
        if (first.len == bytes.len) return err;
        return parse(e.arena, first);
    };
}

fn firstValue(raw: S) S {
    const bytes = m.trimStart(u8, raw, " \t\r\n");
    if (bytes.len == 0) return raw;
    switch (bytes[0]) {
        't', 'n' => return bytes[0..@min(4, bytes.len)],
        'f' => return bytes[0..@min(5, bytes.len)],
        '-', '0'...'9' => return bytes[0 .. m.findNone(u8, bytes, "-+.eE0123456789") orelse bytes.len],
        else => {},
    }
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (quoted and c == '\\') {
            escaped = true;
        } else if (c == '"') {
            quoted = !quoted;
            if (!quoted and depth == 0) return bytes[0 .. i + 1];
        } else if (!quoted) switch (c) {
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) return raw;
                depth -= 1;
                if (depth == 0) return bytes[0 .. i + 1];
            },
            else => {},
        };
    }
    return raw;
}

/// What Go's json.Unmarshal does to a map that has entries: objects are merged, other values replaced.
fn merge(a: A, into_object: *codec.Object, from: codec.Object) Error!void {
    for (from.keys(), from.values()) |key, value| {
        const slot = try into_object.getOrPut(a, key);
        if (slot.found_existing and slot.value_ptr.* == .object and value == .object) {
            try merge(a, &slot.value_ptr.object, value.object);
        } else slot.value_ptr.* = value;
    }
}

/// Go's UnmarshalRequestData into a map.
pub fn formObject(a: A, pairs: []const Pair) Error!codec.Object {
    var obj: codec.Object = .empty;
    var lists: std.StringArrayHashMapUnmanaged(std.ArrayList(Value)) = .empty;
    for (pairs) |item| {
        if (eq(item.key, payload_key)) continue;
        const slot = try lists.getOrPut(a, item.key);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, try infer(a, item.value));
    }
    for (lists.keys(), lists.values()) |key, list| try obj.put(a, key, if (list.items.len == 1) list.items[0] else .{ .array = list.items });
    for (pairs) |item| {
        if (!eq(item.key, payload_key)) continue;
        switch (try parse(a, item.value)) {
            .object => |payload| try merge(a, &obj, payload),
            .null => obj = .empty,
            else => return error.BadRequest,
        }
    }
    return obj;
}

pub fn object(e: *Event) Error!codec.Object {
    return switch (kind(e)) {
        .empty => .empty,
        .json => switch (try jsonBody(e)) {
            .object => |obj| obj,
            .null => .empty,
            else => error.BadRequest,
        },
        .multipart, .urlencoded => formObject(e.arena, try form(e)),
        // Go's XML decoder does not fill a map.
        .xml => error.BadRequest,
        .unsupported => error.UnsupportedContentType,
    };
}

pub fn any(e: *Event) Error!Value {
    return if (kind(e) == .json) jsonBody(e) else .{ .object = try object(e) };
}

/// Go's BindBody into a struct.
pub fn into(e: *Event, dst: anytype) Error!void {
    switch (kind(e)) {
        .empty => {},
        .json => try fromJson(e.arena, dst, try jsonBody(e)),
        .xml => {
            const obj = try xml(e.arena, try e.readBody());
            var list: Event.Pairs = .empty;
            for (obj.object.keys(), obj.object.values()) |key, value| try list.append(e.arena, .{ .key = key, .value = value.string });
            try fromForm(e.arena, dst, list.items, "", false);
        },
        .multipart, .urlencoded => try unmarshal(e.arena, try form(e), dst),
        .unsupported => return error.UnsupportedContentType,
    }
}

/// Go's UnmarshalRequestData into a struct: the form values by the form names, then each "@jsonPayload" by the JSON names.
pub fn unmarshal(a: A, pairs: []const Pair, dst: anytype) Error!void {
    if (pairs.len == 0) return;
    try fromForm(a, dst, pairs, "", true);
    for (pairs) |item| {
        if (eq(item.key, payload_key)) try fromJson(a, dst, try parse(a, item.value));
    }
}

/// `form_names` and `json_names` of a struct rename fields, as Go's tags do; "-" leaves a field out.
fn nameOf(comptime T: type, comptime table: []const u8, comptime field: []const u8) []const u8 {
    if (@hasDecl(T, table)) {
        const names = @field(T, table);
        if (@hasField(@TypeOf(names), field)) return @field(names, field);
    }
    return field;
}

fn isNested(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => T != codec.Object,
        .pointer => |p| p.size == .one and isNested(p.child),
        .optional => |o| isNested(o.child),
        else => false,
    };
}

fn fromForm(a: A, dst: anytype, pairs: []const Pair, prefix: S, comptime tagged: bool) Error!void {
    const T = @TypeOf(dst.*);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field, F| {
        const name = comptime if (tagged) nameOf(T, "form_names", field) else field;
        if (comptime !eq(name, "-")) {
            const key: S = if (prefix.len == 0) name else try m.concat(a, u8, &.{ prefix, ".", name });
            if (comptime isNested(F)) {
                // A renamed struct takes its own name as the prefix, as in Go.
                const inner: S = if (comptime eq(name, field)) key else name;
                if (@typeInfo(F) == .@"struct") try fromForm(a, &@field(dst.*, field), pairs, inner, tagged);
            } else {
                var values: std.ArrayList(S) = .empty;
                for (pairs) |item| if (eq(item.key, key)) try values.append(a, item.value);
                if (values.items.len != 0) @field(dst.*, field) = try fromText(F, a, values.items);
            }
        }
    }
}

fn fromText(comptime T: type, a: A, values: []const S) Error!T {
    const text = values[0];
    if (T == S) return text;
    if (T == Value) return infer(a, text);
    switch (@typeInfo(T)) {
        .optional => |o| return try fromText(o.child, a, values),
        .pointer => |p| {
            if (p.size == .one) {
                const item = try a.create(p.child);
                item.* = try fromText(p.child, a, values);
                return item;
            }
            if (p.size != .slice) return error.BadRequest;
            const items = try a.alloc(p.child, values.len);
            for (items, 0..) |*item, i| item.* = try fromText(p.child, a, values[i..][0..1]);
            return items;
        },
        // Go parses "" as zero, and takes prefixes such as "0x".
        .int => return if (text.len == 0) 0 else std.fmt.parseInt(T, text, 0) catch error.BadRequest,
        .float => return if (text.len == 0) 0 else std.fmt.parseFloat(T, text) catch error.BadRequest,
        .bool => {
            for ([_]S{ "1", "t", "T", "TRUE", "true", "True" }) |yes| if (eq(yes, text)) return true;
            for ([_]S{ "", "0", "f", "F", "FALSE", "false", "False" }) |no| if (eq(no, text)) return false;
            return error.BadRequest;
        },
        else => return error.BadRequest,
    }
}

/// encoding/json/v2 with MatchCaseInsensitiveNames: case, "_" and "-" do not count.
fn sameName(x: S, y: S) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < x.len and (x[i] == '_' or x[i] == '-')) i += 1;
        while (j < y.len and (y[j] == '_' or y[j] == '-')) j += 1;
        if (i == x.len or j == y.len) return i == x.len and j == y.len;
        if (std.ascii.toUpper(x[i]) != std.ascii.toUpper(y[j])) return false;
        i += 1;
        j += 1;
    }
}

fn fromJson(a: A, dst: anytype, value: Value) Error!void {
    if (value == .null) return;
    if (value != .object) return error.BadRequest;
    const T = @TypeOf(dst.*);
    const info = @typeInfo(T).@"struct";
    for (value.object.keys(), value.object.values()) |key, item| {
        var exact = false;
        inline for (info.field_names, info.field_types) |field, F| {
            const name = comptime nameOf(T, "json_names", field);
            if (comptime !eq(name, "-")) {
                if (!exact and eq(key, name)) {
                    exact = true;
                    try setJson(F, a, &@field(dst.*, field), item);
                }
            }
        }
        if (exact) continue;
        var folded = false;
        inline for (info.field_names, info.field_types) |field, F| {
            const name = comptime nameOf(T, "json_names", field);
            if (comptime !eq(name, "-")) {
                if (!folded and sameName(key, name)) {
                    folded = true;
                    try setJson(F, a, &@field(dst.*, field), item);
                }
            }
        }
    }
}

fn setJson(comptime T: type, a: A, dst: *T, value: Value) Error!void {
    if (T == Value) {
        dst.* = value;
        return;
    }
    if (T == codec.Object) {
        switch (value) {
            .object => |obj| try merge(a, dst, obj),
            .null => dst.* = .empty,
            else => return error.BadRequest,
        }
        return;
    }
    switch (@typeInfo(T)) {
        .optional => |o| if (value == .null) {
            dst.* = null;
        } else {
            var item: o.child = dst.* orelse try zero(o.child, a);
            try setJson(o.child, a, &item, value);
            dst.* = item;
        },
        // null leaves the default.
        else => if (value != .null) switch (@typeInfo(T)) {
            .@"struct" => try fromJson(a, dst, value),
            .pointer => |p| if (T == S) {
                dst.* = if (value == .string) value.string else return error.BadRequest;
            } else if (p.size == .one) {
                const item = try a.create(p.child);
                item.* = try zero(p.child, a);
                try setJson(p.child, a, item, value);
                dst.* = item;
            } else {
                if (value != .array) return error.BadRequest;
                const items = try a.alloc(p.child, value.array.len);
                for (items, value.array) |*item, source| {
                    item.* = try zero(p.child, a);
                    try setJson(p.child, a, item, source);
                }
                dst.* = items;
            },
            .int => dst.* = if (value == .integer) std.math.cast(T, value.integer) orelse return error.BadRequest else return error.BadRequest,
            .float => dst.* = @floatCast(value.number() orelse return error.BadRequest),
            .bool => dst.* = if (value == .bool) value.bool else return error.BadRequest,
            else => return error.BadRequest,
        },
    }
}

/// The zero value of Go, or the defaults of a struct.
fn zero(comptime T: type, a: A) A.Error!T {
    if (T == Value) return .null;
    if (T == codec.Object) return .empty;
    return switch (@typeInfo(T)) {
        .optional => null,
        .int, .float => 0,
        .bool => false,
        .@"struct" => .{},
        .pointer => |p| if (p.size == .slice) &.{} else blk: {
            const item = try a.create(p.child);
            item.* = try zero(p.child, a);
            break :blk item;
        },
        else => @compileError("no zero value for " ++ @typeName(T)),
    };
}

fn tag(input: *S) Error!S {
    const s = m.trimStart(u8, input.*, " \r\n\t");
    if (s.len == 0 or s[0] != '<') return error.BadRequest;
    const end = m.findScalar(u8, s, '>') orelse return error.BadRequest;
    if (end < 2) return error.BadRequest;
    input.* = s[end + 1 ..];
    return s[1..end];
}
/// Decode flat XML forms without resolving external entities.
pub fn xml(a: A, raw: S) Error!Value {
    var rest = raw;
    var root = try tag(&rest);
    if (m.startsWith(u8, root, "?xml ")) root = try tag(&rest);
    if (m.findAny(u8, root, " !?/") != null) return error.BadRequest;
    var obj: Value = .{ .object = .empty };
    while (true) {
        const key = try tag(&rest);
        if (key[0] == '/') {
            if (!eq(key[1..], root)) return error.BadRequest;
            return obj;
        }
        if (m.findAny(u8, key, " !?/") != null) return error.BadRequest;
        const end = m.findScalar(u8, rest, '<') orelse return error.BadRequest;
        const text = rest[0..end];
        if (m.findScalar(u8, text, '&') != null) return error.BadRequest;
        rest = rest[end..];
        const closing = try tag(&rest);
        if (closing[0] != '/' or !eq(closing[1..], key)) return error.BadRequest;
        try obj.object.put(a, key, .{ .string = text });
    }
}

const TestEvent = struct { Name: S = "" };

/// The fields of Go's test struct that have a Zig counterpart, one for each kind of type.
const TestStruct = struct {
    Any: Value = .null,
    AnyPtr: ?*Value = null,
    AnySlice: []const Value = &.{},
    AnySlicePtr: ?[]const Value = null,
    String: S = "",
    StringPtr: ?S = null,
    StringSlice: []const S = &.{},
    Bool: bool = false,
    BoolSlice: []const bool = &.{},
    Int8: i8 = 0,
    Int8Slice: []const i8 = &.{},
    Int8SliceOfPtr: []const *i8 = &.{},
    Int64: i64 = 0,
    Uint: u32 = 0,
    UintSlice: []const u64 = &.{},
    Float32: f32 = 0,
    Float64Ptr: ?*f64 = null,
    Float64Slice: []const f64 = &.{},
    JSONPayloadA: S = "",
    JSONPayloadB: []const i64 = &.{},
    JSONPayloadC: bool = false,
    SkipExported: S = "",
    StructWithoutTag: TestEvent = .{},
    StructWithTag: TestEvent = .{},

    pub const form_names = .{
        .Any = "anyTag",
        .AnySlicePtr = "anySlicePtrTag",
        .String = "stringTag",
        .Bool = "boolTag",
        .Int8 = "int8Tag",
        .Int64 = "int64Tag",
        .Uint = "uintTag",
        .Float32 = "float32Tag",
        .JSONPayloadA = "shouldBeIgnored",
        .SkipExported = "-",
        .StructWithTag = "exportedStruct",
    };
    pub const json_names = .{ .JSONPayloadA = "payloadA", .JSONPayloadB = "payloadB", .JSONPayloadC = "-" };
};

fn testPairs(a: A, comptime data: anytype) ![]const Pair {
    var list: Event.Pairs = .empty;
    for (data) |item| for (item[1]) |value| try list.append(a, .{ .key = item[0], .value = value });
    return list.items;
}
fn testJson(a: A, value: Value) !S {
    var out: std.Io.Writer.Allocating = .init(a);
    try value.writeOrdered(a, &out.writer, true);
    return out.written();
}

test "UnmarshalRequestData map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(0, (try formObject(a, &.{})).count());
    const pairs = try testPairs(a, [_]struct { S, []const S }{
        .{ "number1", &.{"1"} },
        .{ "number2", &.{ "2", "3" } },
        .{ "number3", &.{ "2.1", "-3.4" } },
        .{ "number4", &.{ "0", "-0", "0.0001" } },
        .{ "string0", &.{""} },
        .{ "string1", &.{"a"} },
        .{ "string2", &.{ "b", "c" } },
        .{ "string3", &.{ "0.0", "-0.0", "000.1", "000001", "-000001", "1.6E-35", "-1.6E-35", "10e100", "1_000_000", "1.000.000", " 123 ", "0b1", "0xFF", "1234A", "Infinity", "-Infinity", "undefined", "null" } },
        .{ "bool1", &.{"true"} },
        .{ "bool2", &.{ "true", "false" } },
        .{ "mixed", &.{ "true", "123", "test" } },
        .{ "@jsonPayload", &.{ "{\"json_a\":null,\"json_b\":123}", "{\"json_c\":[1,2,3]}" } },
    });
    try std.testing.expectEqualStrings(
        \\{"bool1":true,"bool2":[true,false],"json_a":null,"json_b":123,"json_c":[1,2,3],"mixed":[true,123,"test"],"number1":1,"number2":[2,3],"number3":[2.1,-3.4],"number4":[0,-0,0.0001],"string0":"","string1":"a","string2":["b","c"],"string3":["0.0","-0.0","000.1","000001","-000001","1.6E-35","-1.6E-35","10e100","1_000_000","1.000.000"," 123 ","0b1","0xFF","1234A","Infinity","-Infinity","undefined","null"]}
    , try testJson(a, .{ .object = try formObject(a, pairs) }));
}

test "UnmarshalRequestData struct, unknown fields and invalid values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = try testPairs(a, [_]struct { S, []const S }{
        .{ "anyTag", &.{ "a", "b" } },
        .{ "AnyPtr", &.{"b"} },
        .{ "AnySlice", &.{ "a", "b", "false", "" } },
        .{ "anySlicePtrTag", &.{ "d", "true" } },
        .{ "stringTag", &.{ "a", "b" } },
        .{ "StringPtr", &.{"b"} },
        .{ "StringSlice", &.{ "a", "b", "c", "" } },
        .{ "boolTag", &.{"true"} },
        .{ "BoolSlice", &.{ "true", "false", "" } },
        .{ "int8Tag", &.{ "-1", "2" } },
        .{ "Int8Slice", &.{ "4", "5", "" } },
        .{ "Int8SliceOfPtr", &.{ "7", "8" } },
        .{ "int64Tag", &.{"-1"} },
        .{ "uintTag", &.{ "1", "2" } },
        .{ "UintSlice", &.{ "4", "5", "" } },
        .{ "float32Tag", &.{"-1.2"} },
        .{ "Float64Ptr", &.{ "1.5", "2.0" } },
        .{ "Float64Slice", &.{ "1", "2.3", "-0.3", "" } },
        .{ "@jsonPayload", &.{ "{\"payloadA\":\"test\", \"shouldBeIgnored\": \"abc\"}", "{\"payload_b\":[1,2,3], \"payloadC\":true}" } },
        .{ "SkipExported", &.{"test"} },
        .{ "StructWithoutTag.Name", &.{"test1"} },
        .{ "exportedStruct.Name", &.{"test2"} },
    });
    var dst: TestStruct = .{};
    try unmarshal(a, pairs, &dst);
    try std.testing.expectEqualStrings("a", dst.Any.string);
    try std.testing.expectEqualStrings("b", dst.AnyPtr.?.string);
    try std.testing.expectEqualStrings("[\"a\",\"b\",false,\"\"]", try testJson(a, .{ .array = dst.AnySlice }));
    try std.testing.expectEqualStrings("[\"d\",true]", try testJson(a, .{ .array = dst.AnySlicePtr.? }));
    try std.testing.expect(eq(dst.String, "a") and eq(dst.StringPtr.?, "b") and dst.StringSlice.len == 4 and eq(dst.StringSlice[2], "c"));
    try std.testing.expect(dst.Bool and m.eql(bool, dst.BoolSlice, &.{ true, false, false }));
    try std.testing.expect(dst.Int8 == -1 and m.eql(i8, dst.Int8Slice, &.{ 4, 5, 0 }) and dst.Int8SliceOfPtr[1].* == 8);
    try std.testing.expect(dst.Int64 == -1 and dst.Uint == 1 and m.eql(u64, dst.UintSlice, &.{ 4, 5, 0 }));
    try std.testing.expect(dst.Float32 == -1.2 and dst.Float64Ptr.?.* == 1.5 and m.eql(f64, dst.Float64Slice, &.{ 1, 2.3, -0.3, 0 }));
    try std.testing.expect(eq(dst.JSONPayloadA, "test") and m.eql(i64, dst.JSONPayloadB, &.{ 1, 2, 3 }) and !dst.JSONPayloadC);
    try std.testing.expect(dst.SkipExported.len == 0 and eq(dst.StructWithoutTag.Name, "test1") and eq(dst.StructWithTag.Name, "test2"));

    inline for (.{ .{ "uintTag", "-1" }, .{ "int64Tag", "abc" }, .{ "boolTag", "abc" }, .{ "float32Tag", "abc" }, .{ "@jsonPayload", "[1]" }, .{ "@jsonPayload", "{\"Int8\":\"1\"}" }, .{ "@jsonPayload", "{\"Int8\":1000}" } }) |tc| {
        var bad: TestStruct = .{};
        try std.testing.expectError(error.BadRequest, unmarshal(a, &.{.{ .key = tc[0], .value = tc[1] }}, &bad));
    }
    // "custom prefix"
    var prefixed: struct {
        A: S = "",
        B: S = "",
        pub const form_names = .{ .B = "alias" };
    } = .{};
    try fromForm(a, &prefixed, &.{ .{ .key = "test.A", .value = "1" }, .{ .key = "A", .value = "2" }, .{ .key = "test.alias", .value = "3" } }, "test", true);
    try std.testing.expect(eq(prefixed.A, "1") and eq(prefixed.B, "3"));
}
