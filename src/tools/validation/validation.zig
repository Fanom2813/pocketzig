// Partial port of: ozzo-validation/*.go (only what PocketBase uses. Missing: MultipleOf, NotNil, Skip, RuneLength,
// Go templates beyond {{.name}}, date layouts other than types.DefaultDateLayout, reflection over structs and contexts)
// The MIT License (MIT)
// Copyright (c) 2016, Qiang Xue
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software
// and associated documentation files (the "Software"), to deal in the Software without restriction,
// including without limitation the rights to use, copy, modify, merge, publish, distribute,
// sublicense, and/or sell copies of the Software, and to permit persons to whom the Software
// is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or
// substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
// BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
// DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mem = std.mem;
const List = std.ArrayList(u8);
const Regexp = @import("../regexp/Regexp.zig");
pub const is = @import("is.zig");
const inflector = @import("../inflector.zig");
const writeString = @import("../json.zig").writeString;

pub const Param = struct {
    name: Bytes,
    value: union(enum) { string: Bytes, strings: []const Bytes, integer: i128, number: f64, boolean: bool, time: Bytes },

    fn text(p: Param, allocator: Allocator) Allocator.Error!Bytes {
        return switch (p.value) {
            .string => |v| v,
            .strings => |values| blk: {
                var list: List = .empty;
                try list.append(allocator, '[');
                for (values, 0..) |value, index| {
                    if (index != 0) try list.append(allocator, ' ');
                    try list.appendSlice(allocator, value);
                }
                try list.append(allocator, ']');
                break :blk list.items;
            },
            .integer => |v| try allocator.print("{d}", .{v}),
            .number => |v| try goFloat(allocator, v),
            // Go's time.Time.String of a UTC time.
            .time => |v| try allocator.print("{s} {s}{s} +0000 UTC", .{ v[0..10], v[11..19], fraction(v) }),
            .boolean => |v| if (v) "true" else "false",
        };
    }
};
/// The milliseconds of a "2006-01-02 15:04:05.000Z" time without trailing zeros, with their dot.
fn fraction(date_time: Bytes) Bytes {
    return mem.trimEnd(u8, mem.trimEnd(u8, date_time[19..23], "0"), ".");
}
/// Go's %v of a float64: shortest digits, with an exponent below 1e-4 and from 1e6 on.
fn goFloat(allocator: Allocator, value: f64) Allocator.Error!Bytes {
    const scientific = try allocator.print("{e}", .{value});
    const e = mem.findScalarLast(u8, scientific, 'e') orelse return scientific;
    const exponent = std.fmt.parseInt(i32, scientific[e + 1 ..], 10) catch return scientific;
    if (value == 0 or (exponent >= -4 and exponent < 6)) return allocator.print("{d}", .{value});
    const sign: u8 = if (exponent < 0) '-' else '+';
    return allocator.print("{s}e{c}{d:0>2}", .{ scientific[0..e], sign, @abs(exponent) });
}
pub const Error = struct {
    code: Bytes,
    message: Bytes,
    params: []const Param = &.{},

    pub fn withParam(self: Error, arena: Allocator, param: Param) Allocator.Error!Error {
        var result = self;
        for (self.params, 0..) |existing, index| {
            if (mem.eql(u8, existing.name, param.name)) {
                const updated = try arena.dupe(Param, self.params);
                updated[index] = param;
                result.params = updated;
                return result;
            }
        }
        const updated = try arena.alloc(Param, self.params.len + 1);
        @memcpy(updated[0..self.params.len], self.params);
        updated[self.params.len] = param;
        result.params = updated;
        return result;
    }
    /// Result borrows the message or lives in the request arena.
    pub fn render(issue: Error, arena: Allocator) Allocator.Error!Bytes {
        if (issue.params.len == 0) return issue.message;
        var out: List = .empty;
        var rest = issue.message;
        while (mem.find(u8, rest, "{{.")) |i| {
            const tail = rest[i + 3 ..];
            const end = mem.find(u8, tail, "}}") orelse break;
            try out.appendSlice(arena, rest[0..i]);
            for (issue.params) |p| {
                if (!mem.eql(u8, p.name, tail[0..end])) continue;
                try out.appendSlice(arena, try p.text(arena));
                break;
            } else try out.appendSlice(arena, "<no value>");
            rest = tail[end + 2 ..];
        }
        try out.appendSlice(arena, rest);
        return out.items;
    }
};
pub fn newError(code: Bytes, message: Bytes) Error {
    return .{ .code = code, .message = message };
}
pub const Failure = union(enum) { leaf: Error, nested: Errors };
pub const Errors = struct {
    const Entry = struct { name: Bytes, failure: Failure };
    entries: std.ArrayList(Entry) = .empty,

    /// Keys, messages, and nested lists borrow request storage.
    pub fn put(errors_map: *Errors, allocator: Allocator, name: Bytes, failure: Failure) Allocator.Error!void {
        for (errors_map.entries.items) |*entry| if (mem.eql(u8, entry.name, name)) {
            entry.failure = failure;
            return;
        };
        try errors_map.entries.append(allocator, .{ .name = name, .failure = failure });
    }
    pub fn field(errors_map: *Errors, allocator: Allocator, name: Bytes, failure: ?Error) Allocator.Error!void {
        if (failure) |issue| try errors_map.put(allocator, name, .{ .leaf = issue });
    }
    pub fn filter(errors_map: Errors) ?Failure {
        return if (errors_map.entries.items.len == 0) null else .{ .nested = errors_map };
    }
    fn before(_: void, lhs: Entry, rhs: Entry) bool {
        return mem.lessThan(u8, lhs.name, rhs.name);
    }
    fn sorted(errors_map: Errors, allocator: Allocator) Allocator.Error![]const Entry {
        const entries = try allocator.dupe(Entry, errors_map.entries.items);
        mem.sort(Entry, entries, {}, before);
        return entries;
    }
    /// Like ozzo Errors.Error, with sorted keys and nested parentheses.
    pub fn render(errors_map: Errors, arena: Allocator) Allocator.Error!Bytes {
        var out: List = .empty;
        for (try errors_map.sorted(arena), 0..) |entry, i| {
            if (i != 0) try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, entry.name);
            try out.appendSlice(arena, ": ");
            switch (entry.failure) {
                .leaf => |issue| try out.appendSlice(arena, try issue.render(arena)),
                .nested => |child| {
                    try out.append(arena, '(');
                    try out.appendSlice(arena, try child.render(arena));
                    try out.append(arena, ')');
                },
            }
        }
        if (out.items.len != 0) try out.append(arena, '.');
        return out.items;
    }
    pub const Format = enum { ozzo, pocketbase };
    /// Serialized bytes live in arena.
    pub fn json(errors_map: Errors, arena: Allocator, format: Format) Allocator.Error!Bytes {
        var out: std.Io.Writer.Allocating = .init(arena);
        // The writer only fails when it cannot grow.
        errors_map.write(arena, &out.writer, format) catch return error.OutOfMemory;
        return out.written();
    }
    fn write(errors_map: Errors, allocator: Allocator, out: *std.Io.Writer, format: Format) (Allocator.Error || std.Io.Writer.Error)!void {
        try out.writeByte('{');
        for (if (format == .ozzo) try errors_map.sorted(allocator) else errors_map.entries.items, 0..) |entry, i| {
            if (i != 0) try out.writeByte(',');
            try writeString(out, entry.name);
            try out.writeByte(':');
            switch (entry.failure) {
                .nested => |child| try child.write(allocator, out, format),
                .leaf => |issue| {
                    const msg = try issue.render(allocator);
                    if (format == .ozzo) {
                        try writeString(out, msg);
                        continue;
                    }
                    try out.writeAll("{\"code\":");
                    try writeString(out, issue.code);
                    try out.writeAll(",\"message\":");
                    try writeString(out, try inflector.sentenize(allocator, msg));
                    if (issue.params.len != 0) {
                        try out.writeAll(",\"params\":{");
                        for (issue.params, 0..) |p, j| {
                            if (j != 0) try out.writeByte(',');
                            try writeString(out, p.name);
                            try out.writeByte(':');
                            switch (p.value) {
                                .string => |value| try writeString(out, value),
                                .strings => |values| {
                                    try out.writeByte('[');
                                    for (values, 0..) |value, index| {
                                        if (index != 0) try out.writeByte(',');
                                        try writeString(out, value);
                                    }
                                    try out.writeByte(']');
                                },
                                .time => |value| try writeString(out, try allocator.print("{s}T{s}{s}Z", .{ value[0..10], value[11..19], fraction(value) })),
                                .number => |value| try out.print("{d}", .{value}),
                                .integer, .boolean => try out.writeAll(try p.text(allocator)),
                            }
                        }
                        try out.writeByte('}');
                    }
                    try out.writeByte('}');
                },
            }
        }
        try out.writeByte('}');
    }
};

