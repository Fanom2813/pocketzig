// Ported from: core/field_url.go
const std = @import("std");
const fields = @import("../field.zig");
const email = @import("email.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Url = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    except_domains: []const Bytes = &.{},
    only_domains: []const Bytes = &.{},
    required: bool = false,

    pub fn columnType(_: *const Url) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Url, arena: Allocator, raw: Value) !Value {
        return .{ .text = try raw.toString(arena) };
    }

    pub fn validateValue(f: *const Url, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .text) return fields.unsupported_value;
        const value = raw.text;
        if (value.len == 0) return if (f.required) validation.err_required else null;
        if (!try validation.is.urlWith(record.arena, value)) {
            return validation.newError("validation_invalid_url", "Must be a valid url");
        }
        if (!email.allowedDomain(try host(record.arena, value), f.only_domains, f.except_domains)) {
            return validation.newError("validation_url_domain_not_allowed", "Url domain is not allowed");
        }
        return null;
    }

    pub fn validateSettings(f: *const Url, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try email.checkDomainLists(arena, errors, f.only_domains, f.except_domains);
    }
};

/// The `Host` of Go's `url.Parse`, with its port: "" without "//" after the scheme.
fn host(arena: Allocator, url: Bytes) !Bytes {
    var rest = url[0 .. std.mem.findScalar(u8, url, '#') orelse url.len];
    var scheme = false;
    for (rest, 0..) |c, i| {
        if (std.ascii.isAlphabetic(c)) continue;
        if (i > 0 and (std.ascii.isDigit(c) or c == '+' or c == '-' or c == '.')) continue;
        if (i > 0 and c == ':') {
            rest = rest[i + 1 ..];
            scheme = true;
        }
        break;
    }
    rest = rest[0 .. std.mem.findScalar(u8, rest, '?') orelse rest.len];
    if (!std.mem.startsWith(u8, rest, "//")) return "";
    if (!scheme and std.mem.startsWith(u8, rest, "///")) return "";
    var authority = rest[2..];
    authority = authority[0 .. std.mem.findScalar(u8, authority, '/') orelse authority.len];
    if (std.mem.findScalarLast(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, authority));
}

test "host of a url" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2]Bytes{
        .{ "https://example.com", "example.com" }, .{ "http://a:b@example.com:8090/x?y#z", "example.com:8090" },
        .{ "example.com", "" },                    .{ "example.com/path", "" },
        .{ "//example.com?q=//x", "example.com" }, .{ "mailto:a@example.com", "" },
        .{ "https://[::1]:80/", "[::1]:80" },
    };
    for (cases) |s| try std.testing.expectEqualStrings(s[1], try host(arena.allocator(), s[0]));
}
