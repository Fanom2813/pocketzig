// Ported from: core/settings_model.go
//! The app settings. Readers take the published `Snapshot`, which never changes; to change the settings,
//! clone them into an arena, edit, and save (`settings_query.zig`).
const std = @import("std");
const Published = @import("../tools/published.zig").Published;
const json = @import("../tools/json.zig");
const validation = @import("../tools/validation/validation.zig");
const is = @import("../tools/validation/is.zig");
const Regexp = @import("../tools/regexp/Regexp.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const cron = @import("../tools/cron.zig");
const encrypt = @import("../tools/security/encrypt.zig");
const expression = @import("../db/expression.zig");
const options = @import("options.zig");
const events = @import("events.zig");
const settings_query = @import("settings_query.zig");
const App = @import("App.zig");
const Errors = validation.Errors;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const params_table = "_params";
pub const params_key = "settings";

/// Go's maxSafeJSONInt.
const max_safe_int: i64 = (1 << 53) - 1;

pub const smtp_auth_plain = "PLAIN";
pub const smtp_auth_login = "LOGIN";

pub const audience_all = "";
pub const audience_guest = "@guest";
pub const audience_auth = "@auth";

pub const Smtp = struct {
    enabled: bool = false,
    port: i64 = 0,
    host: Bytes = "",
    username: Bytes = "",
    password: Bytes = "",
    auth_method: Bytes = "",
    tls: bool = false,
    local_name: Bytes = "",

    pub fn validate(c: Smtp, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try errors.field(arena, "host", (if (c.enabled) validation.required(c.host.len == 0) else null) orelse
            try check(arena, c.host, .host));
        try errors.field(arena, "port", (if (c.enabled) validation.required(c.port == 0) else null) orelse
            try atLeast(arena, c.port, 0));
        try errors.field(arena, "authMethod", validation.membership(c.auth_method, &.{ smtp_auth_login, smtp_auth_plain }, false));
        try errors.field(arena, "localName", try check(arena, c.local_name, .host));
        return errors;
    }
};

pub const S3 = struct {
    enabled: bool = false,
    bucket: Bytes = "",
    region: Bytes = "",
    endpoint: Bytes = "",
    access_key: Bytes = "",
    secret: Bytes = "",
    force_path_style: bool = false,

    pub fn validate(c: S3, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try errors.field(arena, "endpoint", try check(arena, c.endpoint, .url) orelse
            if (c.enabled) validation.required(c.endpoint.len == 0) else null);
        if (c.enabled) {
            try errors.field(arena, "bucket", validation.required(c.bucket.len == 0));
            try errors.field(arena, "region", validation.required(c.region.len == 0));
            try errors.field(arena, "accessKey", validation.required(c.access_key.len == 0));
            try errors.field(arena, "secret", validation.required(c.secret.len == 0));
        }
        return errors;
    }
};

pub const Batch = struct {
    enabled: bool = false,
    max_requests: i64 = 0,
    /// In seconds.
    timeout: i64 = 0,
    /// In bytes; zero means about 128MB.
    max_body_size: i64 = 0,

    pub fn validate(c: Batch, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try errors.field(arena, "maxRequests", (if (c.enabled) validation.required(c.max_requests == 0) else null) orelse
            try atLeast(arena, c.max_requests, 0));
        try errors.field(arena, "timeout", (if (c.enabled) validation.required(c.timeout == 0) else null) orelse
            try atLeast(arena, c.timeout, 0));
        try errors.field(arena, "maxBodySize", try atLeast(arena, c.max_body_size, 0));
        return errors;
    }
};

pub const Backups = struct {
    cron: Bytes = "",
    cron_max_keep: i64 = 0,
    s3: S3 = .{},

    pub fn validate(c: Backups, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try nest(arena, &errors, "s3", try c.s3.validate(arena));
        if (c.cron.len > 0) {
            var diagnostic: cron.Diagnostic = .{};
            if (cron.Schedule.parse(c.cron, &diagnostic)) |_| {} else |_| {
                try errors.field(arena, "cron", validation.newError("validation_invalid_cron", try arena.dupe(u8, diagnostic.message())));
            }
        }
        try errors.field(arena, "cronMaxKeep", (if (c.cron.len > 0) validation.required(c.cron_max_keep == 0) else null) orelse
            try atLeast(arena, c.cron_max_keep, 1));
        return errors;
    }
};

pub const Meta = struct {
    accent_color: Bytes = "",
    app_name: Bytes = "",
    app_url: Bytes = "",
    sender_name: Bytes = "",
    sender_address: Bytes = "",
    hide_controls: bool = false,

    pub fn validate(c: Meta, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try errors.field(arena, "accentColor", try validation.length(arena, c.accent_color.len, 7, 7) orelse
            try check(arena, c.accent_color, .hex_color));
        try errors.field(arena, "appName", validation.required(c.app_name.len == 0) orelse
            try validation.length(arena, c.app_name.len, 1, 255));
        try errors.field(arena, "appURL", validation.required(c.app_url.len == 0) orelse try check(arena, c.app_url, .url));
        try errors.field(arena, "senderName", validation.required(c.sender_name.len == 0) orelse
            try validation.length(arena, c.sender_name.len, 1, 255));
        try errors.field(arena, "senderAddress", try check(arena, c.sender_address, .email_format) orelse
            validation.required(c.sender_address.len == 0));
        return errors;
    }
};

pub const Logs = struct {
    /// Zero means about 16kb.
    max_data_size: i64 = 0,
    max_days: i64 = 0,
    min_level: i64 = 0,
    log_ip: bool = false,
    log_auth_id: bool = false,

    pub fn validate(c: Logs, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try errors.field(arena, "maxDataSize", try atLeast(arena, c.max_data_size, 0) orelse
            try atMost(arena, c.max_data_size, max_safe_int));
        try errors.field(arena, "maxDays", try atLeast(arena, c.max_days, 0) orelse try atMost(arena, c.max_days, max_safe_int));
        try errors.field(arena, "minLevel", try atMost(arena, c.min_level, max_safe_int));
        return errors;
    }
};

pub const TrustedProxy = struct {
    headers: []const Bytes = &.{},
    use_leftmost_ip: bool = false,
};

const label_pattern = "^(\\w+\\ \\/[\\w\\/-]*|\\/[\\w\\/-]*|^\\w+\\:\\w+|\\*\\:\\w+|\\w+)$";

pub const RateLimitRule = struct {
    label: Bytes = "",
    audience: Bytes = "",
    /// In seconds.
    duration: i64 = 0,
    max_requests: i64 = 0,

    pub fn validate(c: RateLimitRule, arena: Allocator) !Errors {
        var errors: Errors = .{};
        var label = validation.required(c.label.len == 0);
        if (label == null) {
            var pattern = try Regexp.compile(arena, label_pattern);
            defer pattern.deinit();
            label = try validation.match(arena, c.label, &pattern);
        }
        try errors.field(arena, "label", label);
        try errors.field(arena, "maxRequests", validation.required(c.max_requests == 0) orelse try atLeast(arena, c.max_requests, 1));
        try errors.field(arena, "duration", validation.required(c.duration == 0) orelse try atLeast(arena, c.duration, 1));
        try errors.field(arena, "audience", validation.membership(c.audience, &.{ audience_all, audience_guest, audience_auth }, false));
        return errors;
    }

    pub fn durationNanos(c: RateLimitRule) i128 {
        return @as(i128, c.duration) * std.time.ns_per_s;
    }

    /// String.
    pub fn write(c: RateLimitRule, arena: Allocator, writer: *Writer) !void {
        try writeValue(c, arena, writer, false);
    }
};

pub const RateLimits = struct {
    rules: []const RateLimitRule = &.{},
    excluded_ips: []const Bytes = &.{},
    enabled: bool = false,

    /// The first rule that matches one of the labels, in their order. With `audiences`, its audience is one of them.
    pub fn findRateLimitRule(c: RateLimits, labels: []const Bytes, audiences: []const Bytes) ?RateLimitRule {
        for (labels) |label| {
            for (c.rules) |rule| {
                if (std.mem.eql(u8, label, rule.label) and allowed(rule, audiences)) return rule;
            }
            // Then the rules of the label as a prefix.
            for (c.rules) |rule| {
                if (std.mem.endsWith(u8, rule.label, "/") and prefixes(rule.label, label) and allowed(rule, audiences)) return rule;
            }
        }
        return null;
    }

    /// strings.HasPrefix(label+"/", prefix), with a prefix that ends in "/".
    fn prefixes(prefix: Bytes, label: Bytes) bool {
        if (std.mem.startsWith(u8, label, prefix)) return true;
        return prefix.len == label.len + 1 and std.mem.startsWith(u8, prefix, label);
    }

    fn allowed(rule: RateLimitRule, audiences: []const Bytes) bool {
        if (audiences.len == 0) return true;
        for (audiences) |a| if (std.mem.eql(u8, a, rule.audience)) return true;
        return false;
    }

    pub fn validate(c: RateLimits, arena: Allocator) !Errors {
        var errors: Errors = .{};
        rules: {
            if (c.enabled) if (validation.required(c.rules.len == 0)) |issue| {
                try errors.field(arena, "rules", issue);
                break :rules;
            };
            if (try uniqueLabels(arena, c.rules)) |conflict| {
                try nest(arena, &errors, "rules", conflict);
                break :rules;
            }
            var nested: Errors = .{};
            for (c.rules, 0..) |rule, i| try nest(arena, &nested, try arena.print("{d}", .{i}), try rule.validate(arena));
            try nest(arena, &errors, "rules", nested);
        }
        try nest(arena, &errors, "excludedIPs", try ipList(arena, c.excluded_ips));
        return errors;
    }

    fn uniqueLabels(arena: Allocator, rules: []const RateLimitRule) !?Errors {
        const keys = try arena.alloc(Bytes, rules.len);
        for (rules, keys, 0..) |rule, *key, i| {
            key.* = try std.mem.concat(arena, u8, &.{ rule.label, "@@", rule.audience });
            for (keys[0..i]) |other| {
                if (!std.mem.startsWith(u8, other, key.*) and !std.mem.startsWith(u8, key.*, other)) continue;
                var issue = validation.newError(
                    "validation_conflicting_rate_limit_rule",
                    "Rate limit rule configuration with label {{.label}} already exists or conflicts with another rule.",
                );
                issue = try issue.withParam(arena, .{ .name = "label", .value = .{ .string = rule.label } });
                var label: Errors = .{};
                try label.field(arena, "label", issue);
                var result: Errors = .{};
                try nest(arena, &result, try arena.print("{d}", .{i}), label);
                return result;
            }
        }
        return null;
    }
};

fn check(arena: Allocator, value: Bytes, rule: validation.Rule) !?validation.Error {
    return rule.validate(arena, value);
}
fn atLeast(arena: Allocator, value: i64, limit: i64) !?validation.Error {
    return validation.threshold(arena, value, .min, limit);
}
fn atMost(arena: Allocator, value: i64, limit: i64) !?validation.Error {
    return validation.threshold(arena, value, .max, limit);
}

fn nest(arena: Allocator, errors: *Errors, name: Bytes, nested: Errors) !void {
    if (nested.filter()) |failure| try errors.put(arena, name, failure);
}

/// validators.IPOrSubnet, which accepts what netip.ParsePrefix or netip.ParseAddr do.
pub fn isIpOrSubnet(value: Bytes) bool {
    if (std.mem.findScalarLast(u8, value, '/')) |slash| {
        const bits = value[slash + 1 ..];
        if (bits.len == 0 or bits.len > 3 or (bits.len > 1 and bits[0] == '0')) return false;
        for (bits) |c| if (!std.ascii.isDigit(c)) return false;
        const address = value[0..slash];
        if (!is.ip(address)) return false;
        const count = std.fmt.parseInt(u16, bits, 10) catch return false;
        return count <= @as(u16, if (std.mem.findScalar(u8, address, ':') == null) 32 else 128);
    }
    const percent = std.mem.findScalar(u8, value, '%') orelse return is.ip(value);
    const address = value[0..percent];
    return percent + 1 < value.len and std.mem.findScalar(u8, address, ':') != null and is.ip(address);
}

/// Each(Required, By(IPOrSubnet)).
fn ipList(arena: Allocator, values: []const Bytes) !Errors {
    var errors: Errors = .{};
    for (values, 0..) |value, i| {
        const issue = validation.required(value.len == 0) orelse if (isIpOrSubnet(value))
            null
        else
            validation.newError("validation_invlaid_ip_or_subnet", "invalid IP or CIDR subnet");
        if (issue) |found| try errors.field(arena, try arena.print("{d}", .{i}), found);
    }
    return errors;
}

pub const Settings = struct {
    /// Not part of the JSON.
    is_new: bool = false,

    superuser_ips: []const Bytes = &.{},
    smtp: Smtp = .{},
    backups: Backups = .{},
    s3: S3 = .{},
    meta: Meta = .{},
    rate_limits: RateLimits = .{},
    trusted_proxy: TrustedProxy = .{},
    batch: Batch = .{},
    logs: Logs = .{},

    pub const defaults: Settings = .{
        .is_new = true,
        .meta = .{
            .accent_color = "#1055c9",
            .app_name = "Acme",
            .app_url = "http://localhost:8090",
            .sender_name = "Support",
            .sender_address = "support@example.com",
        },
        .logs = .{ .max_days = 5, .log_ip = true },
        .smtp = .{ .host = "smtp.example.com", .port = 587 },
        .backups = .{ .cron_max_keep = 3 },
        .batch = .{ .max_requests = 50, .timeout = 3 },
        .rate_limits = .{ .rules = &.{
            .{ .label = "*:auth", .max_requests = 2, .duration = 3 },
            .{ .label = "*:create", .max_requests = 20, .duration = 5 },
            .{ .label = "/api/batch", .max_requests = 3, .duration = 1 },
            .{ .label = "/api/", .max_requests = 300, .duration = 10 },
        } },
    };

    /// MarshalJSON: the secrets are left out.
    pub fn write(s: *const Settings, arena: Allocator, writer: *Writer) !void {
        try writeValue(s.*, arena, writer, true);
    }

    /// The stored form, secrets included.
    pub fn encode(s: *const Settings, arena: Allocator) !Bytes {
        var out: Writer.Allocating = .init(arena);
        try writeValue(s.*, arena, &out.writer, false);
        return out.written();
    }

    /// json.Unmarshal on top of the current values: what `source` does not name stays. The result borrows
    /// from `source` and `arena`.
    pub fn read(s: *Settings, arena: Allocator, source: json.Value) options.ReadError!void {
        try readStruct(Settings, arena, s, source);
    }

    /// Merge: an empty secret of `other` keeps the current one.
    pub fn merge(s: *Settings, arena: Allocator, other: *const Settings) !void {
        try s.read(arena, try json.parse(arena, try other.encode(arena), .strict));
    }

    /// A deep copy in `arena`.
    pub fn clone(s: *const Settings, arena: Allocator) Allocator.Error!Settings {
        return copy(Settings, arena, s.*);
    }

    pub fn validate(s: *const Settings, arena: Allocator) !Errors {
        var errors: Errors = .{};
        try nest(arena, &errors, "superuserIPs", try ipList(arena, s.superuser_ips));
        try nest(arena, &errors, "meta", try s.meta.validate(arena));
        try nest(arena, &errors, "logs", try s.logs.validate(arena));
        try nest(arena, &errors, "smtp", try s.smtp.validate(arena));
        try nest(arena, &errors, "s3", try s.s3.validate(arena));
        try nest(arena, &errors, "backups", try s.backups.validate(arena));
        try nest(arena, &errors, "batch", try s.batch.validate(arena));
        try nest(arena, &errors, "rateLimits", try s.rate_limits.validate(arena));
        return errors;
    }

    // The model. `lastSavedPk` is empty while new, which is how db.zig tells an insert from an update.

    pub fn model(s: *Settings) events.Model {
        return .{ .custom = .from(s) };
    }
    pub fn tableName(_: *const Settings) Bytes {
        return params_table;
    }
    pub fn pk(_: *const Settings) Bytes {
        return params_key;
    }
    pub fn lastSavedPk(s: *const Settings) Bytes {
        return if (s.is_new) "" else params_key;
    }
    pub fn markAsNew(s: *Settings) void {
        s.is_new = true;
    }
    pub fn markAsNotNew(s: *Settings) void {
        s.is_new = false;
    }

    pub fn dbExport(s: *Settings, app: App, arena: Allocator) ![]const expression.Field {
        var buffer: [48]u8 = undefined;
        const now = try arena.dupe(u8, DateTime.now(app.io()).string(&buffer));
        var fields: std.ArrayList(expression.Field) = .empty;
        try fields.append(arena, expression.field("id", params_key));
        if (s.is_new) try fields.append(arena, expression.field("created", now));
        try fields.append(arena, expression.field("updated", now));
        const encoded = try s.encode(arena);
        const key = app.shared.encryption_key;
        try fields.append(arena, if (key.len > 0)
            expression.field("value", try encrypt.encrypt(arena, app.io(), encoded, key))
        else
            // Go binds a []byte, which SQLite stores as a blob.
            .{ .name = "value", .term = .{ .value = .{ .blob = encoded } } });
        return fields.items;
    }

    pub fn postValidate(s: *Settings, _: App, arena: Allocator, failure: *events.Failure) !void {
        const errors = try s.validate(arena);
        if (errors.entries.items.len == 0) return;
        failure.errors = errors;
        return error.Validation;
    }
};

/// The names that `options.jsonName` does not give.
pub fn jsonName(comptime name: Bytes) Bytes {
    const renamed = [_][2]Bytes{
        .{ "superuser_ips", "superuserIPs" }, .{ "app_url", "appURL" },          .{ "log_ip", "logIP" },
        .{ "use_leftmost_ip", "useLeftmostIP" }, .{ "excluded_ips", "excludedIPs" },
    };
    comptime {
        @setEvalBranchQuota(10_000);
        for (renamed) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
    }
    return options.jsonName(name);
}

fn skipped(comptime name: Bytes) bool {
    return comptime std.mem.eql(u8, name, "is_new");
}

fn readStruct(comptime T: type, arena: Allocator, target: *T, source: json.Value) options.ReadError!void {
    if (source == .null) return;
    if (source != .object) return error.InvalidJson;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (!skipped(name)) if (source.object.get(comptime jsonName(name))) |item| {
            const field = &@field(target, name);
            if (@typeInfo(Field) == .@"struct") {
                if (item == .null) field.* = .{} else try readStruct(Field, arena, field, item);
            } else try options.readValue(Field, arena, field, item);
        };
    }
}

