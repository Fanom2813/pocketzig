// Ported from: core/field_email.go
const std = @import("std");
const fields = @import("../field.zig");
const validation = @import("../../tools/validation/validation.zig");
const Value = @import("../value.zig").Value;
const App = @import("../App.zig");
const Record = @import("../Record.zig");
const Collection = @import("../Collection.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Email = struct {
    name: Bytes = "",
    id: Bytes = "",
    system: bool = false,
    hidden: bool = false,
    presentable: bool = false,
    help: Bytes = "",
    except_domains: []const Bytes = &.{},
    only_domains: []const Bytes = &.{},
    required: bool = false,

    pub fn columnType(_: *const Email) Bytes {
        return "TEXT DEFAULT '' NOT NULL";
    }

    pub fn prepareValue(_: *const Email, arena: Allocator, raw: Value) !Value {
        return .{ .text = try raw.toString(arena) };
    }

    pub fn validateValue(f: *const Email, _: App, record: *Record) !?validation.Error {
        const raw = record.getRaw(f.name);
        if (raw != .text) return fields.unsupported_value;
        const value = raw.text;
        if (value.len == 0) return if (f.required) validation.err_required else null;
        if (!validation.is.emailFormat(value)) {
            return validation.newError("validation_is_email", "must be a valid email address");
        }
        const domain = value[if (std.mem.findScalarLast(u8, value, '@')) |at| at + 1 else 0..];
        if (!allowedDomain(domain, f.only_domains, f.except_domains)) {
            return validation.newError("validation_email_domain_not_allowed", "Email domain is not allowed");
        }
        return null;
    }

    pub fn validateSettings(f: *const Email, arena: Allocator, _: App, _: *const Collection, errors: *validation.Errors) !void {
        try fields.validateCommon(arena, errors, f.id, f.name, f.help);
        try checkDomainLists(arena, errors, f.only_domains, f.except_domains);
    }
};

pub fn allowedDomain(domain: Bytes, only: []const Bytes, except: []const Bytes) bool {
    if (only.len > 0 and !contains(only, domain)) return false;
    return !contains(except, domain);
}

fn contains(list: []const Bytes, item: Bytes) bool {
    for (list) |other| if (std.mem.eql(u8, other, item)) return true;
    return false;
}

/// The "onlyDomains" and "exceptDomains" options: only one of the lists, with domain names.
pub fn checkDomainLists(arena: Allocator, errors: *validation.Errors, only: []const Bytes, except: []const Bytes) !void {
    const lists = [_]struct { Bytes, []const Bytes, []const Bytes }{
        .{ "exceptDomains", except, only },
        .{ "onlyDomains", only, except },
    };
    for (lists) |list| {
        if (list[2].len > 0) {
            try errors.field(arena, list[0], validation.empty(list[1].len == 0));
        } else if (try validation.each(arena, list[1], &.{.domain})) |failure| {
            try errors.put(arena, list[0], failure);
        }
    }
}
