// Partial port of: apis/record_auth.go, apis/record_helpers.go (RecordAuthResponse, MFA, auth alerts), apis/middlewares_rate_limit.go (the limits of a collection) (execAfterSuccessTx is base.respond)
//! The sign-in routes and what they end in: `respond`.
const std = @import("std");
const Router = @import("../tools/router/Router.zig");
const Event = @import("../tools/router/Event.zig");
const ApiEvent = @import("ApiEvent.zig");
const base = @import("base.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const record_enrich = @import("record_enrich.zig");
const limiter = @import("middlewares/rate_limit.zig");
const Record = @import("../core/Record.zig");
const Collection = @import("../core/Collection.zig");
const record_query = @import("../core/record_query.zig");
const record_tokens = @import("../core/record_tokens.zig");
const db = @import("../core/db.zig");
const core_events = @import("../core/events.zig");
const Mfa = @import("../core/mfa_model.zig").Mfa;
const mfa_query = @import("../core/mfa_query.zig");
const AuthOrigin = @import("../core/auth_origin_model.zig").AuthOrigin;
const auth_origins = @import("../core/auth_origin_query.zig");
const DateTime = @import("../tools/types/DateTime.zig");
const crypto = @import("../tools/security/crypto.zig");
const random = @import("../tools/security/random.zig");
const validation = @import("../tools/validation/validation.zig");
const json = @import("../tools/json.zig");
const mail_send = @import("../mails/send.zig");
const App = @import("../core/App.zig");
const Snapshot = @import("../core/collections.zig").Snapshot;
const otp_query = @import("../core/otp_query.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const log = std.log.scoped(.apis);

const max_auth_origins = 5;

pub fn bind(api: *Router) !void {
    try @import("record_auth_with_oauth2_redirect.zig").bind(api);
    const group = try api.group("/collections/{collection}");
    const owner = @import("middlewares.zig").requireSameCollectionContextAuth("");
    try (try group.get("/auth-methods", @import("record_auth_methods.zig").handle)).bind(rateLimit(&.{"listAuthMethods"}));

    const refresh = try group.post("/auth-refresh", @import("record_auth_refresh.zig").handle);
    try refresh.bind(rateLimit(&.{"authRefresh"}));
    try refresh.bind(owner);

    try (try group.post("/auth-with-password", @import("record_auth_with_password.zig").handle)).bind(rateLimit(&.{ "authWithPassword", "auth" }));
    try (try group.post("/auth-with-oauth2", @import("record_auth_with_oauth2.zig").handle)).bind(rateLimit(&.{ "authWithOAuth2", "auth" }));
    try (try group.post("/request-otp", @import("record_auth_otp_request.zig").handle)).bind(rateLimit(&.{"requestOTP"}));
    try (try group.post("/auth-with-otp", @import("record_auth_with_otp.zig").handle)).bind(rateLimit(&.{ "authWithOTP", "auth" }));
    try (try group.post("/request-password-reset", @import("record_auth_password_reset_request.zig").handle)).bind(rateLimit(&.{"requestPasswordReset"}));
    try (try group.post("/confirm-password-reset", @import("record_auth_password_reset_confirm.zig").handle)).bind(rateLimit(&.{"confirmPasswordReset"}));
    try (try group.post("/request-verification", @import("record_auth_verification_request.zig").handle)).bind(rateLimit(&.{"requestVerification"}));
    try (try group.post("/confirm-verification", @import("record_auth_verification_confirm.zig").handle)).bind(rateLimit(&.{"confirmVerification"}));

    const change = try group.post("/request-email-change", @import("record_auth_email_change_request.zig").handle);
    try change.bind(rateLimit(&.{"requestEmailChange"}));
    try change.bind(owner);
    try (try group.post("/confirm-email-change", @import("record_auth_email_change_confirm.zig").handle)).bind(rateLimit(&.{"confirmEmailChange"}));

    const impersonate = try group.post("/impersonate/{id}", @import("record_auth_impersonate.zig").handle);
    try impersonate.bind(@import("middlewares.zig").requireSuperuserAuth);
}

pub fn apiOf(e: *Event) Event.Error!*ApiEvent {
    return e.api orelse error.Internal;
}

/// The error answer for a failure that is not yet one: 404 for a missing row, else 400.
pub fn failed(e: *Event, err: anyerror) Event.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (e.failure != null) return error.Api;
    if (err == error.NoRows) return e.notFoundError("", .{ .cause = err });
    return e.badRequestError("", .{ .cause = err });
}

pub fn findAuthCollection(a: *ApiEvent) Event.Error!*const Collection {
    const e = a.event;
    const found = a.collections.find(try e.pathValue("collection"));
    if (found) |collection| {
        if (collection.isAuth()) return collection;
    }
    return e.notFoundError("Missing or invalid auth collection context.", .none);
}

/// BindBody into the form of a request.
pub fn readForm(e: *Event, form: anytype) Event.Error!void {
    e.bindInto(form) catch |err| {
        if (err == error.OutOfMemory or e.failure != null) return err;
        return e.badRequestError("An error occurred while loading the submitted data.", .{ .cause = err });
    };
}

pub fn checkForm(e: *Event, errors: validation.Errors) Event.Error!void {
    if (errors.filter() != null) return e.badRequestError("An error occurred while validating the submitted data.", .{ .fields = errors });
}

pub fn tags(collection: *const Collection) [2]Bytes {
    return .{ collection.id, collection.name };
}

pub fn now(a: *ApiEvent) DateTime {
    return .now(a.app.io());
}

pub fn nowNanos(a: *ApiEvent) i96 {
    return std.Io.Timestamp.now(a.app.io(), .real).toNanoseconds();
}

/// Record.SetRandomPassword: a password that nobody knows, and new tokens.
pub fn setRandomPassword(a: *ApiEvent, record: *Record) !void {
    var password: [30]u8 = undefined;
    try random.randomString(a.app.io(), &password, random.default_alphabet);
    try record.set("password", .{ .text = try record.arena.dupe(u8, &password) });
    try record.refreshTokenKey();
    // Without the plain text the field does not validate it.
    const raw = record.getRaw("password");
    if (raw == .password) raw.password.plain = "";
}

/// Record.ValidatePassword.
pub fn validPassword(a: *ApiEvent, record: *const Record, password: Bytes) !bool {
    const raw = record.getRaw("password");
    if (raw != .password) return false;
    return @import("../tools/security/bcrypt.zig").verify(a.app.io(), password, raw.password.hash);
}

/// Counts a request of the client against a limit and fails with 429 past it.
pub fn consumeRate(a: *ApiEvent, slots: []limiter.Slot, id: Bytes, max_requests: i64, duration: i64) Event.Error!void {
    const e = a.event;
    const ip = try a.realIP();
    if (ip.len == 0) {
        log.warn("empty rate limit client key", .{});
        return;
    }
    const key = try e.arena.print("{s}/{d}/{d}", .{ id, max_requests, duration });
    const rule: limiter.Rule = .{
        .label = id,
        .slots = slots,
        .seed = std.hash.Wyhash.hash(0, key),
        .max_requests = std.math.cast(u32, max_requests) orelse return error.Internal,
        .duration = std.math.cast(u32, duration) orelse return error.Internal,
    };
    const seconds = std.math.cast(u32, std.Io.Timestamp.now(a.app.io(), .real).toSeconds()) orelse return error.Internal;
    if (!rule.consume(ip, seconds)) return e.tooManyRequestsError("", .none);
}

/// checkCollectionRateLimit: "users:auth", then "*:auth", then the path.
fn limitCollection(a: *ApiEvent, collection: *const Collection, base_tags: []const Bytes) Event.Error!void {
    const e = a.event;
    const settings = a.settings.value.rate_limits;
    if (!settings.enabled or a.hasSuperuserAuth()) return;
    if (limiter.excluded(try a.realIP(), settings.excluded_ips)) return;

    const pattern = if (e.pattern) |p| p.str else e.path;
    const path = try @import("../tools/router/Pattern.zig").decode(e.arena, e.path);
    var labels: std.ArrayList(Bytes) = .empty;
    var id: std.ArrayList(u8) = .empty;
    try id.print(e.arena, "{s}{s}", .{ collection.id, pattern });
    for (base_tags) |tag| {
        try id.appendSlice(e.arena, tag);
        try labels.append(e.arena, try e.arena.print("{s}:{s}", .{ collection.name, tag }));
    }
    for (base_tags) |tag| try labels.append(e.arena, try e.arena.print("*:{s}", .{tag}));
    try labels.append(e.arena, try e.arena.print("{s} {s}", .{ e.method, path }));
    try labels.append(e.arena, path);

    const audience: Bytes = if (a.auth == null) "@guest" else "@auth";
    const rule = settings.findRateLimitRule(labels.items, &.{ "", audience }) orelse return;
    try id.appendSlice(e.arena, rule.audience);
    try consumeRate(a, a.limits, id.items, rule.max_requests, rule.duration);
}

/// collectionPathRateLimit: it takes the place of the rate limit of the router.
pub fn rateLimit(comptime base_tags: []const Bytes) Router.Middleware {
    return .{ .id = limiter.id, .priority = limiter.priority, .call = struct {
        fn call(e: *Event) Event.Error!void {
            const a = try apiOf(e);
            const collection = a.collections.find(try e.pathValue("collection")) orelse
                return e.notFoundError("Missing or invalid collection context.", .none);
            try limitCollection(a, collection, base_tags);
            try e.next();
        }
    }.call };
}

/// RecordAuthResponse: with a new token.
pub fn respond(a: *ApiEvent, record: *Record, auth_method: Bytes, meta: json.Value) Event.Error!void {
    const token = record_tokens.newAuthToken(record, nowNanos(a)) catch |err|
        return a.event.internalServerError("Failed to create auth token.", .{ .cause = err });
    try respondWithToken(a, record, token, auth_method, meta);
}

/// The rule of the collection, then OnRecordAuthRequest, MFA, the record as the caller may see it and the alert
/// about a new device.
pub fn respondWithToken(a: *ApiEvent, record: *Record, token: Bytes, auth_method: Bytes, meta: json.Value) Event.Error!void {
    const e = a.event;
    const collection = record.collection;
    // A sign-in carries no auth yet, so the whitelist of the middleware does not see it.
    if (std.mem.eql(u8, collection.name, "_superusers")) {
        const ips = a.settings.value.superuser_ips;
        if (ips.len != 0 and !limiter.excluded(try a.realIP(), ips))
            return e.forbiddenError("", .{ .text = "superuser IP is not whitelisted" });
    }
    const info = try a.requestInfo();
    const refused = "The request doesn't satisfy the collection requirements to authenticate.";
    const allowed = record_query.canAccessRecord(a.app, e.arena, record, info, collection.auth.auth_rule) catch |err|
        return e.forbiddenError(refused, .{ .cause = err });
    if (!allowed) return e.forbiddenError(refused, .none);

    var request: events.Auth = .{ .api = a, .collection = collection, .record = record, .token = token, .meta = meta, .auth_method = auth_method };
    try hooks.trigger("on_record_auth_request", &request, &tags(collection), finish);
}

fn finish(request: *events.Auth) Event.Error!void {
    const a = request.api;
    const e = a.event;
    const record = request.record;
    if (e.written()) return;

    const mfa_id = try checkMfa(a, record, request.auth_method);
    if (mfa_id.len != 0) {
        // Written now, and still an error, so that the middlewares know that another step is needed.
        var object: json.Object = .empty;
        try object.put(e.arena, "mfaId", .{ .string = mfa_id });
        try e.json(401, .{ .object = object });
        return e.unauthorizedError("Requires additional authentication factor.", .none);
    }

    var own = (try a.requestInfo()).*;
    own.auth = record;
    if (std.mem.eql(u8, record.collection.name, "_superusers")) {
        for (record.collection.fields.items()) |*field| record.unhide(&.{field.name()}) catch |err| return failed(e, err);
    }
    record.ignore_email_visibility = true;
    record_enrich.enrichRecords(.{ .app = a.app, .arena = e.arena, .collections = a.collections, .request_info = &own }, &.{record}, &.{}) catch |err|
        return failed(e, err);

    if (request.auth_method.len != 0 and record.collection.auth.auth_alert.enabled) {
        authAlert(a, record) catch |err| log.warn("failed to send login alert: {t}", .{err});
    }

    var out: std.Io.Writer.Allocating = .init(e.arena);
    writeAuth(request, &out.writer) catch return error.Internal;
    try base.respond(e, out.written());
}

fn writeAuth(request: *const events.Auth, w: *std.Io.Writer) !void {
    try w.writeByte('{');
    if (request.meta != .null) {
        try w.writeAll("\"meta\":");
        // Go writes the keys of a map in order.
        try request.meta.writeOrdered(request.api.event.arena, w, true);
        try w.writeByte(',');
    }
    try w.writeAll("\"record\":");
    try request.record.writeJson(w);
    try w.writeAll(",\"token\":");
    try json.writeString(w, request.token);
    try w.writeByte('}');
}

/// The id of a new MFA session when another method is still needed, "" when the sign-in is complete.
fn checkMfa(a: *ApiEvent, record: *Record, auth_method: Bytes) Event.Error!Bytes {
    const e = a.event;
    const config = &record.collection.auth.mfa;
    if (!config.enabled or auth_method.len == 0) return "";

    if (config.rule.len != 0) {
        // Go's wantsMFA runs the query for a superuser's request too.
        const info = try a.requestInfo();
        const wanted = record_query.matchesRule(a.app, e.arena, record, info, config.rule) catch |err|
            return e.badRequestError("Failed to authenticate.", .{ .cause = err });
        if (!wanted) return "";
    }

    var mfa_id = try e.queryFirst("mfaId");
    if (mfa_id.len == 0) {
        var form: struct {
            mfa_id: Bytes = "",
            pub const form_names = .{ .mfa_id = "mfaId" };
            pub const json_names = .{ .mfa_id = "mfaId" };
        } = .{};
        e.bindInto(&form) catch |err| {
            if (err == error.OutOfMemory or e.failure != null) return err;
            return e.badRequestError("Failed to read MFA Id", .{ .cause = err });
        };
        mfa_id = form.mfa_id;
    }

    if (mfa_id.len == 0) return startMfa(a, record, auth_method) catch |err|
        e.internalServerError("Failed to create MFA record", .{ .cause = err });

    const expired = "Invalid or expired MFA session.";
    const mfa = mfa_query.findById(a.app, e.arena, mfa_id) catch |err| return e.badRequestError(expired, .{ .cause = err });
    const max_age = @as(i128, config.duration) * std.time.ns_per_s;
    if (mfa.hasExpired(now(a), max_age) catch true) {
        deleteMfa(a, mfa);
        return e.badRequestError(expired, .none);
    }
    const owner = mfa.recordRef() catch |err| return failed(e, err);
    const owning = mfa.collectionRef() catch |err| return failed(e, err);
    if (!std.mem.eql(u8, owner, record.id) or !std.mem.eql(u8, owning, record.collection.id)) {
        return e.badRequestError("Invalid MFA session.", .none);
    }
    const method = mfa.method() catch |err| return failed(e, err);
    if (std.mem.eql(u8, method, auth_method)) return e.badRequestError("A different authentication method is required.", .none);
    deleteMfa(a, mfa);
    return "";
}

fn startMfa(a: *ApiEvent, record: *Record, auth_method: Bytes) !Bytes {
    const arena = a.event.arena;
    const mfa = try Mfa.init(a.app, arena);
    try mfa.setCollectionRef(record.collection.id);
    try mfa.setRecordRef(record.id);
    try mfa.setMethod(auth_method);
    var failure: core_events.Failure = .{};
    try mfa.save(a.app, arena, &failure);
    return mfa.record.id;
}

fn deleteMfa(a: *ApiEvent, mfa: Mfa) void {
    var failure: core_events.Failure = .{};
    db.delete(a.app, a.event.arena, .{ .record = mfa.record }, &failure) catch |err|
        log.warn("failed to delete expired MFA record: {t}", .{err});
}

/// Remembers the device (its address and browser) and mails the owner about a new one.
fn authAlert(a: *ApiEvent, record: *Record) !void {
    const e = a.event;
    const arena = e.arena;
    const ip = try a.realIP();
    var agent = e.requestHeader("User-Agent");
    if (agent.len > 200) agent = try arena.print("{s}...", .{agent[0..200]});
    const fingerprint = crypto.md5(try std.mem.concat(arena, u8, &.{ ip, agent }));
    var buffer: [48]u8 = undefined;
    const info = try arena.print("{s} - {s} {s}", .{ now(a).string(&buffer), ip, agent });

    const origins = try auth_origins.findAllByRecord(a.app, arena, record);
    var current: ?AuthOrigin = null;
    for (origins) |origin| {
        if (std.mem.eql(u8, try origin.fingerprint(), &fingerprint)) {
            current = origin;
            break;
        }
    }
    const is_new = current == null;
    const origin = current orelse blk: {
        const created = try AuthOrigin.init(a.app, arena);
        try created.setCollectionRef(record.collection.id);
        try created.setRecordRef(record.id);
        try created.setFingerprint(try arena.dupe(u8, &fingerprint));
        break :blk created;
    };

    // Not for the first sign-in. The request waits for the mail, but not for long.
    if (origins.len != 0 and is_new and (try record.email()).len != 0) {
        try mail_send.authAlert(a.app, arena, record, info, .fromSeconds(15));
    }

    // The newest stay; not in a transaction, to lock less.
    if (is_new and origins.len >= max_auth_origins) {
        var i = origins.len;
        while (i >= max_auth_origins) : (i -= 1) {
            var failure: core_events.Failure = .{};
            db.delete(a.app, arena, .{ .record = origins[i - 1].record }, &failure) catch |err|
                log.warn("failed to delete an old auth origin: {t}", .{err});
        }
    }

    var failure: core_events.Failure = .{};
    try origin.save(a.app, arena, &failure);
}

/// How long a mail of one kind is not sent again.
const resend_after = 2 * std.time.ns_per_min;

/// The key of Go's getPasswordResetResendKey and getVerificationResendKey.
pub fn resendKey(arena: Allocator, comptime kind: Bytes, record: *const Record) !Bytes {
    return arena.print("@limit" ++ kind ++ "Email_{s}{s}", .{ record.collection.id, record.id });
}

pub fn wasSent(a: *ApiEvent, key: Bytes) bool {
    return a.app.shared.marks.has(a.app.io(), key, nowNanos(a));
}

pub const Mail = union(enum) {
    otp: struct { id: Bytes, password: Bytes },
    password_reset,
    verification,
};

/// A mail that the request does not wait for. It reads the record again, in memory of its own.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    app: App,
    collections: *Snapshot,
    collection_id: Bytes,
    record_id: Bytes,
    mail: Mail,

    fn run(job: *Job) void {
        const collections = job.collections;
        defer collections.release();
        // The job is in its own arena.
        var arena = job.arena;
        defer arena.deinit();
        const collection = collections.find(job.collection_id) orelse return;
        const record = record_query.findRecordById(job.app, arena.allocator(), collection, job.record_id) catch |err|
            return log.err("failed to read the record of a mail: {t}", .{err});
        deliver(job.app, arena.allocator(), record, job.mail);
    }
};

