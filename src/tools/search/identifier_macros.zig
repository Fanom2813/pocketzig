// Ported from: tools/search/identifier_macros.go
const std = @import("std");
const Value = @import("../../db/value.zig").Value;
const DateTime = @import("../types/DateTime.zig");
const Allocator = std.mem.Allocator;

const day_ns = std.time.ns_per_day;

/// Identifiers that stand for a moment, all in UTC.
pub const Macro = enum {
    @"@now",
    @"@yesterday",
    @"@tomorrow",
    @"@second",
    @"@minute",
    @"@hour",
    @"@day",
    @"@month",
    @"@weekday",
    @"@year",
    @"@todayStart",
    @"@todayEnd",
    @"@monthStart",
    @"@monthEnd",
    @"@yearStart",
    @"@yearEnd",

    /// Dates are text in the arena, the parts of a date are integers.
    pub fn value(macro: Macro, arena: Allocator, now: DateTime) Allocator.Error!Value {
        const utc: DateTime = .{ .ns = now.ns };
        const today: DateTime = .{ .ns = @divFloor(utc.ns, day_ns) * day_ns };
        var buffer: [48]u8 = undefined;
        const text = utc.string(&buffer);
        // "2006-01-02 15:04:05.000Z"
        const parts = struct {
            fn number(s: []const u8) u16 {
                return std.fmt.parseInt(u16, s, 10) catch 0;
            }
        };
        const month = parts.number(text[5..7]);
        const month_start = today.addDate(0, 0, 1 - @as(i32, parts.number(text[8..10])));
        const year_start = month_start.addDate(0, 1 - @as(i32, month), 0);
        const moment: DateTime = switch (macro) {
            .@"@second" => return .{ .integer = parts.number(text[17..19]) },
            .@"@minute" => return .{ .integer = parts.number(text[14..16]) },
            .@"@hour" => return .{ .integer = parts.number(text[11..13]) },
            .@"@day" => return .{ .integer = parts.number(text[8..10]) },
            .@"@month" => return .{ .integer = month },
            // 1970-01-01 was a Thursday, and Sunday is 0.
            .@"@weekday" => return .{ .integer = @intCast(@mod(@divFloor(utc.ns, day_ns) + 4, 7)) },
            .@"@year" => return .{ .integer = parts.number(text[0..4]) },
            .@"@now" => utc,
            .@"@yesterday" => utc.addDate(0, 0, -1),
            .@"@tomorrow" => utc.addDate(0, 0, 1),
            .@"@todayStart" => today,
            .@"@todayEnd" => today.add(day_ns - 1),
            .@"@monthStart" => month_start,
            .@"@monthEnd" => month_start.addDate(0, 1, 0).add(-1),
            .@"@yearStart" => year_start,
            .@"@yearEnd" => year_start.addDate(1, 0, 0).add(-1),
        };
        return .{ .text = try arena.dupe(u8, moment.string(&buffer)) };
    }
};

const testing = std.testing;

test "IdentifierMacros" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var now = DateTime.parse("2023-02-03 04:05:06Z");
    now.ns += 7;
    const expected = [_]struct { Macro, Value }{
        .{ .@"@now", .{ .text = "2023-02-03 04:05:06.000Z" } },
        .{ .@"@yesterday", .{ .text = "2023-02-02 04:05:06.000Z" } },
        .{ .@"@tomorrow", .{ .text = "2023-02-04 04:05:06.000Z" } },
        .{ .@"@second", .{ .integer = 6 } },
        .{ .@"@minute", .{ .integer = 5 } },
        .{ .@"@hour", .{ .integer = 4 } },
        .{ .@"@day", .{ .integer = 3 } },
        .{ .@"@month", .{ .integer = 2 } },
        .{ .@"@weekday", .{ .integer = 5 } },
        .{ .@"@year", .{ .integer = 2023 } },
        .{ .@"@todayStart", .{ .text = "2023-02-03 00:00:00.000Z" } },
        .{ .@"@todayEnd", .{ .text = "2023-02-03 23:59:59.999Z" } },
        .{ .@"@monthStart", .{ .text = "2023-02-01 00:00:00.000Z" } },
        .{ .@"@monthEnd", .{ .text = "2023-02-28 23:59:59.999Z" } },
        .{ .@"@yearStart", .{ .text = "2023-01-01 00:00:00.000Z" } },
        .{ .@"@yearEnd", .{ .text = "2023-12-31 23:59:59.999Z" } },
    };
    try testing.expectEqual(std.enums.values(Macro).len, expected.len);
    for (expected) |case| {
        errdefer std.debug.print("macro: {s}\n", .{@tagName(case[0])});
        const got = try case[0].value(arena.allocator(), now);
        switch (case[1]) {
            .text => |text| try testing.expectEqualStrings(text, got.text),
            else => try testing.expectEqual(case[1].integer, got.integer),
        }
    }
}
