// Ported from: core/field_geo_point_test.go
const std = @import("std");
const testing = std.testing;
const fields = @import("../field.zig");
const Field = fields.Field;
const Env = @import("tests.zig").Env;
const json = @import("../../tools/json.zig");
const Value = @import("../value.zig").Value;
const Bytes = []const u8;

test "geoPoint field: prepare values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const zero = "{\"lon\":0,\"lat\":0}";
    const point = "{\"lon\":10,\"lat\":20}";
    // Go's nil, "", bytes, maps, point and pointer to a point.
    const prepared = [_]struct { Value, Bytes }{
        .{ .null, zero },
        .{ .{ .text = "" }, zero },
        .{ .{ .json = "" }, zero },
        .{ .fromJson(try json.parse(a, "{}", .strict)), zero },
        .{ .{ .geo = .{ .lon = 10, .lat = 20 } }, point },
        .{ .{ .json = "{\"lon\": 10, \"lat\": 20}" }, point },
        .{ .{ .text = "{\"lon\": 10, \"lat\": 20}" }, point },
        .{ .fromJson(try json.parse(a, point, .strict)), point },
        .{ .fromJson(try json.parse(a, "{\"lon\":10.0,\"lat\":20.0}", .strict)), point },
    };
    for (prepared) |s| try env.expectJson(s[1], try Field.init(.geo_point).prepareValue(a, s[0]));
}

test "geoPoint field: validate values" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.expectValue(.{ .geo_point = .{ .name = "test" } }, "test", .{ .integer = 123 }, true);
    const Case = struct { bool, f64, f64, bool };
    // required, lon, lat, error
    const cases = [_]Case{
        .{ false, 0, 0, false },   .{ true, 0, 0, true },       .{ true, 0, 1, false },
        .{ true, 1, 0, false },    .{ true, -1, -2, false },    .{ false, 0, -90.1, true },
        .{ false, 0, 90.1, true }, .{ false, -180.1, 0, true }, .{ false, 180.1, 0, true },
    };
    for (cases) |s| {
        const f: Field = .{ .geo_point = .{ .name = "test", .required = s[0] } };
        try env.expectValue(f, "test", .{ .geo = .{ .lon = s[1], .lat = s[2] } }, s[3]);
    }
}
