// Ported from: migrations/1763020353_update_default_auth_alert_templates.go
const std = @import("std");
const system = @import("system.zig");
const collections = @import("../core/collections.zig");
const templates = @import("../core/collection_templates.zig");
const Tx = system.Tx;
const Bytes = []const u8;

pub const migration: system.Migrations.Migration = .{
    .file = "1763020353_update_default_auth_alert_templates.go",
    .up = up,
    .down = down,
};

const old_template: Bytes =
    \\<p>Hello,</p>
    \\<p>We noticed a login to your {APP_NAME} account from a new location.</p>
    \\<p>If this was you, you may disregard this email.</p>
    \\<p><strong>If this wasn't you, you should immediately change your {APP_NAME} account password to revoke access from all other locations.</strong></p>
    \\<p>
    \\  Thanks,<br/>
    \\  {APP_NAME} team
    \\</p>
;

fn replace(tx: *Tx, from: Bytes, to: Bytes) !void {
    for (try collections.findAll(tx.app, tx.arena, &.{"auth"})) |c| {
        const template = &c.auth.auth_alert.email_template;
        if (!std.mem.eql(u8, template.body, from)) continue;
        template.body = to;
        try tx.save(c);
    }
}

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try replace(tx, old_template, templates.auth_alert.body);
}

fn down(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try replace(tx, templates.auth_alert.body, old_template);
}