/// A struct in the order of its declaration. With `redact` the SMTP password and the S3 secrets are left
/// out; an empty S3 secret always is.
fn writeValue(value: anytype, arena: Allocator, writer: *Writer, redact: bool) !void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .@"struct") {
        try writer.writeByte('{');
        var first = true;
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            const skip = if (skipped(name))
                true
            else if (comptime std.mem.eql(u8, name, "secret"))
                redact or value.secret.len == 0
            else
                redact and comptime std.mem.eql(u8, name, "password");
            if (!skip) {
                try options.writeKey(writer, comptime jsonName(name), &first);
                try writeValue(@field(value, name), arena, writer, redact);
            }
        }
        try writer.writeByte('}');
    } else if (T == []const RateLimitRule) {
        try writer.writeByte('[');
        for (value, 0..) |item, i| {
            if (i > 0) try writer.writeByte(',');
            try writeValue(item, arena, writer, redact);
        }
        try writer.writeByte(']');
    } else try options.writeValue(value, arena, writer, redact);
}

fn copy(comptime T: type, arena: Allocator, value: T) Allocator.Error!T {
    if (T == Bytes) return arena.dupe(u8, value);
    switch (@typeInfo(T)) {
        .@"struct" => {
            var result: T = value;
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, Field| {
                @field(result, name) = try copy(Field, arena, @field(value, name));
            }
            return result;
        },
        .pointer => |pointer| {
            const result = try arena.alloc(pointer.child, value.len);
            for (result, value) |*to, from| to.* = try copy(pointer.child, arena, from);
            return result;
        },
        .bool, .int => return value,
        else => @compileError("no copy of " ++ @typeName(T)),
    }
}

