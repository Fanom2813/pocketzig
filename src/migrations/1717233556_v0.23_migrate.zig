// Ported from: migrations/1717233556_v0.23_migrate.go
//! The upgrade of the data of v0.22 and older: its collections, admins, settings and external auths.
const std = @import("std");
const system = @import("system.zig");
const init = @import("1640988000_init.zig");
const json = @import("../tools/json.zig");
const table = @import("../db/table.zig");
const query = @import("../db/query.zig");
const encrypt = @import("../tools/security/encrypt.zig");
const events = @import("../core/events.zig");
const db = @import("../core/db.zig");
const Value = @import("../core/value.zig").Value;
const DbValue = @import("../db/value.zig").Value;
const Collection = @import("../core/Collection.zig");
const collections = @import("../core/collections.zig");
const settings_query = @import("../core/settings_query.zig");
const Tx = system.Tx;
const Json = json.Value;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const migration: system.Migrations.Migration = .{ .file = "1717233556_v0.23_migrate.go", .up = up };

fn up(tx: *Tx, _: ?*anyopaque) anyerror!void {
    // Data of v0.23 and newer has both.
    if (table.exists(tx.connection(), "_mfas") and table.exists(tx.connection(), "_authOrigins")) return;

    const old = try loadOldSettings(tx);
    try migrateOldCollections(tx, old);
    try migrateSuperusers(tx, old);
    try migrateSettings(tx, old);
    try migrateExternalAuths(tx);
    try init.createMfas(tx);
    try init.createOtps(tx);
    try init.createAuthOrigins(tx);

    const logs = try std.fs.path.join(tx.arena, &.{ tx.app.shared.data_dir, "logs.db" });
    std.Io.Dir.cwd().deleteFile(tx.app.io(), logs) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("Failed to delete old logs.db file: {t}", .{err}),
    };
}

fn run(tx: *Tx, q: query.Query) !void {
    const compiled = try q.compile(tx.arena);
    try tx.connection().exec(compiled.sql, compiled.values);
}

// -------------------------------------------------------------------
// JSON
// -------------------------------------------------------------------

/// getMapVal: `.null` when there is none.
fn pick(source: Json, comptime path: anytype) Json {
    var value = source;
    inline for (path) |key| value = value.get(key) orelse return .null;
    return value;
}

fn text(tx: *Tx, value: Json) !Bytes {
    return Value.fromJson(value).toString(tx.arena);
}
fn boolean(value: Json) bool {
    return Value.fromJson(value).toBool();
}
fn integer(value: Json) i64 {
    return Value.fromJson(value).toInt();
}

/// cast.ToStringSlice: the items of a list, or the words of a text.
fn strings(tx: *Tx, value: Json) !Json {
    var result: std.ArrayList(Json) = .empty;
    switch (value) {
        .array => |items| for (items) |item| try result.append(tx.arena, .{ .string = try text(tx, item) }),
        .string => |s| {
            var words = std.mem.tokenizeAny(u8, s, &std.ascii.whitespace);
            while (words.next()) |word| try result.append(tx.arena, .{ .string = word });
        },
        else => {},
    }
    return .{ .array = result.items };
}

/// A JSON value of a literal: structs become objects.
fn make(arena: Allocator, value: anytype) Allocator.Error!Json {
    const T = @TypeOf(value);
    if (T == Json) return value;
    switch (@typeInfo(T)) {
        .bool => return .{ .bool = value },
        .int, .comptime_int => return .{ .integer = value },
        .null => return .null,
        .@"struct" => |info| {
            var object: json.Object = .empty;
            inline for (info.field_names) |name| try object.put(arena, name, try make(arena, @field(value, name)));
            return .{ .object = object };
        },
        else => return .{ .string = value },
    }
}

fn encode(arena: Allocator, value: Json) !Bytes {
    var out: std.Io.Writer.Allocating = .init(arena);
    try value.write(arena, &out.writer);
    return out.written();
}

