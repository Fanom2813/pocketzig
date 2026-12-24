// Ported from: tools/auth/apple.go, bitbucket.go, box.go, discord.go, facebook.go, gitea.go, gitee.go, github.go, gitlab.go, google.go, instagram.go, kakao.go, lark.go, linear.go, livechat.go, mailcow.go, microsoft.go, monday.go, notion.go, oidc.go, patreon.go, planningcenter.go, spotify.go, strava.go, trakt.go, twitch.go, twitter.go, vk.go, wakatime.go, yandex.go
//! From what a provider says about a user to the user PocketBase knows (their FetchAuthUser).
const std = @import("std");
const auth = @import("auth.zig");
const Provider = @import("Provider.zig");
const id_token = @import("id_token.zig");
const json = @import("../json.zig");
const DateTime = @import("../types/DateTime.zig");
const is = @import("../validation/is.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Where the fields of a user are in the answer of a provider. A path is names and indexes with dots.
pub const Mapping = struct {
    id: Bytes = "id",
    /// Whether the id is a string, a number, or a number where 0 stands for none.
    id_kind: enum { string, int, int_nonzero } = .string,
    name: Bytes = "",
    /// Appended to the name after a space.
    last_name: Bytes = "",
    username: Bytes = "",
    avatar: Bytes = "",
    email: Bytes = "",
    /// Booleans that must all be true for the email to count.
    verified: []const Bytes = &.{},
    /// The same for a claim that may come as a boolean or a string.
    truthy: Bytes = "",
    /// What the account must have.
    require: ?Require = null,

    pub const Require = struct {
        path: Bytes,
        is: union(enum) { bool: bool, string: Bytes, int: i64 },
        message: Bytes,
        /// A field quoted after the message.
        show: Bytes = "",
    };
};

/// The answer of a provider. A field that is absent or null is empty; one of another type is an
/// error, as when Go reads into a struct.
pub const Answer = struct {
    call: *auth.Call,
    root: json.Value,

    pub fn parse(call: *auth.Call, data: Bytes) !Answer {
        const root = json.parse(call.arena, data, .strict) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return call.fail("failed to read the answer: {s}", .{@errorName(err)}),
        };
        if (root != .object and root != .null) return call.fail("failed to read the answer: not an object", .{});
        return .{ .call = call, .root = root };
    }

    fn mismatch(answer: Answer, path: Bytes) error{ OAuth2, OutOfMemory } {
        return answer.call.fail("failed to read the answer: unexpected type of \"{s}\"", .{path});
    }

    pub fn get(answer: Answer, path: Bytes) !json.Value {
        var current = answer.root;
        if (path.len == 0) return .null;
        var parts = std.mem.splitScalar(u8, path, '.');
        while (parts.next()) |part| {
            if (current == .null) break;
            if (std.fmt.parseInt(usize, part, 10)) |index| {
                if (current != .array) return answer.mismatch(path);
                current = if (index < current.array.len) current.array[index] else .null;
            } else |_| {
                if (current != .object) return answer.mismatch(path);
                current = current.object.get(part) orelse .null;
            }
        }
        return current;
    }

    pub fn string(answer: Answer, path: Bytes) !Bytes {
        return switch (try answer.get(path)) {
            .null => "",
            .string => |s| s,
            else => answer.mismatch(path),
        };
    }

    pub fn int(answer: Answer, path: Bytes) !i64 {
        return switch (try answer.get(path)) {
            .null => 0,
            .integer => |n| n,
            else => answer.mismatch(path),
        };
    }

    pub fn boolean(answer: Answer, path: Bytes) !bool {
        return switch (try answer.get(path)) {
            .null => false,
            .bool => |b| b,
            else => answer.mismatch(path),
        };
    }

    fn object(answer: Answer) json.Object {
        return if (answer.root == .object) answer.root.object else .empty;
    }
};

/// Go's `cast.ToBool` for what JSON can hold.
pub fn truthy(value: json.Value) bool {
    return switch (value) {
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |f| f != 0,
        // strconv.ParseBool
        .string => |s| for ([_]Bytes{ "1", "t", "T", "TRUE", "true", "True" }) |yes| {
            if (std.mem.eql(u8, s, yes)) break true;
        } else false,
        else => false,
    };
}