pub const err_required = newError("validation_required", "cannot be blank");
pub fn required(blank: bool) ?Error {
    return if (blank) err_required else null;
}
pub fn nil(present: bool) ?Error {
    return if (present) newError("validation_nil", "must be blank") else null;
}
pub fn empty(blank: bool) ?Error {
    return if (blank) null else newError("validation_empty", "must be blank");
}
pub fn nilOrNotEmpty(blank: ?bool) ?Error {
    return if (blank orelse false) newError("validation_nil_or_not_empty_required", "cannot be blank") else null;
}
pub fn length(allocator: Allocator, size: usize, min: usize, max: usize) Allocator.Error!?Error {
    if (size == 0 or (size >= min and (if (max == 0) min != 0 else size <= max))) return null;
    var issue = if (min == 0 and max == 0)
        newError("validation_length_empty_required", "the value must be empty")
    else if (min == 0)
        newError("validation_length_too_long", "the length must be no more than {{.max}}")
    else if (max == 0)
        newError("validation_length_too_short", "the length must be no less than {{.min}}")
    else if (min == max)
        newError("validation_length_invalid", "the length must be exactly {{.min}}")
    else
        newError("validation_length_out_of_range", "the length must be between {{.min}} and {{.max}}");
    issue.params = try allocator.dupe(Param, &.{
        .{ .name = "max", .value = .{ .integer = max } },
        .{ .name = "min", .value = .{ .integer = min } },
    });
    return issue;
}
pub const Bound = enum { min, max, greater, less };
pub fn threshold(allocator: Allocator, value: anytype, bound: Bound, limit: @TypeOf(value)) Allocator.Error!?Error {
    if (value == 0) return null;
    var issue = switch (bound) {
        .min => if (value >= limit) return null else newError("validation_min_greater_equal_than_required", "must be no less than {{.threshold}}"),
        .max => if (value <= limit) return null else newError("validation_max_less_equal_than_required", "must be no greater than {{.threshold}}"),
        .greater => if (value > limit) return null else newError("validation_min_greater_than_required", "must be greater than {{.threshold}}"),
        .less => if (value < limit) return null else newError("validation_max_less_than_required", "must be less than {{.threshold}}"),
    };
    const param = Param{ .name = "threshold", .value = switch (@typeInfo(@TypeOf(limit))) {
        .float, .comptime_float => .{ .number = limit },
        else => .{ .integer = limit },
    } };
    issue.params = try allocator.dupe(Param, &.{param});
    return issue;
}
/// Min and Max of times, all "2006-01-02 15:04:05.000Z" in UTC, which sort as text. "" is the zero time.
pub fn timeThreshold(allocator: Allocator, value: Bytes, bound: Bound, limit: Bytes) Allocator.Error!?Error {
    if (value.len == 0) return null;
    const order = mem.order(u8, value, limit);
    var issue = switch (bound) {
        .min => if (order != .lt) return null else newError("validation_min_greater_equal_than_required", "must be no less than {{.threshold}}"),
        .max => if (order != .gt) return null else newError("validation_max_less_equal_than_required", "must be no greater than {{.threshold}}"),
        .greater => if (order == .gt) return null else newError("validation_min_greater_than_required", "must be greater than {{.threshold}}"),
        .less => if (order == .lt) return null else newError("validation_max_less_than_required", "must be less than {{.threshold}}"),
    };
    const shown = if (limit.len == 0) "0001-01-01 00:00:00.000Z" else limit;
    issue.params = try allocator.dupe(Param, &.{.{ .name = "threshold", .value = .{ .time = shown } }});
    return issue;
}
pub fn membership(value: Bytes, choices: []const Bytes, exclude: bool) ?Error {
    if (value.len == 0) return null;
    for (choices) |option| if (mem.eql(u8, option, value)) return if (exclude) newError("validation_not_in_invalid", "must not be in list") else null;
    return if (exclude) null else newError("validation_in_invalid", "must be a valid value");
}
pub fn match(allocator: Allocator, value: Bytes, re: *const Regexp) Allocator.Error!?Error {
    if (value.len == 0 or try re.isMatch(allocator, value)) return null;
    return newError("validation_match_invalid", "must be in a valid format");
}
pub const Rule = union(enum) {
    required,
    empty,
    nil_or_not_empty,
    nil,
    length: struct { min: usize, max: usize },
    match: *const Regexp,
    in: []const Bytes,
    not_in: []const Bytes,
    with: struct { argument: Bytes, callback: *const fn (Allocator, Bytes, ?Bytes) Allocator.Error!?Error },
    by: *const fn (Allocator, ?Bytes) Allocator.Error!?Error,
    when: struct { condition: bool, yes: []const Rule, no: []const Rule = &.{} },
    custom: struct { rule: *const Rule, failure: Error },
    elements: []const Rule,
    keys: struct { items: []const Key, allow_extra: bool = false },
    check: *const fn (Allocator, Value) Allocator.Error!?Error,
    one_of: struct { values: []const Value, exclude: bool = false },
    bound: struct { kind: Bound, value: i64 },
    date_time: struct { min: ?Bytes = null, max: ?Bytes = null },
    email_format,
    url,
    domain,
    host,
    json,
    hex_color,
    id,
    record_id,
    pub fn withError(rule: *const Rule, failure: Error) Rule {
        return .{ .custom = .{ .rule = rule, .failure = failure } };
    }
    pub fn validate(rule: Rule, allocator: Allocator, value: ?Bytes) Allocator.Error!?Error {
        const input_bytes = value orelse "";
        switch (rule) {
            .date_time => |bounds| return date(input_bytes, bounds.min, bounds.max),
            .elements, .keys, .check, .one_of, .bound => {
                const typed: Value = if (value) |text| .{ .string = text } else .absent;
                const result = try validateValue(allocator, typed, &.{rule}) orelse return null;
                return result.leaf;
            },
            .required => return required(input_bytes.len == 0),
            .nil => return nil(value != null),
            .empty => return empty(input_bytes.len == 0),
            .nil_or_not_empty => return nilOrNotEmpty(if (value == null) null else input_bytes.len == 0),
            .length => |r| return length(allocator, input_bytes.len, r.min, r.max),
            .match => |re| return match(allocator, input_bytes, re),
            .in => |items| return membership(input_bytes, items, false),
            .not_in => |items| return membership(input_bytes, items, true),
            .with => |bound| return bound.callback(allocator, bound.argument, value),
            .by => |check| return check(allocator, value),
            .when => |r| return runRules(allocator, value, if (r.condition) r.yes else r.no),
            .custom => |r| return if (try r.rule.validate(allocator, value) != null) r.failure else null,
            else => {},
        }
        if (input_bytes.len == 0) return null;
        return switch (rule) {
            .email_format => if (is.emailFormat(input_bytes)) null else newError("validation_is_email", "must be a valid email address"),
            .url => if (try is.urlWith(allocator, input_bytes)) null else newError("validation_is_url", "must be a valid URL"),
            .domain => if (is.domain(input_bytes)) null else newError("validation_is_domain", "must be a valid domain"),
            .host => if (is.host(input_bytes)) null else newError("validation_is_host", "must be a valid IP address or DNS name"),
            .json => if (try is.json(allocator, input_bytes)) null else newError("validation_is_json", "must be in valid JSON format"),
            .hex_color => if (is.hexColor(input_bytes)) null else newError("validation_is_hex_color", "must be a valid hexadecimal color code"),
            .id, .record_id => if (if (rule == .id) is.id(input_bytes) else is.recordId(input_bytes)) null else newError("validation_match_invalid", "must be in a valid format"),
            else => unreachable, // The first switch returns for every other rule.
        };
    }
};
pub const validate = runRules;
fn runRules(allocator: Allocator, value: ?Bytes, rules: []const Rule) Allocator.Error!?Error {
    for (rules) |rule| if (try rule.validate(allocator, value)) |issue| return issue;
    return null;
}
pub fn each(allocator: Allocator, values: []const Bytes, rules: []const Rule) Allocator.Error!?Failure {
    var errors = Errors{};
    for (values, 0..) |value, i| {
        if (try validate(allocator, value, rules)) |issue| try errors.field(allocator, try allocator.print("{d}", .{i}), issue);
    }
    return errors.filter();
}
pub const Key = struct { name: Bytes, rules: []const Rule, optional: bool = false };
pub const Value = union(enum) {
    absent,
    string: Bytes,
    boolean: bool,
    integer: i64,
    number: f64,
    list: []const Value,
    object: []const Pair,

    fn blank(self: Value) bool {
        return switch (self) {
            .absent => true,
            .string => |text| text.len == 0,
            .boolean => |flag| !flag,
            .integer => |integer| integer == 0,
            .number => |number| number == 0,
            .list => |items| items.len == 0,
            .object => |items| items.len == 0,
        };
    }
    fn equal(self: Value, other: Value) bool {
        return switch (self) {
            .absent => other == .absent,
            .string => |text| other == .string and mem.eql(u8, text, other.string),
            .boolean => |flag| other == .boolean and flag == other.boolean,
            .integer => |integer| other == .integer and integer == other.integer,
            .number => |number| other == .number and number == other.number,
            .list, .object => false,
        };
    }
};
pub const Pair = struct { name: Bytes, value: Value };
pub fn map(arena: Allocator, pairs: []const Pair, keys: []const Key, allow_extra: bool) Allocator.Error!?Failure {
    var errors = Errors{};
    for (keys) |key| {
        for (pairs) |pair| {
            if (!mem.eql(u8, key.name, pair.name)) continue;
            if (try validateValue(arena, pair.value, key.rules)) |failure| try errors.put(arena, key.name, failure);
            break;
        } else if (!key.optional) try errors.field(arena, key.name, newError("validation_key_missing", "required key is missing"));
    }
    if (!allow_extra) for (pairs) |pair| {
        for (keys) |key| {
            if (mem.eql(u8, key.name, pair.name)) break;
        } else try errors.field(arena, pair.name, newError("validation_key_unexpected", "key not expected"));
    };
    return errors.filter();
}