/// The settings at one moment. Read only; `release` it once.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    refs: std.atomic.Value(u32) = .init(1),
    value: Settings,

    /// A copy of `value`, with one reference for the caller.
    pub fn create(gpa: Allocator, value: *const Settings) Allocator.Error!*Snapshot {
        const s = try gpa.create(Snapshot);
        errdefer gpa.destroy(s);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const copied = try value.clone(arena.allocator());
        s.* = .{ .arena = arena, .value = copied };
        return s;
    }

    pub fn acquire(s: *Snapshot) *Snapshot {
        _ = s.refs.fetchAdd(1, .monotonic);
        return s;
    }

    pub fn release(s: *Snapshot) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = s.arena.child_allocator;
        s.arena.deinit();
        gpa.destroy(s);
    }
};

/// The published snapshot. Readers take no lock: a writer waits until no reader is between loading the
/// pointer and counting its reference, on two sides so that newcomers never starve it (as in tools/hook.zig).
pub const Cache = struct {
    /// Never empty until `deinit`.
    published: Published(Snapshot),
    /// Held from reading the database to publishing, so that an older read never replaces a newer one.
    loading: std.Io.Mutex = .init,

    pub fn init(gpa: Allocator) Allocator.Error!Cache {
        return .{ .published = .{ .current = .init(try Snapshot.create(gpa, &Settings.defaults)) } };
    }

    pub fn deinit(c: *Cache) void {
        c.published.current.raw.?.release();
    }

    pub fn acquire(c: *Cache) *Snapshot {
        return c.published.acquire().?;
    }

    /// Takes over the caller's reference of `next`.
    pub fn publish(c: *Cache, io: std.Io, next: *Snapshot) void {
        c.published.publish(io, next);
    }
};