fn parseOr(tx: *Tx, raw: ?Bytes, empty: Json) !Json {
    const bytes = raw orelse return empty;
    if (bytes.len == 0) return empty;
    const value = try json.parse(tx.arena, bytes, .strict);
    return if (value == .null) empty else value;
}

// -------------------------------------------------------------------
// settings
// -------------------------------------------------------------------

fn loadOldSettings(tx: *Tx) !Json {
    const raw = blk: {
        const statement = try tx.connection().prepare("SELECT `value` FROM `_params` WHERE `key`='settings' LIMIT 1");
        defer statement.finish();
        if (!try statement.step()) return error.NoRows;
        break :blk try columnText(tx, statement, 0) orelse "";
    };
    plain: {
        const value = json.parse(tx.arena, raw, .strict) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :plain,
        };
        if (value == .object) return value;
    }
    const key = tx.app.shared.encryption_key;
    if (key.len == 0) {
        std.log.warn("invalid settings db data or missing encryption key", .{});
        return error.InvalidSettingsOrMissingEncryptionKey;
    }
    return json.parse(tx.arena, try encrypt.decrypt(tx.arena, raw, key), .strict);
}

fn columnText(tx: *Tx, statement: anytype, index: usize) !?Bytes {
    return switch (statement.column(index)) {
        .text, .blob => |x| try tx.arena.dupe(u8, x),
        else => null,
    };
}

fn s3Config(tx: *Tx, source: Json) !@import("../core/settings_model.zig").S3 {
    return .{
        .enabled = boolean(pick(source, .{"enabled"})),
        .bucket = try text(tx, pick(source, .{"bucket"})),
        .region = try text(tx, pick(source, .{"region"})),
        .endpoint = try text(tx, pick(source, .{"endpoint"})),
        .access_key = try text(tx, pick(source, .{"accessKey"})),
        .secret = try text(tx, pick(source, .{"secret"})),
        .force_path_style = boolean(pick(source, .{"forcePathStyle"})),
    };
}

fn migrateSettings(tx: *Tx, old: Json) !void {
    try run(tx, try query.renameTable(tx.arena, "_params", "_params_old"));
    try init.createParamsTable(tx);

    var s = try settings_query.cloneCurrent(tx.app, tx.arena);
    s.meta.app_name = try text(tx, pick(old, .{ "meta", "appName" }));
    const url = try text(tx, pick(old, .{ "meta", "appUrl" }));
    s.meta.app_url = if (std.mem.endsWith(u8, url, "/")) url[0 .. url.len - 1] else url;
    s.meta.hide_controls = boolean(pick(old, .{ "meta", "hideControls" }));
    s.meta.sender_name = try text(tx, pick(old, .{ "meta", "senderName" }));
    s.meta.sender_address = try text(tx, pick(old, .{ "meta", "senderAddress" }));

    s.logs.max_days = integer(pick(old, .{ "logs", "maxDays" }));
    s.logs.min_level = integer(pick(old, .{ "logs", "minLevel" }));
    s.logs.log_ip = boolean(pick(old, .{ "logs", "logIp" }));

    s.smtp.enabled = boolean(pick(old, .{ "smtp", "enabled" }));
    s.smtp.port = integer(pick(old, .{ "smtp", "port" }));
    s.smtp.host = try text(tx, pick(old, .{ "smtp", "host" }));
    s.smtp.username = try text(tx, pick(old, .{ "smtp", "username" }));
    s.smtp.password = try text(tx, pick(old, .{ "smtp", "password" }));
    s.smtp.auth_method = try text(tx, pick(old, .{ "smtp", "authMethod" }));
    s.smtp.tls = boolean(pick(old, .{ "smtp", "tls" }));
    s.smtp.local_name = try text(tx, pick(old, .{ "smtp", "localName" }));

    s.backups.cron = try text(tx, pick(old, .{ "backups", "cron" }));
    s.backups.cron_max_keep = integer(pick(old, .{ "backups", "cronMaxKeep" }));
    s.backups.s3 = try s3Config(tx, pick(old, .{ "backups", "s3" }));
    s.s3 = try s3Config(tx, pick(old, .{"s3"}));

    var failure: events.Failure = .{};
    settings_query.save(tx.app, tx.arena, &s, &failure) catch |err| {
        std.log.warn("failed to migrate settings: {s}", .{db.describe(tx.arena, err, failure) catch @errorName(err)});
        return err;
    };
    try tx.exec("DROP TABLE `_params_old`");
}