pub fn validateValue(arena: Allocator, value: Value, rules: []const Rule) Allocator.Error!?Failure {
    for (rules) |rule| {
        const failure: ?Error = switch (rule) {
            .required => required(value.blank()),
            .empty => empty(value.blank()),
            .nil => nil(value != .absent),
            .nil_or_not_empty => nilOrNotEmpty(if (value == .absent) null else value.blank()),
            .when => |branch| {
                if (try validateValue(arena, value, if (branch.condition) branch.yes else branch.no)) |err| return err;
                continue;
            },
            .custom => |custom| if (try validateValue(arena, value, custom.rule[0..1]) != null) custom.failure else null,
            .check => |callback| try callback(arena, value),
            .one_of => |options| blk: {
                if (value.blank()) break :blk null;
                for (options.values) |choice| {
                    if (value.equal(choice)) break :blk if (options.exclude) newError("validation_not_in_invalid", "must not be in list") else null;
                }
                break :blk if (options.exclude) null else newError("validation_in_invalid", "must be a valid value");
            },
            .bound => |limit| switch (value) {
                .integer => |number| try threshold(arena, number, limit.kind, limit.value),
                .number => |number| try threshold(arena, number, limit.kind, @floatFromInt(limit.value)),
                .absent => null,
                else => newError("validation_invalid_value", "must be a number"),
            },
            .keys => |spec| blk: {
                if (value == .absent) break :blk null;
                if (value != .object) break :blk newError("validation_invalid_value", "must be a map");
                if (try map(arena, value.object, spec.items, spec.allow_extra)) |err| return err;
                break :blk null;
            },
            .elements => |children| blk: {
                var nested = Errors{};
                switch (value) {
                    .list => |items| for (items, 0..) |item, index| {
                        if (try validateValue(arena, item, children)) |err| try nested.put(arena, try arena.print("{d}", .{index}), err);
                    },
                    .object => |items| for (items) |item| {
                        if (try validateValue(arena, item.value, children)) |err| try nested.put(arena, item.name, err);
                    },
                    else => break :blk newError("validation_invalid_value", "must be an iterable (map, slice or array)"),
                }
                if (nested.filter()) |err| return err;
                break :blk null;
            },
            .length => |bounds| switch (value) {
                .list => |items| try length(arena, items.len, bounds.min, bounds.max),
                .object => |items| try length(arena, items.len, bounds.min, bounds.max),
                .string => |text| try length(arena, text.len, bounds.min, bounds.max),
                .absent => null,
                else => newError("validation_invalid_value", "cannot get the length of int"),
            },
            else => switch (value) {
                .string => |text| try rule.validate(arena, text),
                .absent => try rule.validate(arena, null),
                else => if (value.blank()) null else newError("validation_invalid_value", "must be either a string or byte slice"),
            },
        };
        if (failure) |err| return .{ .leaf = err };
    }
    return null;
}
/// Date with PocketBase's DefaultDateLayout. Bounds must be normalized UTC strings.
pub fn date(input: Bytes, min: ?Bytes, max: ?Bytes) ?Error {
    if (input.len == 0) return null;
    var buffer: [24]u8 = undefined;
    const normalized = parseDate(input, &buffer) orelse return newError("validation_date_invalid", "must be a valid date");
    // Each `.?` follows its own null check.
    if ((min != null and mem.lessThan(u8, normalized, min.?)) or (max != null and mem.lessThan(u8, max.?, normalized))) {
        return newError("validation_date_out_of_range", "the date is out of range");
    }
    return null;
}
/// What Go's time.Parse takes for "2006-01-02 15:04:05.000Z", written in that exact shape.
fn parseDate(input: Bytes, buffer: *[24]u8) ?Bytes {
    const shape = "0000-00-00 00:00:00.000Z";
    // The hour may have one digit.
    const short = input.len == shape.len - 1;
    if (!short and input.len != shape.len) return null;
    if (short) {
        @memcpy(buffer[0..11], input[0..11]);
        buffer[11] = '0';
        @memcpy(buffer[12..], input[11..]);
    } else @memcpy(buffer, input);
    // The fraction is read as a signed number, and may follow a comma.
    if (buffer[19] == ',') buffer[19] = '.';
    if (buffer[20] == '+' or (buffer[20] == '-' and buffer[21] == '0' and buffer[22] == '0')) buffer[20] = '0';
    for (shape, buffer) |token, c| {
        if (if (token == '0') !std.ascii.isDigit(c) else token != c) return null;
    }
    const year = std.fmt.parseInt(u16, buffer[0..4], 10) catch return null;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const days = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const month = two(buffer[5..7]);
    if (month == 0 or month > 12 or two(buffer[8..10]) == 0 or two(buffer[8..10]) > days[month - 1]) return null;
    if (two(buffer[11..13]) > 23 or two(buffer[14..16]) > 59 or two(buffer[17..19]) > 59) return null;
    return buffer;
}
fn two(digits: Bytes) u8 {
    return (digits[0] - '0') * 10 + (digits[1] - '0');
}