const system_id = "__pbSettingsSystemHook__";

/// registerSettingsHooks.
pub fn bind(hooks: *events.Hooks) !void {
    const tags: []const Bytes = &.{params_table};
    _ = try hooks.on_model_after_create_success.bind(.{ .id = system_id, .priority = -999, .tags = tags, .call = saved });
    _ = try hooks.on_model_after_update_success.bind(.{ .id = system_id, .priority = -999, .tags = tags, .call = saved });
    _ = try hooks.on_model_delete.bind(.{ .id = system_id, .priority = -999, .tags = tags, .call = refuseDelete });
    _ = try hooks.on_collection_update.bind(.{ .id = system_id, .priority = 99, .call = renameRateLimits });
}

fn saved(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    try chain.next();
    // The saved model may not be the app's one, so the app loads what is stored.
    if (std.mem.eql(u8, e.model.pk(), params_key)) try settings_query.reload(e.app, e.arena);
}

fn refuseDelete(_: ?*anyopaque, e: *events.ModelEvent, chain: *events.ModelHook.Chain) anyerror!void {
    if (std.mem.eql(u8, e.model.pk(), params_key)) {
        e.failure.message = "the app params settings cannot be deleted";
        return error.SettingsDelete;
    }
    return chain.next();
}

/// Rate limit rules follow a renamed collection.
fn renameRateLimits(_: ?*anyopaque, e: *events.CollectionEvent, chain: *events.CollectionHook.Chain) anyerror!void {
    const old_name = blk: {
        const snapshot = try e.app.collections();
        defer snapshot.release();
        const old = snapshot.find(e.collection.id) orelse {
            e.failure.message = "failed to retrieve old cached collection: sql: no rows in result set";
            return error.NoRows;
        };
        break :blk try std.mem.concat(e.arena, u8, &.{ old.name, ":" });
    };
    try chain.next();
    if (std.mem.eql(u8, old_name[0 .. old_name.len - 1], e.collection.name)) return;

    var s = try settings_query.cloneCurrent(e.app, e.arena);
    const rules = try e.arena.dupe(RateLimitRule, s.rate_limits.rules);
    var changed = false;
    for (rules) |*rule| {
        if (!std.mem.startsWith(u8, rule.label, old_name)) continue;
        rule.label = try std.mem.concat(e.arena, u8, &.{ e.collection.name, ":", rule.label[old_name.len..] });
        changed = true;
    }
    if (!changed) return;
    s.rate_limits.rules = rules;
    try settings_query.save(e.app, e.arena, &s, e.failure);
}