// -------------------------------------------------------------------
// admins and external auths
// -------------------------------------------------------------------

fn migrateSuperusers(tx: *Tx, old: Json) !void {
    try init.createSuperusers(tx);
    const c = try collections.findByNameOrId(tx.app, tx.arena, "_superusers");
    inline for (.{
        .{ &c.auth.auth_token, "adminAuthToken" },
        .{ &c.auth.password_reset_token, "adminPasswordResetToken" },
        .{ &c.auth.file_token, "adminFileToken" },
    }) |item| {
        const secret = try text(tx, pick(old, .{ item[1], "secret" }));
        if (secret.len > 0) item[0].secret = secret;
        const duration = integer(pick(old, .{ item[1], "duration" }));
        if (duration != 0) item[0].duration = duration;
    }
    try tx.save(c);
    try tx.exec("INSERT INTO `_superusers` (`id`, `verified`, `email`, `password`, `tokenKey`, `created`, `updated`) " ++
        "SELECT `id`, true, `email`, `passwordHash`, `tokenKey`, `created`, `updated` FROM `_admins`");
    try tx.exec("DROP TABLE `_admins`");
}

fn migrateExternalAuths(tx: *Tx) !void {
    try run(tx, try query.renameTable(tx.arena, "_externalAuths", "_externalAuths_old"));
    try init.createExternalAuths(tx);
    try tx.exec("INSERT INTO `_externalAuths` (`id`, `collectionRef`, `recordRef`, `provider`, `providerId`, `created`, `updated`) " ++
        "SELECT `id`, `collectionId`, `recordId`, `provider`, `providerId`, `created`, `updated` FROM `_externalAuths_old`");
    try tx.exec("DROP TABLE `_externalAuths_old`");
}

// -------------------------------------------------------------------
// collections
// -------------------------------------------------------------------

const OldCollection = struct {
    id: Bytes,
    name: Bytes,
    type: Bytes,
    schema: ?Bytes,
    indexes: ?Bytes,
    options: ?Bytes,
    /// list, view, create, update and delete.
    rules: [5]?Bytes,
};

fn readOldCollections(tx: *Tx) ![]const OldCollection {
    const statement = try tx.connection().prepare("SELECT `id`, `name`, `type`, `schema`, `indexes`, `options`, " ++
        "`listRule`, `viewRule`, `createRule`, `updateRule`, `deleteRule` FROM `_collections`");
    defer statement.finish();
    var result: std.ArrayList(OldCollection) = .empty;
    while (try statement.step()) {
        var c: OldCollection = .{
            .id = try columnText(tx, statement, 0) orelse "",
            .name = try columnText(tx, statement, 1) orelse "",
            .type = try columnText(tx, statement, 2) orelse "",
            .schema = try columnText(tx, statement, 3),
            .indexes = try columnText(tx, statement, 4),
            .options = try columnText(tx, statement, 5),
            .rules = undefined, // all five are set below
        };
        for (&c.rules, 6..) |*rule, column| rule.* = try columnText(tx, statement, column);
        try result.append(tx.arena, c);
    }
    return result.items;
}

fn migrateRule(tx: *Tx, rule: Bytes) !Bytes {
    return std.mem.replaceOwned(u8, tx.arena, rule, "@request.data", "@request.body");
}