test "ozzo TestMin and TestMax with times" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const early = "2000-01-01 00:00:00.000Z";
    const middle = "2000-06-01 00:00:00.000Z";
    const late = "2000-12-01 00:00:00.000Z";
    const cases = [_]struct { Bytes, Bound, Bytes, Bytes }{
        .{ middle, .min, middle, "" },
        .{ middle, .min, late, "" },
        .{ middle, .min, early, "must be no less than 2000-06-01 00:00:00 +0000 UTC" },
        .{ middle, .min, "", "" },
        .{ middle, .greater, middle, "must be greater than 2000-06-01 00:00:00 +0000 UTC" },
        .{ "", .min, middle, "" },
        .{ middle, .max, middle, "" },
        .{ middle, .max, early, "" },
        .{ middle, .max, late, "must be no greater than 2000-06-01 00:00:00 +0000 UTC" },
        .{ middle, .max, "", "" },
        .{ middle, .less, middle, "must be less than 2000-06-01 00:00:00 +0000 UTC" },
    };
    for (cases) |case| {
        const failure = try timeThreshold(allocator, case[2], case[1], case[0]);
        try std.testing.expectEqualStrings(case[3], if (failure) |issue| try issue.render(allocator) else "");
    }
    var errors = Errors{};
    try errors.field(allocator, "at", try timeThreshold(allocator, early, .min, "2000-06-01 10:20:30.120Z"));
    try std.testing.expectEqualStrings(
        "{\"at\":{\"code\":\"validation_min_greater_equal_than_required\",\"message\":\"Must be no less than 2000-06-01 10:20:30.12 +0000 UTC.\",\"params\":{\"threshold\":\"2000-06-01T10:20:30.12Z\"}}}",
        try errors.json(allocator, .pocketbase),
    );
}

