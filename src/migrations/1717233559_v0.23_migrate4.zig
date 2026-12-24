// Ported from: migrations/1717233559_v0.23_migrate4.go
const system = @import("system.zig");
const collections = @import("../core/collections.zig");
const Tx = system.Tx;

pub const migration: system.Migrations.Migration = .{ .file = "1717233559_v0.23_migrate4.go", .up = up };

/// Adds the sentTo field of OTPs.
fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    const c = try collections.findByNameOrId(tx.app, tx.arena, "_otps");
    if (c.fields.getByName("sentTo") != null) return;
    try c.fields.add(tx.arena, .{ .text = .{ .name = "sentTo", .system = true, .hidden = true } });
    try tx.save(c);
}