pub fn fetch(provider: *const Provider, call: *auth.Call, token: auth.Token) !auth.User {
    const answer: Answer = try .parse(call, try provider.fetchRawUserInfo(call, token));
    const map = provider.user;
    var user: auth.User = .{
        .raw_user = answer.object(),
        .access_token = token.access_token,
        .refresh_token = token.refresh_token,
        .expiry = token.expiry,
    };

    switch (map.id_kind) {
        .string => user.id = try answer.string(map.id),
        .int, .int_nonzero => {
            const n = try answer.int(map.id);
            if (n != 0 or map.id_kind == .int) user.id = try std.fmt.allocPrint(call.arena, "{d}", .{n});
        },
    }
    user.name = try answer.string(map.name);
    if (map.last_name.len > 0) user.name = try std.mem.concat(call.arena, u8, &.{ user.name, " ", try answer.string(map.last_name) });
    user.username = try answer.string(map.username);
    user.avatar_url = try answer.string(map.avatar);
    const email = try answer.string(map.email);
    var verified = true;
    for (map.verified) |path| {
        if (!try answer.boolean(path)) verified = false;
    }
    if (map.truthy.len > 0) verified = truthy(try answer.get(map.truthy));
    if (map.require) |require| {
        const met = switch (require.is) {
            .bool => |want| try answer.boolean(require.path) == want,
            .string => |want| std.mem.eql(u8, try answer.string(require.path), want),
            .int => |want| try answer.int(require.path) == want,
        };
        if (!met) {
            if (require.show.len == 0) return call.fail("{s}", .{require.message});
            return call.fail("{s} ({s}: \"{f}\")", .{ require.message, require.show, std.zig.fmtString(try answer.string(require.show)) });
        }
    }
    if (verified) user.email = email;

    switch (provider.kind) {
        .bitbucket => user.email = try bitbucketEmail(provider, call, token),
        .discord => {
            const avatar = try answer.string("avatar");
            if (avatar.len > 0) user.avatar_url = try std.fmt.allocPrint(call.arena, "https://cdn.discordapp.com/avatars/{s}/{s}.png", .{ user.id, avatar });
            const discriminator = try answer.string("discriminator");
            user.name = try answer.string("global_name");
            if (user.name.len == 0) {
                user.name = user.username;
                if (discriminator.len > 0 and !std.mem.eql(u8, discriminator, "0")) {
                    user.name = try std.mem.concat(call.arena, u8, &.{ user.name, "#", discriminator });
                }
            }
        },
        .github, .gitea => user.email = verifiedPrimaryEmail(provider, call, token) catch |err| switch (err) {
            error.OAuth2 => if (provider.kind == .gitea) return call.fail("failed to fetch primary email: {s}", .{call.message}) else return err,
            else => return err,
        },
        .gitee => if (email.len == 0 or !is.emailFormat(email)) {
            user.email = try giteeEmail(call, token);
        },
        .gitlab => {
            const confirmed = try answer.string("confirmed_at");
            user.email = if (confirmedAt(confirmed)) email else "";
        },
        .instagram => if (user.raw_user.get("permissions") == null) {
            if (token.raw.get("permissions")) |permissions| {
                if (permissions != .null) {
                    // The answer keeps its object, the user gets a copy with one more field.
                    var raw = try user.raw_user.clone(call.arena);
                    try raw.put(call.arena, "permissions", permissions);
                    user.raw_user = raw;
                }
            }
        },
        .mailcow => if (std.mem.findScalar(u8, user.username, '@')) |at| {
            user.username = user.username[0..at];
        },
        .microsoft => user.email = try microsoftEmail(provider, call, token, email),
        .twitch => {
            const data = try answer.get("data");
            if (data != .array or data.array.len == 0) return call.fail("failed to fetch AuthUser data", .{});
        },
        .vk => {
            const response = try answer.get("response");
            if (response != .array or response.array.len == 0) return call.fail("missing response entry", .{});
            user.name = std.mem.trim(u8, user.name, " \t\r\n");
            if (token.raw.get("email")) |found| {
                if (found == .string) user.email = found.string;
            }
        },
        .wakatime => if (!try answer.boolean("data.photo_public")) {
            user.avatar_url = "";
        },
        .yandex => user.avatar_url = if (try answer.boolean("is_avatar_empty"))
            ""
        else
            try std.mem.concat(call.arena, u8, &.{ "https://avatars.yandex.net/get-yapic/", user.avatar_url, "/islands-200" }),
        else => {},
    }
    return user;
}

/// Whether Go's `time.Parse(time.RFC3339, text)` gives a time that is not zero.
fn confirmedAt(text: Bytes) bool {
    if (text.len < "2006-01-02T15:04:05Z".len or text[10] != 'T') return false;
    const zoned = text[text.len - 1] == 'Z' or
        (text.len >= 25 and (text[text.len - 6] == '+' or text[text.len - 6] == '-') and text[text.len - 3] == ':');
    return zoned and !DateTime.parse(text).isZero();
}