fn deliver(app: App, arena: Allocator, record: *Record, mail: Mail) void {
    switch (mail) {
        .otp => |otp| mail_send.otp(app, arena, record, otp.id, otp.password) catch |err| {
            log.err("failed to send OTP email: {t}", .{err});
            const found = otp_query.findById(app, arena, otp.id) catch return;
            var failure: core_events.Failure = .{};
            db.delete(app, arena, .{ .record = found.record }, &failure) catch |second|
                log.err("failed to delete the unsent OTP: {t}", .{second});
        },
        .password_reset => {
            mail_send.passwordReset(app, arena, record) catch |err|
                return log.err("failed to send password reset email: {t}", .{err});
            mark(app, arena, "PasswordReset", record);
        },
        .verification => {
            mail_send.verification(app, arena, record) catch |err|
                log.err("failed to send verification email: {t}", .{err});
            mark(app, arena, "Verification", record);
        },
    }
}

fn mark(app: App, arena: Allocator, comptime kind: Bytes, record: *const Record) void {
    const at = std.Io.Timestamp.now(app.io(), .real).toNanoseconds();
    const key = resendKey(arena, kind, record) catch return;
    app.shared.marks.put(app.shared.gpa, app.io(), key, "", at, at + resend_after) catch |err|
        log.warn("failed to remember a sent mail: {t}", .{err});
}