test "Go formats of float parameters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const values = [_]f64{ 0, 2.5, 100000, 1000000, -1234567, 1234567.5, 0.0001, 0.00001, 1e21 };
    const wanted = [_]Bytes{ "0", "2.5", "100000", "1e+06", "-1.234567e+06", "1.2345675e+06", "0.0001", "1e-05", "1e+21" };
    for (values, wanted) |value, text| try std.testing.expectEqualStrings(text, try goFloat(allocator, value));
}

test "date as Go's time.Parse reads it" {
    for ([_]Bytes{ "2020-01-02 3:04:05.000Z", "2020-01-02 03:04:05,000Z", "2020-01-02 03:04:05.+12Z" }) |input| {
        try std.testing.expect(date(input, null, null) == null);
    }
    for ([_]Bytes{ "2020-1-02 03:04:05.000Z", "2020-01-02 24:00:00.000Z", "2020-01-02 03:04:05Z", "2020-01-02T03:04:05.000Z" }) |input| {
        try std.testing.expect(date(input, null, null) != null);
    }
}

test "ozzo TestLength and TestMatch with other types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bounds = Rule{ .length = .{ .min = 2, .max = 0 } };
    try std.testing.expect(try validateValue(allocator, .absent, &.{bounds}) == null);
    const number = (try validateValue(allocator, .{ .integer = 123 }, &.{bounds})).?;
    try std.testing.expectEqualStrings("cannot get the length of int", number.leaf.message);
    var pattern = try Regexp.compile(allocator, "[a-z]+");
    defer pattern.deinit();
    const cases = [_]struct { Value, Bytes }{
        .{ .{ .string = "abc" }, "" },
        .{ .{ .string = "" }, "" },
        .{ .{ .string = "123" }, "must be in a valid format" },
        .{ .absent, "" },
    };
    for (cases) |case| {
        const result = try validateValue(allocator, case[0], &.{.{ .match = &pattern }});
        try std.testing.expectEqualStrings(case[1], if (result) |failure| failure.leaf.message else "");
    }
}

test "ozzo Length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { usize, usize, Bytes, Bytes }{
        .{ 2, 4, "abc", "" },
        .{ 2, 4, "", "" },
        .{ 2, 4, "abcdf", "the length must be between 2 and 4" },
        .{ 0, 4, "ab", "" },
        .{ 0, 4, "abcde", "the length must be no more than 4" },
        .{ 2, 0, "ab", "" },
        .{ 2, 0, "a", "the length must be no less than 2" },
        .{ 2, 2, "abcdf", "the length must be exactly 2" },
        .{ 2, 2, "ab", "" },
        .{ 0, 0, "", "" },
        .{ 0, 0, "ab", "the value must be empty" },
    };
    for (cases) |case| {
        const failure = try length(allocator, case[2].len, case[0], case[1]);
        try std.testing.expectEqualStrings(case[3], if (failure) |issue| try issue.render(allocator) else "");
    }
}
test "ozzo is rules" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Rule, Bytes, Bytes, Bytes }{
        .{ .email_format, "test@example.com", "example.com", "must be a valid email address" },
        .{ .url, "http://example.com", "examplecom", "must be a valid URL" },
        .{ .domain, "example-domain.com", "localhost", "must be a valid domain" },
        .{ .host, "example.com", "abc%", "must be a valid IP address or DNS name" },
        .{ .json, "[1, 2]", "[1, 2,]", "must be in valid JSON format" },
        .{ .hex_color, "F00", "FTF", "must be a valid hexadecimal color code" },
    };
    for (cases) |case| {
        try std.testing.expect(try case[0].validate(allocator, case[1]) == null);
        const issue = (try case[0].validate(allocator, case[2])).?;
        try std.testing.expectEqualStrings(case[3], issue.message);
        try std.testing.expect(try case[0].validate(allocator, "") == null);
    }
}
test "nested errors and router safe parameters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fields = Errors{};
    var inner = Errors{};
    try inner.field(allocator, "err1", newError("test_code", "test_message"));
    try fields.put(allocator, "err3", inner.filter().?);
    try std.testing.expectEqualStrings("{\"err3\":{\"err1\":\"test_message\"}}", try fields.json(allocator, .ozzo));
    try std.testing.expectEqualStrings("{\"err3\":{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\"}}}", try fields.json(allocator, .pocketbase));
    var params = Errors{};
    try params.field(allocator, "err1", .{ .code = "test_code", .message = "test_message", .params = &.{.{ .name = "test", .value = .{ .integer = 123 } }} });
    try std.testing.expectEqualStrings("{\"err1\":{\"code\":\"test_code\",\"message\":\"Test_message.\",\"params\":{\"test\":123}}}", try params.json(allocator, .pocketbase));
}
test "ozzo Min" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expect(try threshold(allocator, @as(i64, 1), .min, 1) == null);
    try std.testing.expect(try threshold(allocator, @as(i64, 2), .min, 1) == null);
    try std.testing.expect(try threshold(allocator, @as(i64, 0), .min, 1) == null);
    try std.testing.expectEqualStrings("must be no less than 1", try (try threshold(allocator, @as(i64, -1), .min, 1)).?.render(allocator));
    try std.testing.expectEqualStrings("must be greater than 1", try (try threshold(allocator, @as(i64, 1), .greater, 1)).?.render(allocator));
}

test "ozzo Errors.Error and MarshalJSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fields = Errors{};
    try std.testing.expectEqualStrings("", try fields.render(allocator));
    try fields.field(allocator, "B", newError("", "B1"));
    try std.testing.expectEqualStrings("B: B1.", try fields.render(allocator));
    try fields.field(allocator, "C", newError("", "C1"));
    try fields.field(allocator, "A", newError("", "A1"));
    try std.testing.expectEqualStrings("A: A1; B: B1; C: C1.", try fields.render(allocator));
    var child = Errors{};
    try child.field(allocator, "2", newError("", "B1"));
    var root = Errors{};
    try root.field(allocator, "A", newError("", "A1"));
    try root.put(allocator, "B", child.filter().?);
    try std.testing.expectEqualStrings("{\"A\":\"A1\",\"B\":{\"2\":\"B1\"}}", try root.json(allocator, .ozzo));
}
test "ozzo Match and When" {
    const allocator = std.testing.allocator;
    var re = try Regexp.compile(allocator, "[a-z]+");
    defer re.deinit();
    const rules = [_]Rule{.{ .match = &re }};
    try std.testing.expect(try validate(allocator, "abc", &rules) == null);
    try std.testing.expect(try validate(allocator, "", &rules) == null);
    try std.testing.expect(try validate(allocator, null, &rules) == null);
    try std.testing.expectEqualStrings("must be in a valid format", (try validate(allocator, "123", &rules)).?.message);
    const conditional = Rule{ .when = .{ .condition = true, .yes = &.{.required} } };
    try std.testing.expectEqualStrings("cannot be blank", (try conditional.validate(allocator, null)).?.message);
}