/// The id of the system fields that this migration adds.
fn fieldId(tx: *Tx, comptime kind: Bytes, name: Bytes) !Bytes {
    return tx.arena.print(kind ++ "{d}", .{std.hash.Crc32.hash(name)});
}

/// toBoolField and the others: the old `options` become settings of the field.
fn migrateField(tx: *Tx, data: Json) !Json {
    const a = tx.arena;
    const kind = try text(tx, pick(data, .{"type"}));
    const known = std.meta.stringToEnum(enum { @"bool", number, text, url, email, editor, date, select, json, relation, file }, kind) orelse return data;
    var out: json.Object = .empty;
    const Put = struct {
        fn all(arena: Allocator, to: *json.Object, value: anytype) !void {
            const made = try make(arena, value);
            for (made.object.keys(), made.object.values()) |key, item| try to.put(arena, key, item);
        }
    };
    try Put.all(a, &out, .{
        .type = kind,
        .id = try text(tx, pick(data, .{"id"})),
        .name = try text(tx, pick(data, .{"name"})),
        .system = boolean(pick(data, .{"system"})),
        .required = boolean(pick(data, .{"required"})),
        .presentable = boolean(pick(data, .{"presentable"})),
        .hidden = known == .text and boolean(pick(data, .{"hidden"})),
    });
    const options = pick(data, .{"options"});
    switch (known) {
        .@"bool" => {},
        .number => try Put.all(a, &out, .{
            .onlyInt = boolean(pick(options, .{"noDecimal"})),
            .min = pick(options, .{"min"}),
            .max = pick(options, .{"max"}),
        }),
        .text => try Put.all(a, &out, .{
            .primaryKey = boolean(pick(data, .{"primaryKey"})),
            .min = integer(pick(options, .{"min"})),
            .max = integer(pick(options, .{"max"})),
            .pattern = try text(tx, pick(options, .{"pattern"})),
            .autogeneratePattern = try text(tx, pick(options, .{"autogeneratePattern"})),
        }),
        .email, .url => try Put.all(a, &out, .{
            .exceptDomains = try strings(tx, pick(options, .{"exceptDomains"})),
            .onlyDomains = try strings(tx, pick(options, .{"onlyDomains"})),
        }),
        .editor => try Put.all(a, &out, .{ .convertURLs = boolean(pick(options, .{"convertUrls"})) }),
        .date => try Put.all(a, &out, .{
            .min = try text(tx, pick(options, .{"min"})),
            .max = try text(tx, pick(options, .{"max"})),
        }),
        .json => try Put.all(a, &out, .{ .maxSize = integer(pick(options, .{"maxSize"})) }),
        .select => try Put.all(a, &out, .{
            .values = try strings(tx, pick(options, .{"values"})),
            .maxSelect = integer(pick(options, .{"maxSelect"})),
        }),
        .relation => {
            const max = integer(pick(options, .{"maxSelect"}));
            try Put.all(a, &out, .{
                .collectionId = try text(tx, pick(options, .{"collectionId"})),
                .cascadeDelete = boolean(pick(options, .{"cascadeDelete"})),
                .minSelect = integer(pick(options, .{"minSelect"})),
                .maxSelect = if (max <= 0) @as(i64, 2147483647) else max,
            });
        },
        .file => try Put.all(a, &out, .{
            .maxSelect = integer(pick(options, .{"maxSelect"})),
            .maxSize = integer(pick(options, .{"maxSize"})),
            .thumbs = try strings(tx, pick(options, .{"thumbs"})),
            .mimeTypes = try strings(tx, pick(options, .{"mimeTypes"})),
            .protected = boolean(pick(options, .{"protected"})),
        }),
    }
    return .{ .object = out };
}

const old_providers = [_]Bytes{
    "google",    "facebook", "github",  "gitlab",    "discord",        "twitter", "microsoft", "spotify",
    "kakao",     "twitch",   "strava",  "gitee",     "livechat",       "gitea",   "oidc",      "oidc2",
    "oidc3",     "apple",    "instagram", "vk",      "yandex",         "patreon", "mailcow",   "bitbucket",
    "planningcenter",
};