// Ported from: core/settings_model_test.go
const testing = std.testing;
const TestApp = @import("test_app.zig").TestApp;

test "TestSettingsDelete" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try settings_query.reload(t.app, arena);
    var s = try settings_query.cloneCurrent(t.app, arena);
    var failure: events.Failure = .{};
    try testing.expectError(error.SettingsDelete, @import("db.zig").delete(t.app, arena, s.model(), &failure));
    try testing.expectEqualStrings("the app params settings cannot be deleted", failure.message);
}

test "TestSettings_DBExport" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const key: Bytes = &@as([32]u8, @splat('a'));
    for ([_]bool{ false, true }) |encryption| {
        var s: Settings = .{};
        s.meta.app_name = "test_app_name";
        s.logs.max_days = 123;
        s.smtp.host = "smtp_host";
        s.smtp.username = "smtp_username";
        s.smtp.password = "";
        s.s3.endpoint = "s3_endpoint";
        s.s3.secret = "s3_secret";
        s.backups.cron = "* * * * *";
        s.backups.s3.enabled = true;
        s.backups.s3.secret = "";
        s.batch.timeout = 15;
        s.rate_limits.enabled = true;
        s.trusted_proxy.use_leftmost_ip = true;
        t.app.shared.encryption_key = if (encryption) key else "";

        const exported = try s.dbExport(t.app, arena);
        const value = for (exported) |f| {
            if (std.mem.eql(u8, f.name, "value")) break f.term.value;
        } else return error.NoValue;
        const text = if (encryption) try encrypt.decrypt(arena, value.text, key) else value.blob;
        try testing.expectEqualStrings(
            \\{"superuserIPs":[],"smtp":{"enabled":false,"port":0,"host":"smtp_host","username":"smtp_username","password":"","authMethod":"","tls":false,"localName":""},"backups":{"cron":"* * * * *","cronMaxKeep":0,"s3":{"enabled":true,"bucket":"","region":"","endpoint":"","accessKey":"","forcePathStyle":false}},"s3":{"enabled":false,"bucket":"","region":"","endpoint":"s3_endpoint","accessKey":"","secret":"s3_secret","forcePathStyle":false},"meta":{"accentColor":"","appName":"test_app_name","appURL":"","senderName":"","senderAddress":"","hideControls":false},"rateLimits":{"rules":[],"excludedIPs":[],"enabled":true},"trustedProxy":{"headers":[],"useLeftmostIP":true},"batch":{"enabled":false,"maxRequests":0,"timeout":15,"maxBodySize":0},"logs":{"maxDataSize":0,"maxDays":123,"minLevel":0,"logIP":false,"logAuthId":false}}
        , text);
    }
}