test "ozzo Each Required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expect(try each(allocator, &.{ "value1", "value2", "value3" }, &.{.required}) == null);
    const result = (try each(allocator, &.{ "", "value2", "" }, &.{.required})).?;
    try std.testing.expectEqualStrings("0: cannot be blank; 2: cannot be blank.", try result.nested.render(allocator));
}
test "ozzo missing and optional map keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const pairs = [_]Pair{ .{ .name = "A", .value = .{ .string = "abc" } }, .{ .name = "B", .value = .{ .string = "xyz" } }, .{ .name = "c", .value = .{ .string = "abc" } }, .{ .name = "D", .value = .absent }, .{ .name = "F", .value = .absent } };
    const missing = (try map(allocator, &pairs, &.{.{ .name = "X", .rules = &.{} }}, true)).?;
    try std.testing.expectEqualStrings("X: required key is missing.", try missing.nested.render(allocator));
    try std.testing.expect(try map(allocator, &pairs, &.{.{ .name = "X", .rules = &.{}, .optional = true }}, true) == null);
}

test "ozzo Map and MapWithContext mixed values and extra keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = [_]Pair{
        .{ .name = "Name", .value = .{ .string = "name" } },
        .{ .name = "Value", .value = .{ .string = "demo" } },
        .{ .name = "Extra", .value = .{ .boolean = true } },
    };
    const keys = [_]Key{
        .{ .name = "Name", .rules = &.{.required} },
        .{ .name = "Value", .rules = &.{ .required, .{ .length = .{ .min = 5, .max = 10 } } } },
    };
    const errors = (try map(allocator, &fields, &keys, false)).?.nested;
    try std.testing.expectEqualStrings("Extra: key not expected; Value: the length must be between 5 and 10.", try errors.render(allocator));
    try std.testing.expectEqualStrings("validation_length_out_of_range", errors.entries.items[0].failure.leaf.code);
    try std.testing.expectEqualStrings("validation_key_unexpected", errors.entries.items[1].failure.leaf.code);
    const allowed = (try map(allocator, &fields, &keys, true)).?.nested;
    try std.testing.expectEqualStrings("Value: the length must be between 5 and 10.", try allowed.render(allocator));
}

test "ozzo ErrorObject ValidationError and Filter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var failure = newError("code", "msg");
    try std.testing.expectEqualStrings("code", failure.code);
    try std.testing.expectEqualStrings("msg", failure.message);
    failure = try failure.withParam(allocator, .{ .name = "A", .value = .{ .string = "B" } });
    try std.testing.expectEqualStrings("B", failure.params[0].value.string);
    failure.params = &.{.{ .name = "min", .value = .{ .integer = 1 } }};
    try std.testing.expect(failure.params[0].value.integer == 1);
    failure = newError("code", "A");
    failure = try failure.withParam(allocator, .{ .name = "key", .value = .{ .string = "val" } });
    try std.testing.expectEqualStrings("val", failure.params[0].value.string);
    failure.params = &.{ .{ .name = "A", .value = .{ .string = "val1" } }, .{ .name = "B", .value = .{ .string = "val2" } } };
    failure = try failure.withParam(allocator, .{ .name = "C", .value = .{ .string = "val3" } });
    failure.message = "{{.A}} {{.B}} {{.C}}";
    failure.code = "abc";
    try std.testing.expectEqualStrings("abc", failure.code);
    try std.testing.expectEqualStrings("val1 val2 val3", try failure.render(allocator));
    var errors = Errors{};
    try errors.field(allocator, "C", null);
    try std.testing.expect(errors.filter() == null);
    try errors.field(allocator, "B", newError("", "B1"));
    try errors.field(allocator, "A", newError("", "A1"));
    try std.testing.expectEqualStrings("A: A1; B: B1.", try errors.filter().?.nested.render(allocator));
}