fn startJob(a: *ApiEvent, group: *std.Io.Group, record: *const Record, mail: Mail) !void {
    var arena: std.heap.ArenaAllocator = .init(a.app.shared.gpa);
    errdefer arena.deinit();
    const memory = arena.allocator();
    const job = try memory.create(Job);
    const copy: Mail = switch (mail) {
        .otp => |otp| .{ .otp = .{ .id = try memory.dupe(u8, otp.id), .password = try memory.dupe(u8, otp.password) } },
        else => mail,
    };
    const collection_id = try memory.dupe(u8, record.collection.id);
    const record_id = try memory.dupe(u8, record.id);
    const collections = try a.app.collections();
    errdefer collections.release();
    // Without the transaction of the request, which is over when the job runs.
    job.* = .{ .arena = arena, .app = .{ .shared = a.app.shared }, .collections = collections, .collection_id = collection_id, .record_id = record_id, .mail = copy };
    try group.concurrent(a.app.io(), Job.run, .{job});
}

/// Sends in the background where there is one, else before it returns. A failure is only logged.
pub fn sendLater(a: *ApiEvent, record: *Record, mail: Mail) void {
    if (a.background) |group| {
        if (startJob(a, group, record, mail)) |_| return else |err| log.warn("no background task for a mail: {t}", .{err});
    }
    deliver(a.app, a.event.arena, record, mail);
}
