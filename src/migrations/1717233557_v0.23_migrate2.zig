// Ported from: migrations/1717233557_v0.23_migrate2.go
const system = @import("system.zig");
const collections = @import("../core/collections.zig");
const Tx = system.Tx;

pub const migration: system.Migrations.Migration = .{ .file = "1717233557_v0.23_migrate2.go", .up = up };

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try tx.exec("CREATE INDEX IF NOT EXISTS idx__collections_type on `_collections` (`type`);");
    // Reset the delete rule of mfas and otps.
    for ([_][]const u8{ "_mfas", "_otps" }) |name| {
        const c = try collections.findByNameOrId(tx.app, tx.arena, name);
        if (c.delete_rule == null) continue;
        c.delete_rule = null;
        try tx.saveNoValidate(c);
    }
}
