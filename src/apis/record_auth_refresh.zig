// Ported from: apis/record_auth_refresh.go
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const tokens = @import("../core/record_tokens.zig");
const jwt = @import("../tools/security/jwt.zig");
const json = @import("../tools/json.zig");
const Bytes = []const u8;

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const record = a.auth orelse return e.notFoundError("Missing auth record context.", .none);
    var request: events.Subject = .{ .api = a, .collection = record.collection, .record = record };
    try hooks.trigger("on_record_auth_refresh_request", &request, &auth.tags(record.collection), finish);
}

/// The token of the Authorization header, with or without "Bearer ".
fn requestToken(e: *Event) Bytes {
    const header = e.requestHeader("Authorization");
    return if (std.mem.startsWith(u8, header, "Bearer ")) header["Bearer ".len..] else header;
}

fn refreshable(e: *Event, token: Bytes) !bool {
    var claims: json.Object = .empty;
    _ = jwt.parseUnverified(e.arena, token, 0, &claims) catch |err| {
        if (err == error.OutOfMemory) return err;
    };
    const claim = claims.get("refreshable") orelse return false;
    return @import("../core/value.zig").Value.fromJson(claim).toBool();
}

fn finish(request: *events.Subject) Event.Error!void {
    const a = request.api;
    const e = a.event;
    var token = requestToken(e);
    // An impersonation token is not renewed.
    if (refreshable(e, token) catch |err| return auth.failed(e, err)) {
        token = tokens.newAuthToken(request.record, auth.nowNanos(a)) catch |err|
            return e.internalServerError("Failed to refresh auth token.", .{ .cause = err });
    }
    try auth.respondWithToken(a, request.record, token, "", .null);
}