fn extraRequest(call: *auth.Call, token: auth.Token, address: Bytes) !auth.Response {
    return call.send(.{ .url = address, .headers = try Provider.authorization(call.arena, token, &.{}) });
}

fn list(answer: Answer, path: Bytes) ![]const json.Value {
    return switch (try answer.get(path)) {
        .null => &.{},
        .array => |items| items,
        else => answer.mismatch(path),
    };
}

/// The answer of a request whose whole body is a list.
fn listBody(call: *auth.Call, body: Bytes) ![]const json.Value {
    const root = json.parse(call.arena, body, .strict) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return call.fail("failed to read the answer: {s}", .{@errorName(err)}),
    };
    return switch (root) {
        .null => &.{},
        .array => |items| items,
        else => call.fail("failed to read the answer: not a list", .{}),
    };
}

/// An element of a list, which Go reads into a struct.
fn element(call: *auth.Call, item: json.Value) !Answer {
    if (item != .object and item != .null) return call.fail("failed to read the answer: not an object", .{});
    return .{ .call = call, .root = item };
}

/// GitHub and Gitea list the addresses apart.
fn verifiedPrimaryEmail(provider: *const Provider, call: *auth.Call, token: auth.Token) !Bytes {
    const response = try extraRequest(call, token, try std.mem.concat(call.arena, u8, &.{ provider.user_info_url, "/emails" }));
    // The user may not have allowed this.
    if (response.status == 401 or response.status == 403 or response.status == 404) return "";
    var found: Bytes = "";
    for (try listBody(call, response.body)) |item| {
        const entry = try element(call, item);
        const email = try entry.string("email");
        const verified = try entry.boolean("verified");
        const primary = try entry.boolean("primary");
        if (verified and primary and found.len == 0) found = email;
    }
    return found;
}

fn giteeEmail(call: *auth.Call, token: auth.Token) !Bytes {
    const response = try extraRequest(call, token, "https://gitee.com/api/v5/emails");
    if (response.status == 401 or response.status == 403 or response.status == 404) return "";
    return giteePrimary(call, response.body) catch |err| switch (err) {
        // An answer that can not be read means no address.
        error.OAuth2 => "",
        else => err,
    };
}

fn giteePrimary(call: *auth.Call, body: Bytes) !Bytes {
    var found: Bytes = "";
    for (try listBody(call, body)) |item| {
        const entry = try element(call, item);
        const email = try entry.string("email");
        const confirmed = std.mem.eql(u8, try entry.string("state"), "confirmed");
        for (try list(entry, "scope")) |scope| {
            if (scope != .string and scope != .null) return entry.mismatch("scope");
            if (found.len == 0 and confirmed and scope == .string and std.mem.eql(u8, scope.string, "primary") and is.emailFormat(email)) found = email;
        }
    }
    return found;
}

fn bitbucketEmail(provider: *const Provider, call: *auth.Call, token: auth.Token) !Bytes {
    const response = try extraRequest(call, token, try std.mem.concat(call.arena, u8, &.{ provider.user_info_url, "/emails" }));
    // For example a missing scope.
    if (response.status >= 400) return "";
    const answer: Answer = try .parse(call, response.body);
    var found: Bytes = "";
    for (try list(answer, "values")) |item| {
        const entry = try element(call, item);
        const email = try entry.string("email");
        const primary = try entry.boolean("is_primary");
        const confirmed = try entry.boolean("is_confirmed");
        if (primary and confirmed and found.len == 0) found = email;
    }
    return found;
}

/// Which claim of the id_token to trust is up to the settings of the collection.
fn microsoftEmail(provider: *const Provider, call: *auth.Call, token: auth.Token, mail: Bytes) !Bytes {
    const option = provider.extra.get("idTokenEmailClaim") orelse return mail;
    const choice = std.meta.stringToEnum(enum { any_verified, verified_primary_email, email_and_xms_edov, email }, if (option == .string) option.string else return mail) orelse return mail;
    const claims = try id_token.trustedClaims(provider, call, token) orelse return "";
    switch (choice) {
        .any_verified => {
            const primary = id_token.string(claims, "verified_primary_email");
            return if (primary.len > 0) primary else edovEmail(claims);
        },
        .verified_primary_email => return id_token.string(claims, "verified_primary_email"),
        .email_and_xms_edov => return edovEmail(claims),
        .email => return id_token.string(claims, "email"),
    }
}

fn edovEmail(claims: json.Object) Bytes {
    const flag = claims.get("xms_edov") orelse return "";
    return if (truthy(flag)) id_token.string(claims, "email") else "";
}
