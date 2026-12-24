// Ported from: migrations/1717233558_v0.23_migrate3.go
//! Normalizes the ids of the system collections and of their system fields.
const std = @import("std");
const system = @import("system.zig");
const collections = @import("../core/collections.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const auth_origins = @import("../core/auth_origin_query.zig");
const mfas = @import("../core/mfa_query.zig");
const otps = @import("../core/otp_query.zig");
const Collection = @import("../core/Collection.zig");
const Tx = system.Tx;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const migration: system.Migrations.Migration = .{ .file = "1717233558_v0.23_migrate3.go", .up = up };

fn checksum(arena: Allocator, prefix: Bytes, parts: []const Bytes) !Bytes {
    var crc: std.hash.Crc32 = .init();
    for (parts) |part| crc.update(part);
    return arena.print("{s}{d}", .{ prefix, crc.final() });
}

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    for ([_]Bytes{ "_mfas", "_otps", "_externalAuths", "_authOrigins", "_superusers" }) |name| {
        const c = collections.findByNameOrId(tx.app, tx.arena, name) catch |err| switch (err) {
            error.NoRows => continue,
            else => return err,
        };
        try normalize(tx, c);
    }
}

fn normalize(tx: *Tx, c: *Collection) !void {
    const arena = tx.arena;
    const original = c.id;
    const all = try collections.findAll(tx.app, arena, &.{});
    const references = try collections.findReferences(arena, all, original, &.{original});
    const origins_of = try auth_origins.findAllByCollection(tx.app, arena, original);
    const mfas_of = try mfas.findAllByCollection(tx.app, arena, original);
    const otps_of = try otps.findAllByCollection(tx.app, arena, original);

    var changed = false;
    const id = try checksum(arena, "pbc_", &.{ c.type, c.name });
    if (!std.mem.eql(u8, c.id, id)) {
        c.id = id;
        changed = true;
    }
    for (c.fields.list.items) |*f| {
        switch (f.*) {
            inline else => |*own| {
                if (!own.system) continue;
                const field_id = try checksum(arena, @tagName(f.*), &.{own.name});
                if (std.mem.eql(u8, own.id, field_id)) continue;
                own.id = field_id;
                changed = true;
            },
        }
    }
    if (!changed) return;

    var fields: std.Io.Writer.Allocating = .init(arena);
    try c.fields.write(arena, &fields.writer);
    try tx.connection().exec("UPDATE `_collections` SET `id`=?, `fields`=? WHERE `id`=?", &.{
        .{ .text = c.id }, .{ .text = fields.written() }, .{ .text = original },
    });
    try tx.app.reloadCollections();

    for (references) |reference| {
        const other = try collections.findByNameOrId(tx.app, arena, reference.collection.id);
        for (other.fields.list.items) |*f| {
            if (f.* == .relation and std.mem.eql(u8, f.relation.collection_id, original)) f.relation.collection_id = c.id;
        }
        try tx.saveNoValidate(other);
    }
    inline for (.{ mfas_of, otps_of, origins_of }) |items| {
        for (items) |item| {
            try item.setCollectionRef(c.id);
            var failure: events.Failure = .{};
            try db.saveNoValidate(tx.app, arena, .{ .record = item.record }, &failure);
        }
    }
}