fn enabledProviders(tx: *Tx, old: Json) !Json {
    var result: std.ArrayList(Json) = .empty;
    for (old_providers) |name| {
        const config = old.get(try tx.arena.print("{s}Auth", .{name})) orelse continue;
        if (!boolean(pick(config, .{"enabled"}))) continue;
        try result.append(tx.arena, try make(tx.arena, .{
            .name = name,
            .clientId = try text(tx, pick(config, .{"clientId"})),
            .clientSecret = try text(tx, pick(config, .{"clientSecret"})),
            .authURL = try text(tx, pick(config, .{"authUrl"})),
            .tokenURL = try text(tx, pick(config, .{"tokenUrl"})),
            .userInfoURL = try text(tx, pick(config, .{"userApiUrl"})),
            .displayName = try text(tx, pick(config, .{"displayName"})),
            .pkce = pick(config, .{"pkce"}),
        }));
    }
    return .{ .array = result.items };
}

fn token(tx: *Tx, old: Json, comptime name: Bytes, fallback: Collection.TokenConfig) !Json {
    var secret = try text(tx, pick(old, .{ name, "secret" }));
    if (secret.len == 0) secret = fallback.secret;
    var duration = integer(pick(old, .{ name, "duration" }));
    if (duration == 0) duration = fallback.duration;
    return make(tx.arena, .{ .secret = secret, .duration = duration });
}

fn template(tx: *Tx, old: Json, comptime name: Bytes, fallback: Collection.EmailTemplate) !Json {
    var subject = try text(tx, pick(old, .{ "meta", name, "subject" }));
    if (subject.len == 0) subject = fallback.subject;
    var body: Bytes = try std.mem.replaceOwned(
        u8,
        tx.arena,
        try text(tx, pick(old, .{ "meta", name, "body" })),
        "{ACTION_URL}",
        try text(tx, pick(old, .{ "meta", name, "actionUrl" })),
    );
    if (body.len == 0) body = fallback.body;
    return make(tx.arena, .{ .subject = subject, .body = body });
}

/// The options of an auth collection.
fn authOptions(tx: *Tx, old: Json, options: Json) !Json {
    const a = tx.arena;
    const dummy = (try Collection.init(a, tx.app.io(), Collection.type_auth, "test", "")).auth;

    var manage: Json = .null;
    const manage_rule = try text(tx, pick(options, .{"manageRule"}));
    if (manage_rule.len > 0) manage = .{ .string = try migrateRule(tx, manage_rule) };

    var identity: std.ArrayList(Json) = .empty;
    if (boolean(pick(options, .{"allowEmailAuth"}))) try identity.append(a, .{ .string = "email" });
    if (boolean(pick(options, .{"allowUsernameAuth"}))) try identity.append(a, .{ .string = "username" });

    const providers = try enabledProviders(tx, old);
    return make(a, .{
        .authToken = try token(tx, old, "recordAuthToken", dummy.auth_token),
        .passwordResetToken = try token(tx, old, "recordPasswordResetToken", dummy.password_reset_token),
        .emailChangeToken = try token(tx, old, "recordEmailChangeToken", dummy.email_change_token),
        .verificationToken = try token(tx, old, "recordVerificationToken", dummy.verification_token),
        .fileToken = try token(tx, old, "recordFileToken", dummy.file_token),
        .authRule = @as(Bytes, if (boolean(pick(options, .{"onlyVerified"}))) "verified=true" else ""),
        .manageRule = manage,
        .passwordAuth = .{ .enabled = identity.items.len > 0, .identityFields = Json{ .array = identity.items } },
        .oauth2 = .{
            .enabled = boolean(pick(options, .{"allowOAuth2Auth"})) and providers.array.len > 0,
            .providers = providers,
            .mappedFields = .{ .username = "username" },
        },
        .verificationTemplate = try template(tx, old, "verificationTemplate", dummy.verification_template),
        .resetPasswordTemplate = try template(tx, old, "resetPasswordTemplate", dummy.reset_password_template),
        .confirmEmailChangeTemplate = try template(tx, old, "confirmEmailChangeTemplate", dummy.confirm_email_change_template),
        .mfa = .{ .enabled = dummy.mfa.enabled, .duration = dummy.mfa.duration, .rule = dummy.mfa.rule },
        .otp = .{
            .enabled = dummy.otp.enabled,
            .duration = dummy.otp.duration,
            .length = dummy.otp.length,
            .emailTemplate = .{ .subject = dummy.otp.email_template.subject, .body = dummy.otp.email_template.body },
        },
        .authAlert = .{
            .enabled = dummy.auth_alert.enabled,
            .emailTemplate = .{ .subject = dummy.auth_alert.email_template.subject, .body = dummy.auth_alert.email_template.body },
        },
    });
}