test "TestSettingsMerge" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s1: Settings = .{};
    s1.meta.app_url = "app_url";
    var s2: Settings = .{};
    s2.meta.app_name = "test";
    s2.logs.max_days = 123;
    s2.smtp.host = "test";
    s2.smtp.enabled = true;
    s2.s3.enabled = true;
    s2.s3.endpoint = "test";
    s2.backups.cron = "* * * * *";
    s2.batch.timeout = 15;
    try s1.merge(arena, &s2);
    try expectSame(arena, &s1, &s2);
}

fn expectSame(arena: Allocator, a: *const Settings, b: *const Settings) !void {
    var first: Writer.Allocating = .init(arena);
    try a.write(arena, &first.writer);
    var second: Writer.Allocating = .init(arena);
    try b.write(arena, &second.writer);
    try testing.expectEqualStrings(first.written(), second.written());
}

test "TestSettingsClone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s1: Settings = .{};
    s1.meta.app_name = "test_name";
    var s2 = try s1.clone(arena);
    try expectSame(arena, &s1, &s2);
    try testing.expect(s1.meta.app_name.ptr != s2.meta.app_name.ptr);
    s2.meta.app_name = "new_test_name";
    try testing.expectEqualStrings("test_name", s1.meta.app_name);
}

test "TestSettingsMarshalJSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Settings = .{};
    s.meta.app_name = "test123";
    s.smtp.username = "abc";
    s.smtp.password = "test_secret";
    s.s3.secret = "test_secret";
    s.backups.s3.secret = "test_secret";
    var out: Writer.Allocating = .init(arena);
    try s.write(arena, &out.writer);
    try testing.expectEqualStrings(
        \\{"superuserIPs":[],"smtp":{"enabled":false,"port":0,"host":"","username":"abc","authMethod":"","tls":false,"localName":""},"backups":{"cron":"","cronMaxKeep":0,"s3":{"enabled":false,"bucket":"","region":"","endpoint":"","accessKey":"","forcePathStyle":false}},"s3":{"enabled":false,"bucket":"","region":"","endpoint":"","accessKey":"","forcePathStyle":false},"meta":{"accentColor":"","appName":"test123","appURL":"","senderName":"","senderAddress":"","hideControls":false},"rateLimits":{"rules":[],"excludedIPs":[],"enabled":false},"trustedProxy":{"headers":[],"useLeftmostIP":false},"batch":{"enabled":false,"maxRequests":0,"timeout":0,"maxBodySize":0},"logs":{"maxDataSize":0,"maxDays":0,"minLevel":0,"logIP":false,"logAuthId":false}}
    , out.written());
}

test "TestSettingsValidate" {
    var t = try TestApp.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try settings_query.reload(t.app, arena);
    var s = try settings_query.cloneCurrent(t.app, arena);
    s.superuser_ips = &.{ "127.0.0.1", "" };
    s.meta.app_name = "";
    s.logs.max_days = -10;
    s.smtp.enabled = true;
    s.smtp.host = "";
    s.s3.enabled = true;
    s.s3.endpoint = "invalid";
    s.backups.cron = "invalid";
    s.backups.cron_max_keep = -10;
    s.batch.enabled = true;
    s.batch.max_requests = -1;
    s.batch.timeout = -1;
    s.rate_limits.enabled = true;
    s.rate_limits.rules = &.{};

    var failure: events.Failure = .{};
    try testing.expectError(error.Validation, @import("db.zig").validate(t.app, arena, s.model(), &failure));
    const result = try failure.errors.json(arena, .pocketbase);
    for ([_]Bytes{ "superuserIPs", "meta", "logs", "smtp", "s3", "backups", "batch", "rateLimits" }) |name| {
        const key = try arena.print("\"{s}\":{{", .{name});
        try testing.expect(std.mem.find(u8, result, key) != null);
    }
}

