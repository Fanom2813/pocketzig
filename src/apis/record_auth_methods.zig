// Ported from: apis/record_auth_methods.go, core/collection_model_auth_options.go (InitProvider)
const std = @import("std");
const Event = @import("../tools/router/Event.zig");
const auth = @import("record_auth.zig");
const hooks = @import("request_hooks.zig");
const events = @import("record_auth_events.zig");
const base = @import("base.zig");
const Collection = @import("../core/Collection.zig");
const oauth2 = @import("../tools/auth/auth.zig");
const url = @import("../tools/auth/url.zig");
const random = @import("../tools/security/random.zig");
const crypto = @import("../tools/security/crypto.zig");
const json = @import("../tools/json.zig");
const log = std.log.scoped(.apis);
const Bytes = []const u8;

const Provider = struct {
    name: Bytes,
    display_name: Bytes,
    logo: Bytes,
    state: [30]u8,
    auth_url: Bytes,
    verifier: Bytes = "",
    challenge: Bytes = "",
    method: Bytes = "",

    fn write(p: *const Provider, w: *std.Io.Writer, logo: bool) !void {
        const fields = [_][2]Bytes{
            .{ "{\"name\":", p.name },
            .{ ",\"displayName\":", p.display_name },
            .{ ",\"logo\":", if (logo) p.logo else "" },
            .{ ",\"state\":", &p.state },
            .{ ",\"authURL\":", p.auth_url },
            .{ ",\"authUrl\":", p.auth_url },
            .{ ",\"codeVerifier\":", p.verifier },
            .{ ",\"codeChallenge\":", p.challenge },
            .{ ",\"codeChallengeMethod\":", p.method },
        };
        for (fields) |field| {
            try w.writeAll(field[0]);
            try json.writeString(w, field[1]);
        }
        try w.writeByte('}');
    }
};

/// InitProvider: the provider of the registry with what the collection says about it; null for an unknown name.
pub fn initProvider(arena: std.mem.Allocator, config: Collection.OAuth2ProviderConfig) !?oauth2.Provider {
    var provider = oauth2.providerByName(config.name) orelse return null;
    if (config.client_id.len != 0) provider.client_id = config.client_id;
    if (config.client_secret.len != 0) provider.client_secret = config.client_secret;
    if (config.auth_url.len != 0) provider.auth_url = config.auth_url;
    if (config.user_info_url.len != 0) provider.user_info_url = config.user_info_url;
    if (config.token_url.len != 0) provider.token_url = config.token_url;
    if (config.display_name.len != 0) provider.display_name = config.display_name;
    if (config.pkce) |pkce| provider.pkce = pkce;
    if (config.extra == .object) try provider.setExtra(arena, config.extra.object);
    return provider;
}

fn describe(a: *@import("ApiEvent.zig"), config: Collection.OAuth2ProviderConfig) !?Provider {
    const arena = a.event.arena;
    const provider = try initProvider(arena, config) orelse return null;
    var info: Provider = .{
        .name = config.name,
        .display_name = if (provider.display_name.len != 0) provider.display_name else config.name,
        .logo = provider.logo,
        .state = undefined,
        .auth_url = "",
    };
    try random.randomString(a.app.io(), &info.state, random.default_alphabet);
    var options: std.ArrayList(url.Param) = .empty;
    if (std.mem.eql(u8, config.name, "apple")) try options.append(arena, .{ .name = "response_mode", .value = "form_post" });
    if (provider.pkce) {
        const verifier = try arena.alloc(u8, 43);
        try random.randomString(a.app.io(), verifier, random.default_alphabet);
        info.verifier = verifier;
        info.challenge = try arena.dupe(u8, &crypto.s256Challenge(verifier));
        info.method = "S256";
        try options.append(arena, .{ .name = "code_challenge", .value = info.challenge });
        try options.append(arena, .{ .name = "code_challenge_method", .value = info.method });
    }
    // An empty "redirect_uri" at the end, for the client to append its own.
    info.auth_url = try std.mem.concat(arena, u8, &.{ try provider.buildAuthUrl(arena, try arena.dupe(u8, &info.state), options.items), "&redirect_uri=" });
    return info;
}

pub fn handle(e: *Event) Event.Error!void {
    const a = try auth.apiOf(e);
    const collection = try auth.findAuthCollection(a);
    var providers: std.ArrayList(Provider) = .empty;
    if (collection.auth.oauth2.enabled) {
        for (collection.auth.oauth2.providers) |config| {
            const info = describe(a, config) catch |err| return auth.failed(e, err);
            try providers.append(e.arena, info orelse {
                log.debug("failed to setup OAuth2 provider {s}", .{config.name});
                continue;
            });
        }
    }
    var out: std.Io.Writer.Allocating = .init(e.arena);
    write(&out.writer, collection, providers.items) catch return error.Internal;
    try base.respond(e, out.written());
}

fn writeList(w: *std.Io.Writer, providers: []const Provider, logo: bool) !void {
    try w.writeByte('[');
    for (providers, 0..) |*provider, i| {
        if (i != 0) try w.writeByte(',');
        try provider.write(w, logo);
    }
    try w.writeByte(']');
}

fn write(w: *std.Io.Writer, collection: *const Collection, providers: []const Provider) !void {
    const config = &collection.auth;
    const password = config.password_auth.enabled;
    var email = false;
    var username = false;
    try w.writeAll("{\"password\":{\"identityFields\":[");
    if (password) {
        for (config.password_auth.identity_fields, 0..) |field, i| {
            if (i != 0) try w.writeByte(',');
            try json.writeString(w, field);
            if (std.mem.eql(u8, field, "email")) email = true;
            if (std.mem.eql(u8, field, "username")) username = true;
        }
    }
    try w.print("],\"enabled\":{}}},\"oauth2\":{{\"providers\":", .{password});
    try writeList(w, providers, true);
    try w.print(",\"enabled\":{}}},\"mfa\":{{\"enabled\":{},\"duration\":{d}}},\"otp\":{{\"enabled\":{},\"duration\":{d}}},\"authProviders\":", .{
        config.oauth2.enabled,
        config.mfa.enabled,
        if (config.mfa.enabled) config.mfa.duration else 0,
        config.otp.enabled,
        if (config.otp.enabled) config.otp.duration else 0,
    });
    // The legacy copy, without the logos.
    try writeList(w, providers, false);
    try w.print(",\"usernamePassword\":{},\"emailPassword\":{}}}", .{ username, email });
}