/// The system fields that an auth collection did not list.
fn authFields(tx: *Tx, options: Json) ![]const Json {
    const a = tx.arena;
    return a.dupe(Json, &.{
        try make(a, .{
            .id = try fieldId(tx, "password", "password"), .type = "password", .name = "password",
            .presentable = false,                          .system = true,     .hidden = true,
            .required = true,                              .pattern = "",      .min = integer(pick(options, .{"minPasswordLength"})),
            .cost = 10,
        }),
        try make(a, .{
            .id = try fieldId(tx, "text", "tokenKey"), .type = "text",      .name = "tokenKey",
            .system = true,                            .hidden = true,      .required = true,
            .presentable = false,                      .primaryKey = false, .min = 30,
            .max = 60,                                 .pattern = "",       .autogeneratePattern = "[a-zA-Z0-9_]{50}",
        }),
        try make(a, .{
            .id = try fieldId(tx, "email", "email"), .type = "email",  .name = "email",
            .system = true,                          .hidden = false,  .presentable = false,
            .required = boolean(pick(options, .{"requireEmail"})),
            .exceptDomains = try strings(tx, pick(options, .{"exceptEmailDomains"})),
            .onlyDomains = try strings(tx, pick(options, .{"onlyEmailDomains"})),
        }),
        try make(a, .{
            .id = try fieldId(tx, "bool", "emailVisibility"), .type = "bool",  .name = "emailVisibility",
            .system = true,                                   .hidden = false, .presentable = false,
            .required = false,
        }),
        try make(a, .{
            .id = try fieldId(tx, "bool", "verified"), .type = "bool",  .name = "verified",
            .system = true,                            .hidden = false, .presentable = false,
            .required = false,
        }),
        try make(a, .{
            .id = try fieldId(tx, "text", "username"), .type = "text",      .name = "username",
            .system = false,                           .hidden = false,     .required = true,
            .presentable = false,                      .primaryKey = false, .min = 3,
            .max = 150,                                .pattern = "^[\\w][\\w\\.\\-]*$",
            .autogeneratePattern = "users[0-9]{6}",
        }),
    });
}