/// tests.TestValidationErrors: exactly these keys.
fn expectKeys(config: anytype, expected: []const Bytes) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const errors = try config.validate(arena_state.allocator());
    errdefer std.debug.print("{s}\n", .{errors.render(arena_state.allocator()) catch ""});
    try testing.expectEqual(expected.len, errors.entries.items.len);
    for (expected) |name| {
        for (errors.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) break;
        } else return error.MissingError;
    }
}

test "TestMetaConfigValidate" {
    const long: Bytes = &@as([300]u8, @splat('a'));
    try expectKeys(Meta{}, &.{ "appName", "appURL", "senderName", "senderAddress" });
    try expectKeys(Meta{ .accent_color = "#fff", .app_name = long, .app_url = "test", .sender_name = long, .sender_address = "invalid_email" }, &.{ "accentColor", "appName", "appURL", "senderName", "senderAddress" });
    try expectKeys(Meta{ .accent_color = "#ffffff", .app_name = "test", .app_url = "https://example.com", .sender_name = "test", .sender_address = "test@example.com" }, &.{});
}

test "TestLogsConfigValidate" {
    try expectKeys(Logs{}, &.{});
    try expectKeys(Logs{ .max_days = -1, .max_data_size = -1 }, &.{ "maxDays", "maxDataSize" });
    try expectKeys(Logs{ .max_days = 2 }, &.{});
}

test "TestSMTPConfigValidate" {
    try expectKeys(Smtp{}, &.{});
    try expectKeys(Smtp{ .enabled = true }, &.{ "host", "port" });
    try expectKeys(Smtp{ .enabled = true, .host = "test:test:test", .port = -10, .local_name = "invalid!", .auth_method = "invalid" }, &.{ "host", "port", "authMethod", "localName" });
    try expectKeys(Smtp{ .enabled = true, .host = "example.com", .port = 100, .tls = true }, &.{});
    try expectKeys(Smtp{ .enabled = true, .host = "example.com", .port = 100, .auth_method = smtp_auth_login, .local_name = "example.com" }, &.{});
}

test "TestS3ConfigValidate" {
    const all = [_]Bytes{ "bucket", "region", "endpoint", "accessKey", "secret" };
    try expectKeys(S3{}, &.{});
    try expectKeys(S3{ .enabled = true }, &all);
    try expectKeys(S3{ .enabled = true, .endpoint = "test:test:test" }, &all);
    try expectKeys(S3{ .enabled = true, .endpoint = "https://localhost:8090", .bucket = "test", .region = "test", .access_key = "test", .secret = "test" }, &.{});
    try expectKeys(S3{ .enabled = true, .endpoint = "example.com", .bucket = "test", .region = "test", .access_key = "test", .secret = "test" }, &.{});
}

test "TestBackupsConfigValidate" {
    try expectKeys(Backups{}, &.{});
    try expectKeys(Backups{ .cron = "invalid", .cron_max_keep = 0 }, &.{ "cron", "cronMaxKeep" });
    try expectKeys(Backups{ .s3 = .{ .enabled = true } }, &.{"s3"});
    try expectKeys(Backups{
        .s3 = .{ .enabled = true, .endpoint = "example.com", .bucket = "test", .region = "test", .access_key = "test", .secret = "test" },
        .cron = "*/10 * * * *",
        .cron_max_keep = 1,
    }, &.{});
}

test "TestBatchConfigValidate" {
    try expectKeys(Batch{}, &.{});
    try expectKeys(Batch{ .enabled = true }, &.{ "maxRequests", "timeout" });
    try expectKeys(Batch{ .max_requests = -1, .timeout = -1, .max_body_size = -1 }, &.{ "maxRequests", "timeout", "maxBodySize" });
    try expectKeys(Batch{ .enabled = true, .max_requests = 1, .timeout = 1 }, &.{});
    try expectKeys(Batch{ .enabled = true, .max_requests = 10, .timeout = 1, .max_body_size = 1 }, &.{});
}

test "TestRateLimitsConfigValidate" {
    try expectKeys(RateLimits{}, &.{});
    try expectKeys(RateLimits{ .enabled = true }, &.{"rules"});
    try expectKeys(RateLimits{ .enabled = true, .excluded_ips = &.{ "", "127.0.0.1" }, .rules = &.{
        .{ .label = "/123abc/", .duration = 1, .max_requests = 2 },
        .{ .label = "!abc", .duration = -1, .max_requests = -1 },
    } }, &.{ "rules", "excludedIPs" });
    try expectKeys(RateLimits{ .enabled = true, .excluded_ips = &.{ "127.0.0.1", "10.0.0.1/20" }, .rules = &.{
        .{ .label = "123_abc", .duration = 1, .max_requests = 2 },
        .{ .label = "/456-abc", .duration = 1, .max_requests = 2 },
    } }, &.{});
    const cases = [_]struct { Bytes, Bytes, []const Bytes }{
        .{ "", "", &.{"rules"} },
        .{ "", audience_guest, &.{"rules"} },
        .{ audience_auth, "", &.{"rules"} },
        .{ audience_auth, audience_guest, &.{} },
    };
    for (cases) |case| {
        try expectKeys(RateLimits{ .enabled = true, .rules = &.{
            .{ .label = "/a", .duration = 1, .max_requests = 2, .audience = case[0] },
            .{ .label = "/a", .duration = 2, .max_requests = 3, .audience = case[1] },
        } }, case[2]);
    }
}