test "ozzo date layout and MinMax" {
    try std.testing.expect(date("", null, null) == null);
    try std.testing.expect(date("2010-01-02 00:00:00.000Z", "2000-12-01 00:00:00.000Z", "2020-02-01 00:00:00.000Z") == null);
    try std.testing.expectEqualStrings("the date is out of range", date("1999-01-02 00:00:00.000Z", "2000-12-01 00:00:00.000Z", null).?.message);
    try std.testing.expectEqualStrings("must be a valid date", date("2009-02-29 21:00:57.000Z", null, null).?.message);
    try std.testing.expect(date("2000-02-29 00:00:00.000Z", null, null) == null);
}
test "ozzo Required NilOrNotEmpty Empty Nil When" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { Rule, Value, Bytes }{
        .{ .required, .{ .integer = 123 }, "" },
        .{ .required, .{ .string = "" }, "cannot be blank" },
        .{ .required, .{ .string = "123" }, "" },
        .{ .required, .{ .string = "" }, "cannot be blank" },
        .{ .required, .absent, "cannot be blank" },
        .{ .required, .{ .integer = 0 }, "cannot be blank" },
        .{ .nil_or_not_empty, .{ .integer = 123 }, "" },
        .{ .nil_or_not_empty, .{ .string = "" }, "cannot be blank" },
        .{ .nil_or_not_empty, .{ .string = "123" }, "" },
        .{ .nil_or_not_empty, .{ .string = "" }, "cannot be blank" },
        .{ .nil_or_not_empty, .absent, "" },
        .{ .empty, .{ .integer = 123 }, "must be blank" },
        .{ .empty, .{ .string = "" }, "" },
        .{ .empty, .{ .string = "123" }, "must be blank" },
        .{ .empty, .{ .string = "" }, "" },
        .{ .empty, .absent, "" },
        .{ .empty, .{ .integer = 1 }, "must be blank" },
        .{ .empty, .{ .integer = 0 }, "" },
        .{ .nil, .{ .integer = 123 }, "must be blank" },
        .{ .nil, .{ .string = "" }, "must be blank" },
        .{ .nil, .{ .string = "123" }, "must be blank" },
        .{ .nil, .{ .string = "" }, "must be blank" },
        .{ .nil, .absent, "" },
        .{ .nil, .{ .integer = 0 }, "must be blank" },
    };
    for (cases) |case| {
        const result = try validateValue(allocator, case[1], &.{case[0]});
        try std.testing.expectEqualStrings(case[2], if (result) |failure| failure.leaf.message else "");
        try std.testing.expect(try validateValue(allocator, case[1], &.{.{ .when = .{ .condition = false, .yes = &.{case[0]} } }}) == null);
    }
}
test "ozzo In and NotIn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const choices = [_]Value{ .{ .integer = 1 }, .{ .integer = 2 } };
    const cases = [_]struct { bool, []const Value, Value, Bytes }{
        .{ false, &choices, .{ .integer = 0 }, "" },
        .{ false, &choices, .{ .integer = 1 }, "" },
        .{ false, &choices, .{ .integer = 2 }, "" },
        .{ false, &choices, .{ .integer = 3 }, "must be a valid value" },
        .{ false, &.{}, .{ .integer = 3 }, "must be a valid value" },
        .{ false, &choices, .{ .string = "1" }, "must be a valid value" },
        .{ false, &choices, .{ .integer = 1 }, "" },
        .{ false, &choices, .absent, "" },
        .{ true, &choices, .{ .integer = 0 }, "" },
        .{ true, &choices, .{ .integer = 1 }, "must not be in list" },
        .{ true, &choices, .{ .integer = 2 }, "must not be in list" },
        .{ true, &choices, .{ .integer = 3 }, "" },
        .{ true, &.{}, .{ .integer = 3 }, "" },
        .{ true, &choices, .{ .string = "1" }, "" },
        .{ true, &choices, .{ .integer = 1 }, "must not be in list" },
        .{ true, &choices, .absent, "" },
    };
    for (cases) |case| {
        const result = try validateValue(allocator, case[2], &.{.{ .one_of = .{ .values = case[1], .exclude = case[0] } }});
        try std.testing.expectEqualStrings(case[3], if (result) |failure| failure.leaf.message else "");
    }
    try std.testing.expect(membership("\x01", &.{"\x01"}, false) == null);
}
test "ozzo Min Max numeric thresholds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    {
        const cases = [_]struct { i64, Bound, i64, Bytes }{
            .{ 1, .min, 1, "" },
            .{ 2, .min, 1, "" },
            .{ -1, .min, 1, "must be no less than 1" },
            .{ 0, .min, 1, "" },
            .{ 1, .greater, 1, "must be greater than 1" },
            .{ 2, .max, 2, "" },
            .{ 1, .max, 2, "" },
            .{ 3, .max, 2, "must be no greater than 2" },
            .{ 0, .max, 2, "" },
            .{ 2, .less, 2, "must be less than 2" },
        };
        for (cases) |case| {
            const result = try threshold(allocator, case[0], case[1], case[2]);
            try std.testing.expectEqualStrings(case[3], if (result) |failure| try failure.render(allocator) else "");
        }
    }
    {
        const cases = [_]struct { u64, Bound, u64, Bytes }{
            .{ 2, .min, 2, "" },
            .{ 3, .min, 2, "" },
            .{ 1, .min, 2, "must be no less than 2" },
            .{ 0, .min, 2, "" },
            .{ 2, .greater, 2, "must be greater than 2" },
            .{ 2, .max, 2, "" },
            .{ 1, .max, 2, "" },
            .{ 3, .max, 2, "must be no greater than 2" },
            .{ 0, .max, 2, "" },
            .{ 2, .less, 2, "must be less than 2" },
        };
        for (cases) |case| {
            const result = try threshold(allocator, case[0], case[1], case[2]);
            try std.testing.expectEqualStrings(case[3], if (result) |failure| try failure.render(allocator) else "");
        }
    }
    {
        const cases = [_]struct { f64, Bound, f64, Bytes }{
            .{ 2, .min, 2, "" },
            .{ 3, .min, 2, "" },
            .{ 1, .min, 2, "must be no less than 2" },
            .{ 0, .min, 2, "" },
            .{ 2, .greater, 2, "must be greater than 2" },
            .{ 2, .max, 2, "" },
            .{ 1, .max, 2, "" },
            .{ 3, .max, 2, "must be no greater than 2" },
            .{ 0, .max, 2, "" },
            .{ 2, .less, 2, "must be less than 2" },
        };
        for (cases) |case| {
            const result = try threshold(allocator, case[0], case[1], case[2]);
            try std.testing.expectEqualStrings(case[3], if (result) |failure| try failure.render(allocator) else "");
        }
    }
}
test "ozzo When and By" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const abc = Rule{ .custom = .{ .rule = &.{ .in = &.{"abc"} }, .failure = newError("", "wrong_abc") } };
    const me = Rule{ .custom = .{ .rule = &.{ .in = &.{"me"} }, .failure = newError("", "wrong_me") } };
    const cases = [_]struct { bool, Value, []const Rule, []const Rule, Bytes }{
        .{ true, .absent, &.{}, &.{}, "" },
        .{ true, .{ .string = "" }, &.{}, &.{}, "" },
        .{ true, .{ .string = "" }, &.{abc}, &.{}, "" },
        .{ true, .{ .integer = 12 }, &.{.required}, &.{}, "" },
        .{ true, .absent, &.{.required}, &.{}, "cannot be blank" },
        .{ true, .{ .string = "123" }, &.{abc}, &.{}, "wrong_abc" },
        .{ true, .{ .string = "abc" }, &.{abc}, &.{}, "" },
        .{ true, .{ .string = "abc" }, &.{ abc, abc }, &.{}, "" },
        .{ true, .{ .string = "abc" }, &.{ abc, me }, &.{}, "wrong_me" },
        .{ true, .{ .string = "me" }, &.{ abc, me }, &.{}, "wrong_abc" },
        .{ true, .{ .string = "me" }, &.{}, &.{abc}, "" },
        .{ false, .{ .string = "" }, &.{}, &.{}, "" },
        .{ false, .{ .string = "" }, &.{abc}, &.{}, "" },
        .{ false, .{ .string = "abc" }, &.{abc}, &.{}, "" },
        .{ false, .{ .string = "abc" }, &.{ abc, abc }, &.{}, "" },
        .{ false, .{ .string = "abc" }, &.{ abc, me }, &.{}, "" },
        .{ false, .{ .string = "me" }, &.{ abc, me }, &.{}, "" },
        .{ false, .{ .string = "" }, &.{ abc, me }, &.{}, "" },
        .{ false, .{ .string = "me" }, &.{}, &.{ abc, me }, "wrong_abc" },
    };
    for (cases) |case| {
        const result = try validateValue(allocator, case[1], &.{.{ .when = .{ .condition = case[0], .yes = case[2], .no = case[3] } }});
        try std.testing.expectEqualStrings(case[4], if (result) |failure| failure.leaf.message else "");
    }
}

