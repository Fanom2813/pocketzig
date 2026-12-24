// Ported from: core/record_tokens.go
const std = @import("std");
const json = @import("../tools/json.zig");
const jwt = @import("../tools/security/jwt.zig");
const Collection = @import("Collection.zig");
const Record = @import("Record.zig");
const Bytes = []const u8;

pub const type_auth = "auth";
pub const type_file = "file";
pub const type_verification = "verification";
pub const type_password_reset = "passwordReset";
pub const type_email_change = "emailChange";

pub const claim_id = "id";
pub const claim_type = "type";
pub const claim_collection_id = "collectionId";
pub const claim_email = "email";
pub const claim_new_email = "newEmail";
pub const claim_refreshable = "refreshable";

/// A token that can not be refreshed. A duration of zero or less is the one of the collection.
/// The token lives in the record's arena, like those of the functions below. `now_ns` is the Unix time.
pub fn newStaticAuthToken(record: *const Record, now_ns: i96, duration_ns: i64) !Bytes {
    return authToken(record, now_ns, duration_ns, false);
}

pub fn newAuthToken(record: *const Record, now_ns: i96) !Bytes {
    return authToken(record, now_ns, 0, true);
}

fn authToken(record: *const Record, now_ns: i96, duration_ns: i64, refreshable: bool) !Bytes {
    const config = record.collection.auth.auth_token;
    var claims = try claimsFor(record, type_auth);
    try claims.put(record.arena, claim_refreshable, .{ .bool = refreshable });
    return sign(record, claims, config, now_ns, duration_ns);
}

pub fn newVerificationToken(record: *const Record, now_ns: i96) !Bytes {
    var claims = try claimsFor(record, type_verification);
    try claims.put(record.arena, claim_email, .{ .string = try record.email() });
    return sign(record, claims, record.collection.auth.verification_token, now_ns, 0);
}

pub fn newPasswordResetToken(record: *const Record, now_ns: i96) !Bytes {
    var claims = try claimsFor(record, type_password_reset);
    try claims.put(record.arena, claim_email, .{ .string = try record.email() });
    return sign(record, claims, record.collection.auth.password_reset_token, now_ns, 0);
}

pub fn newEmailChangeToken(record: *const Record, now_ns: i96, new_email: Bytes) !Bytes {
    var claims = try claimsFor(record, type_email_change);
    try claims.put(record.arena, claim_email, .{ .string = try record.email() });
    try claims.put(record.arena, claim_new_email, .{ .string = new_email });
    return sign(record, claims, record.collection.auth.email_change_token, now_ns, 0);
}

pub fn newFileToken(record: *const Record, now_ns: i96) !Bytes {
    return sign(record, try claimsFor(record, type_file), record.collection.auth.file_token, now_ns, 0);
}

fn claimsFor(record: *const Record, token_type: Bytes) !json.Object {
    if (!record.collection.isAuth()) return error.NotAuthRecord;
    var claims: json.Object = .empty;
    try claims.put(record.arena, claim_type, .{ .string = token_type });
    try claims.put(record.arena, claim_id, .{ .string = record.id });
    try claims.put(record.arena, claim_collection_id, .{ .string = record.collection.id });
    return claims;
}

fn sign(record: *const Record, claims: json.Object, config: Collection.TokenConfig, now_ns: i96, duration_ns: i64) !Bytes {
    const key = try std.mem.concat(record.arena, u8, &.{ try record.tokenKey(), config.secret });
    if (key.len == 0) return error.MissingSigningKey;
    const duration = if (duration_ns > 0) duration_ns else config.duration *| std.time.ns_per_s;
    return jwt.createNanos(record.arena, claims, key, now_ns, duration);
}

test {
    _ = @import("record_tokens_test.zig");
}
