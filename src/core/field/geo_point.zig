// Ported from: core/field_geo_point.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Point = @import("../../tools/types/json.zig").GeoPoint;

pub const GeoPoint = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    required: bool = false,

    pub fn columnType(_: *const GeoPoint) Bytes {
        return "JSON DEFAULT '{\"lon\":0,\"lat\":0}' NOT NULL";
    }

    /// `GeoPoint.Scan`: a point, its JSON text or an object with "lon" and "lat".
    pub fn prepareValue(_: *const GeoPoint, arena: Allocator, raw: Value) !Value {
        var point: Point = .{};
        switch (raw) {
            .geo => return raw,
            .null => {},
            .text, .json => |text| try point.scan(arena, text),
            else => {
                var out: std.Io.Writer.Allocating = .init(arena);
                try raw.write(arena, &out.writer);
                try point.scan(arena, out.written());
            },
        }
        return .{ .geo = point };
    }

    pub fn validateValue(f: *const GeoPoint, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .geo) return fields.unsupported_value;
        const point = raw.geo;
        if (point.lat == 0 and point.lon == 0) return if (f.required) validation.err_required else null;
        if (point.lat < -90 or point.lat > 90) {
            return validation.newError("validation_invalid_latitude", "Latitude must be between -90 and 90 degrees.");
        }
        if (point.lon < -180 or point.lon > 180) {
            return validation.newError("validation_invalid_longitude", "Longitude must be between -180 and 180 degrees.");
        }
        return null;
    }

    pub fn validateSettings(f: *const GeoPoint, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
    }
};
