// Ported from: migrations/1640988000_init.go (Register is not ported: app migrations are passed to
// `system.run`)
const system = @import("system.zig");
const Collection = @import("../core/Collection.zig");
const mfa = @import("../core/mfa_model.zig");
const otp = @import("../core/otp_model.zig");
const external_auth = @import("../core/external_auth_model.zig");
const auth_origin = @import("../core/auth_origin_model.zig");
const Tx = system.Tx;
const Bytes = []const u8;

pub const migration: system.Migrations.Migration = .{ .file = "1640988000_init.go", .up = up, .down = down };

const owner_rule = "@request.auth.id != '' && recordRef = @request.auth.id && collectionRef = @request.auth.collectionId";

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    try createParamsTable(tx);
    try tx.exec(
        \\CREATE TABLE `_collections` (
        \\    `id`         TEXT PRIMARY KEY DEFAULT ('r'||lower(hex(randomblob(7)))) NOT NULL,
        \\    `system`     BOOLEAN DEFAULT FALSE NOT NULL,
        \\    `type`       TEXT DEFAULT "base" NOT NULL,
        \\    `name`       TEXT UNIQUE NOT NULL,
        \\    `fields`     JSON DEFAULT "[]" NOT NULL,
        \\    `indexes`    JSON DEFAULT "[]" NOT NULL,
        \\    `listRule`   TEXT DEFAULT NULL,
        \\    `viewRule`   TEXT DEFAULT NULL,
        \\    `createRule` TEXT DEFAULT NULL,
        \\    `updateRule` TEXT DEFAULT NULL,
        \\    `deleteRule` TEXT DEFAULT NULL,
        \\    `options`    JSON DEFAULT "{}" NOT NULL,
        \\    `created`    TEXT DEFAULT (strftime('%Y-%m-%d %H:%M:%fZ')) NOT NULL,
        \\    `updated`    TEXT DEFAULT (strftime('%Y-%m-%d %H:%M:%fZ')) NOT NULL
        \\);
        \\
        \\CREATE INDEX IF NOT EXISTS idx__collections_type on `_collections` (`type`);
    );
    try createMfas(tx);
    try createOtps(tx);
    try createExternalAuths(tx);
    try createAuthOrigins(tx);
    try createSuperusers(tx);
    try createUsers(tx);
}

pub fn createParamsTable(tx: *Tx) !void {
    try tx.exec(
        \\CREATE TABLE `_params` (
        \\    `id`      TEXT PRIMARY KEY DEFAULT ('r'||lower(hex(randomblob(7)))) NOT NULL,
        \\    `value`   JSON DEFAULT NULL,
        \\    `created` TEXT DEFAULT (strftime('%Y-%m-%d %H:%M:%fZ')) NOT NULL,
        \\    `updated` TEXT DEFAULT (strftime('%Y-%m-%d %H:%M:%fZ')) NOT NULL
        \\);
    );
}

fn down(tx: *Tx, _: ?*anyopaque) anyerror!void {
    // Like Go, `_externalAuths` stays.
    for ([_]Bytes{ "users", "_superusers", mfa.collection_name, otp.collection_name, auth_origin.collection_name, "_params", "_collections" }) |name| {
        try tx.exec(try tx.arena.print("DROP TABLE `{s}`", .{name}));
    }
}

/// A system collection that its owner can see.
fn systemCollection(tx: *Tx, name: Bytes) !Collection {
    var c = try Collection.init(tx.arena, tx.app.io(), Collection.type_base, name, "");
    c.system = true;
    c.list_rule = owner_rule;
    c.view_rule = owner_rule;
    return c;
}

pub fn createMfas(tx: *Tx) !void {
    const a = tx.arena;
    var c = try systemCollection(tx, mfa.collection_name);
    try c.fields.add(a, .{ .text = .{ .name = "collectionRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "recordRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "method", .system = true, .required = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .system = true, .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .system = true, .on_create = true, .on_update = true } });
    try c.addIndex(a, "idx_mfas_collectionRef_recordRef", false, "collectionRef,recordRef", "");
    try tx.save(&c);
}

pub fn createOtps(tx: *Tx) !void {
    const a = tx.arena;
    var c = try systemCollection(tx, otp.collection_name);
    try c.fields.add(a, .{ .text = .{ .name = "collectionRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "recordRef", .system = true, .required = true } });
    // A low cost: it is not critical, and faster.
    try c.fields.add(a, .{ .password = .{ .name = "password", .system = true, .hidden = true, .required = true, .cost = 8 } });
    try c.fields.add(a, .{ .text = .{ .name = "sentTo", .system = true, .hidden = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .system = true, .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .system = true, .on_create = true, .on_update = true } });
    try c.addIndex(a, "idx_otps_collectionRef_recordRef", false, "collectionRef, recordRef", "");
    try tx.save(&c);
}

pub fn createAuthOrigins(tx: *Tx) !void {
    const a = tx.arena;
    var c = try systemCollection(tx, auth_origin.collection_name);
    c.delete_rule = owner_rule;
    try c.fields.add(a, .{ .text = .{ .name = "collectionRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "recordRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "fingerprint", .system = true, .required = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .system = true, .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .system = true, .on_create = true, .on_update = true } });
    try c.addIndex(a, "idx_authOrigins_unique_pairs", true, "collectionRef, recordRef, fingerprint", "");
    try tx.save(&c);
}

pub fn createExternalAuths(tx: *Tx) !void {
    const a = tx.arena;
    var c = try systemCollection(tx, external_auth.collection_name);
    c.delete_rule = owner_rule;
    try c.fields.add(a, .{ .text = .{ .name = "collectionRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "recordRef", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "provider", .system = true, .required = true } });
    try c.fields.add(a, .{ .text = .{ .name = "providerId", .system = true, .required = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .system = true, .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .system = true, .on_create = true, .on_update = true } });
    try c.addIndex(a, "idx_externalAuths_record_provider", true, "collectionRef, recordRef, provider", "");
    try c.addIndex(a, "idx_externalAuths_collection_provider", true, "collectionRef, provider, providerId", "");
    try tx.save(&c);
}

pub fn createSuperusers(tx: *Tx) !void {
    const a = tx.arena;
    var c = try Collection.init(a, tx.app.io(), Collection.type_auth, "_superusers", "");
    c.system = true;
    try c.fields.add(a, .{ .email = .{ .name = "email", .system = true, .required = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .system = true, .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .system = true, .on_create = true, .on_update = true } });
    c.auth.auth_token.duration = 86400; // 1 day
    try tx.save(&c);
}

fn createUsers(tx: *Tx) !void {
    const a = tx.arena;
    var c = try Collection.init(a, tx.app.io(), Collection.type_auth, "users", "_pb_users_auth_");
    const own = "id = @request.auth.id";
    c.list_rule = own;
    c.view_rule = own;
    c.create_rule = "";
    c.update_rule = own;
    c.delete_rule = own;
    try c.fields.add(a, .{ .text = .{ .name = "name", .max = 255 } });
    try c.fields.add(a, .{ .file = .{ .name = "avatar", .max_select = 1, .mime_types = &.{ "image/jpeg", "image/png", "image/svg+xml", "image/gif", "image/webp" } } });
    try c.fields.add(a, .{ .autodate = .{ .name = "created", .on_create = true } });
    try c.fields.add(a, .{ .autodate = .{ .name = "updated", .on_create = true, .on_update = true } });
    c.auth.oauth2.mapped_fields.name = "name";
    c.auth.oauth2.mapped_fields.avatar_url = "avatar";
    try tx.save(&c);
}