test "ozzo By Each When with explicit arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Checks = struct {
        fn abc(_: Allocator, value: ?Bytes) Allocator.Error!?Error {
            return if (mem.eql(u8, value orelse "", "abc")) null else newError("", "must be abc");
        }
        fn contains(_: Allocator, argument: Bytes, value: ?Bytes) Allocator.Error!?Error {
            return if (mem.find(u8, value orelse "", argument) != null) null else newError("", "unexpected value");
        }
    };
    const callback = Rule{ .by = Checks.abc };
    try std.testing.expect(try callback.validate(allocator, "abc") == null);
    try std.testing.expectEqualStrings("must be abc", (try callback.validate(allocator, "xyz")).?.message);
    const texts = [_]Bytes{ "abc", "xyz" };
    for (texts) |argument| {
        const rule = Rule{ .with = .{ .argument = argument, .callback = Checks.contains } };
        for (texts) |text| {
            const valid = mem.eql(u8, text, argument);
            for ([_]bool{ true, false }) |condition| {
                const branch = Rule{ .when = .{ .condition = condition, .yes = &.{rule}, .no = &.{rule} } };
                const failure = try branch.validate(allocator, text);
                try std.testing.expectEqualStrings(if (valid) "" else "unexpected value", if (failure) |err| err.message else "");
            }
            const item = Value{ .string = text };
            const values = [_]Value{ .{ .list = &.{item} }, .{ .object = &.{.{ .name = "key", .value = item }} } };
            for (values, [_]Bytes{ "0: unexpected value.", "key: unexpected value." }) |value, expected| {
                const result = try validateValue(allocator, value, &.{.{ .elements = &.{rule} }});
                try std.testing.expectEqualStrings(if (valid) "" else expected, if (result) |err| try err.nested.render(allocator) else "");
            }
        }
    }
}

test "ozzo custom errors and string rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var pattern = try Regexp.compile(allocator, "[a-z]+");
    defer pattern.deinit();
    const cases = [_]struct { Rule, ?Bytes }{
        .{ .required, null },                                 .{ .nil_or_not_empty, "" },         .{ .nil, "abc" },                   .{ .empty, "abc" },
        .{ .{ .length = .{ .min = 10, .max = 20 } }, "abc" }, .{ .{ .match = &pattern }, "123" }, .{ .{ .in = &.{"me"} }, "not me" }, .{ .{ .not_in = &.{"me"} }, "me" },
        .{ .{ .date_time = .{} }, "invalid" },
    };
    for (&cases) |*case| {
        const original = (try case[0].validate(allocator, case[1])).?;
        const overridden = case[0].withError(newError("code", "abc"));
        const failure = (try overridden.validate(allocator, case[1])).?;
        try std.testing.expectEqualStrings("code", failure.code);
        try std.testing.expectEqualStrings("abc", failure.message);
        try std.testing.expectEqualStrings(original.message, (try case[0].validate(allocator, case[1])).?.message);
    }
    const me = Rule{ .in = &.{"me"} };
    const check = me.withError(newError("wrong_rule", "wrong"));
    for ([_]?Bytes{ "me", "", null }) |value| try std.testing.expect(try check.validate(allocator, value) == null);
    try std.testing.expectEqualStrings("wrong", (try check.validate(allocator, "not me")).?.message);
    try std.testing.expectEqualStrings("Wrong!", (try me.withError(newError("wrong_rule", "Wrong!")).validate(allocator, "not me")).?.message);
}

test "PocketBase file placeholders and JSON arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const failure = try newError("validation_invalid_file", "Invalid new files: {{.invalidFiles}}.").withParam(allocator, .{
        .name = "invalidFiles",
        .value = .{ .strings = &.{ "a", "b" } },
    });
    try std.testing.expectEqualStrings("Invalid new files: [a b].", try failure.render(allocator));
    var errors = Errors{};
    try errors.field(allocator, "files", failure);
    try std.testing.expectEqualStrings("{\"files\":{\"code\":\"validation_invalid_file\",\"message\":\"Invalid new files: [a b].\",\"params\":{\"invalidFiles\":[\"a\",\"b\"]}}}", try errors.json(allocator, .pocketbase));
}

test "ozzo Each and Validate nested collections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const empty_text = Value{ .string = "" };
    const first = Value{ .string = "value1" };
    const second = Value{ .string = "value2" };
    const cases = [_]struct { Value, Bytes }{
        .{ .{ .object = &.{} }, "" },
        .{ .{ .object = &.{ .{ .name = "key1", .value = first }, .{ .name = "key2", .value = second } } }, "" },
        .{ .{ .object = &.{ .{ .name = "key1", .value = empty_text }, .{ .name = "key2", .value = second }, .{ .name = "key3", .value = empty_text } } }, "key1: cannot be blank; key3: cannot be blank." },
        .{ .{ .object = &.{.{ .name = "", .value = .absent }} }, ": cannot be blank." },
        .{ .{ .object = &.{ .{ .name = "", .value = empty_text }, .{ .name = "key1", .value = .absent } } }, ": cannot be blank; key1: cannot be blank." },
        .{ .{ .list = &.{ .absent, .absent } }, "0: cannot be blank; 1: cannot be blank." },
    };
    const each_required = Rule{ .elements = &.{.required} };
    const invalid = (try validateValue(allocator, .absent, &.{each_required})).?;
    try std.testing.expectEqualStrings("must be an iterable (map, slice or array)", invalid.leaf.message);
    for (cases) |case| {
        const result = try validateValue(allocator, case[0], &.{each_required});
        try std.testing.expectEqualStrings(case[1], if (result) |failure| try failure.nested.render(allocator) else "");
    }
    const accepted = Rule{ .in = &.{"123"} };
    const check = accepted.withError(newError("", "error 123"));
    const good = Value{ .string = "123" };
    const each_check = Rule{ .elements = &.{check} };
    const list = (try validateValue(allocator, .{ .list = &.{ first, good, second } }, &.{each_check})).?;
    try std.testing.expectEqualStrings("0: error 123; 2: error 123.", try list.nested.render(allocator));
    const object = (try validateValue(allocator, .{ .object = &.{
        .{ .name = "a", .value = first }, .{ .name = "b", .value = good }, .{ .name = "c", .value = second },
    } }, &.{each_check})).?;
    try std.testing.expectEqualStrings("a: error 123; c: error 123.", try object.nested.render(allocator));
}
