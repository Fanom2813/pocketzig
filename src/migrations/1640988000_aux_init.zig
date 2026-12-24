// Ported from: migrations/1640988000_aux_init.go
const system = @import("system.zig");
const table = @import("../db/table.zig");
const Tx = system.Tx;

pub const migration: system.Migrations.Migration = .{
    .file = "1640988000_aux_init.go",
    .up = up,
    .down = down,
    .reapply_condition = missing,
};

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try tx.app.auxExec(
        \\CREATE TABLE IF NOT EXISTS `_logs` (
        \\    `id`      TEXT PRIMARY KEY DEFAULT ('r'||lower(hex(randomblob(7)))) NOT NULL,
        \\    `level`   INTEGER DEFAULT 0 NOT NULL,
        \\    `message` TEXT DEFAULT "" NOT NULL,
        \\    `data`    JSON DEFAULT "{}" NOT NULL,
        \\    `created` TEXT DEFAULT (strftime('%Y-%m-%d %H:%M:%fZ')) NOT NULL
        \\);
        \\
        \\CREATE INDEX IF NOT EXISTS idx_logs_level on `_logs` (`level`);
        \\CREATE INDEX IF NOT EXISTS idx_logs_message on `_logs` (`message`);
        \\CREATE INDEX IF NOT EXISTS idx_logs_created_hour on `_logs` (strftime('%Y-%m-%d %H:00:00', `created`));
    , &.{}, null);
}

fn down(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try tx.app.auxExec("DROP TABLE `_logs`", &.{}, null);
}

fn missing(tx: *Tx, _: *system.Migrations.Runner, _: []const u8, _: ?*anyopaque) anyerror!bool {
    var lease = try tx.app.auxReader();
    defer lease.release();
    return !table.exists(lease.connection, "_logs");
}