fn migrateCollection(tx: *Tx, old: Json, c: OldCollection) !void {
    const a = tx.arena;
    const options = try parseOr(tx, c.options, .{ .object = .empty });
    var new_options: Json = .{ .object = .empty };

    var rules: [5]DbValue = undefined; // all set here
    for (&rules, c.rules) |*to, rule| to.* = if (rule) |r| .{ .text = try migrateRule(tx, r) } else .null;

    var fields: std.ArrayList(Json) = .empty;
    try fields.append(a, try make(a, .{
        .id = try fieldId(tx, "text", "id"), .type = "text",            .name = "id",
        .system = true,                      .required = true,          .presentable = false,
        .hidden = false,                     .primaryKey = true,        .min = 15,
        .max = 15,                           .pattern = "^[a-z0-9]+$",  .autogeneratePattern = "[a-z0-9]{15}",
    }));
    var indexes: std.ArrayList(Json) = .empty;
    const own_indexes = try parseOr(tx, c.indexes, .{ .array = &.{} });

    const is_auth = std.mem.eql(u8, c.type, Collection.type_auth);
    const is_view = std.mem.eql(u8, c.type, Collection.type_view);
    if (is_auth) {
        new_options = try authOptions(tx, old, options);
        try indexes.append(a, .{ .string = try a.print("CREATE UNIQUE INDEX `_{s}_username_idx` ON `{s}` (username COLLATE NOCASE)", .{ c.id, c.name }) });
        try indexes.append(a, .{ .string = try a.print("CREATE UNIQUE INDEX `_{s}_email_idx` ON `{s}` (`email`) WHERE `email` != ''", .{ c.id, c.name }) });
        try indexes.append(a, .{ .string = try a.print("CREATE UNIQUE INDEX `_{s}_tokenKey_idx` ON `{s}` (`tokenKey`)", .{ c.id, c.name }) });
        try fields.appendSlice(a, try authFields(tx, options));

        try run(tx, try query.renameColumn(a, c.name, "passwordHash", "password"));
        // They may not exist.
        for ([_]Bytes{ "lastResetSentAt", "lastVerificationSentAt", "lastLoginAlertSentAt" }) |column| {
            run(tx, try query.dropColumn(a, c.name, column)) catch {};
        }
    } else if (is_view) {
        new_options = try make(a, .{ .viewQuery = try text(tx, pick(options, .{"query"})) });
    }
    if (own_indexes == .array) try indexes.appendSlice(a, own_indexes.array);

    const schema = try parseOr(tx, c.schema, .{ .array = &.{} });
    if (schema == .array) {
        for (schema.array) |field| try fields.append(a, try migrateField(tx, field));
    }

    var add_created = !is_view;
    var add_updated = !is_view;
    if (is_view) {
        // A view has them when its query selects them.
        const columns = table.columns(a, tx.connection(), c.name) catch &.{};
        for (columns) |column| {
            if (std.ascii.eqlIgnoreCase(column, "created")) add_created = true;
            if (std.ascii.eqlIgnoreCase(column, "updated")) add_updated = true;
        }
    }
    inline for (.{ .{ "created", false }, .{ "updated", true } }) |item| {
        const wanted = if (item[1]) add_updated else add_created;
        if (wanted) try fields.append(a, try make(a, .{
            .id = try fieldId(tx, "autodate", item[0]), .type = "autodate", .name = item[0],
            .system = false,                             .presentable = false, .hidden = false,
            .onCreate = true,                            .onUpdate = item[1],
        }));
    }

    const all = [_]DbValue{
        .{ .text = try encode(a, .{ .array = fields.items }) },
        .{ .text = try encode(a, .{ .array = indexes.items }) },
        .{ .text = try encode(a, new_options) },
        rules[0], rules[1], rules[2], rules[3], rules[4],
        .{ .text = c.id },
    };
    try tx.connection().exec("UPDATE `_collections` SET `schema`=?, `indexes`=?, `options`=?, `listRule`=?, " ++
        "`viewRule`=?, `createRule`=?, `updateRule`=?, `deleteRule`=? WHERE `id`=?", &all);
}

fn migrateOldCollections(tx: *Tx, old: Json) !void {
    for (try readOldCollections(tx)) |c| try migrateCollection(tx, old, c);
    try run(tx, try query.renameColumn(tx.arena, "_collections", "schema", "fields"));
    try tx.app.reloadCollections();

    for (try collections.findAll(tx.app, tx.arena, &.{})) |c| {
        var failure: events.Failure = .{};
        db.validate(tx.app, tx.arena, .{ .collection = c }, &failure) catch |err| {
            std.log.warn("migrated collection {s} validation failure: {s}", .{ c.name, db.describe(tx.arena, err, failure) catch @errorName(err) });
            return err;
        };
    }
}