test "TestRateLimitsFindRateLimitRule" {
    const limits: RateLimits = .{ .rules = &.{
        .{ .label = "abc" },
        .{ .label = "def", .audience = audience_guest },
        .{ .label = "/test/a", .audience = audience_guest },
        .{ .label = "POST /test/a" },
        .{ .label = "/test/a/", .audience = audience_auth },
        .{ .label = "POST /test/a/" },
    } };
    const cases = [_]struct { []const Bytes, []const Bytes, Bytes }{
        .{ &.{}, &.{}, "" },
        .{ &.{"missing"}, &.{}, "" },
        .{ &.{"abc"}, &.{}, "abc" },
        .{ &.{"abc"}, &.{audience_guest}, "" },
        .{ &.{"abc"}, &.{audience_auth}, "" },
        .{ &.{"def"}, &.{audience_guest}, "def" },
        .{ &.{"def"}, &.{audience_auth}, "" },
        .{ &.{"/test"}, &.{}, "" },
        .{ &.{"/test/a"}, &.{}, "/test/a" },
        .{ &.{"/test/a"}, &.{audience_auth}, "/test/a/" },
        .{ &.{"/test/a"}, &.{audience_guest}, "/test/a" },
        .{ &.{"GET /test/a"}, &.{}, "" },
        .{ &.{"POST /test/a"}, &.{}, "POST /test/a" },
        .{ &.{"/test/a/b/c"}, &.{}, "/test/a/" },
        .{ &.{"/test/a/b/c"}, &.{audience_auth}, "/test/a/" },
        .{ &.{"/test/a/b/c"}, &.{audience_guest}, "" },
        .{ &.{"GET /test/a/b/c"}, &.{}, "" },
        .{ &.{"POST /test/a/b/c"}, &.{}, "POST /test/a/" },
        .{ &.{ "/test/a", "abc" }, &.{}, "/test/a" },
    };
    for (cases) |case| {
        const rule = limits.findRateLimitRule(case[0], case[1]);
        try testing.expectEqualStrings(case[2], if (rule) |r| r.label else "");
    }
}

test "TestRateLimitRuleValidate" {
    try expectKeys(RateLimitRule{}, &.{ "label", "duration", "maxRequests" });
    try expectKeys(RateLimitRule{ .label = "@abc", .duration = -1, .max_requests = -1, .audience = "invalid" }, &.{ "label", "duration", "maxRequests", "audience" });
    for ([_]Bytes{ "abc:123", "abc:123", "*:123", "/a/b", "POST /a/b/" }) |label| {
        try expectKeys(RateLimitRule{ .label = label, .duration = 1, .max_requests = 1 }, &.{});
    }
    try expectKeys(RateLimitRule{ .label = "/a/b/", .duration = 1, .max_requests = 1, .audience = "invalid" }, &.{"audience"});
    for ([_]Bytes{ audience_guest, audience_auth }) |audience| {
        try expectKeys(RateLimitRule{ .label = "POST /a/b/", .duration = 1, .max_requests = 1, .audience = audience }, &.{});
    }
}

test "TestRateLimitRuleDurationTime" {
    try testing.expectEqual(0, (RateLimitRule{}).durationNanos());
    try testing.expectEqual(1234 * std.time.ns_per_s, (RateLimitRule{ .duration = 1234 }).durationNanos());
}

test "TestRateLimitRuleString" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { RateLimitRule, Bytes }{
        .{ .{}, "{\"label\":\"\",\"audience\":\"\",\"duration\":0,\"maxRequests\":0}" },
        .{ .{ .label = "POST /a/b/", .duration = 1, .max_requests = 2, .audience = audience_auth }, "{\"label\":\"POST /a/b/\",\"audience\":\"@auth\",\"duration\":1,\"maxRequests\":2}" },
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(arena);
        try case[0].write(arena, &out.writer);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "ip or subnet like netip" {
    for ([_]Bytes{ "127.0.0.1", "10.0.0.1/20", "::1", "2001:db8::/32", "fe80::1%eth0", "1.2.3.4/0", "::ffff:1.2.3.4" }) |v| {
        try testing.expect(isIpOrSubnet(v));
    }
    for ([_]Bytes{ "", "1.2.3", "01.2.3.4", "1.2.3.4/33", "1.2.3.4/08", "1.2.3.4/", "::1/129", "fe80::1%", "1.2.3.4%eth0", "fe80::1%eth0/64" }) |v| {
        try testing.expect(!isIpOrSubnet(v));
    }
}

test "snapshots free everything when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var cache = try Cache.init(gpa);
            defer cache.deinit();
            const held = cache.acquire();
            defer held.release();
            cache.publish(testing.io, try Snapshot.create(gpa, &held.value));
        }
    }.run, .{});
}
