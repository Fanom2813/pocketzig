// PocketBase has no tests of its certificates: these run the client against a server made here, which checks the
// signatures, nonces and requests as RFC 8555 says, and compare the cache with files that Go wrote.
const std = @import("std");
const tls = @import("tls");
const acme = @import("acme.zig");
const json = @import("../json.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const day = 24 * 3600;

// As Go wrote them: an account key (SEC 1 and PKCS #8 of the same key) and a certificate file of autocert.
const go_account =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MHcCAQEEIOFLIGpC5gGVh7EnBz8t28K9TkiuDw2COT4lzpmSIGn7oAoGCCqGSM49
    \\AwEHoUQDQgAEgbcQkdLcHNLfoJ0P9n4/PXe1CeYlxFXGdE7GaXgqAqFrYHd7B350
    \\CojNT68tiNckIWHle1+NfjW7Kiy0pvjWFA==
    \\-----END EC PRIVATE KEY-----
    \\
;
const go_account_pkcs8 =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg4UsgakLmAZWHsScH
    \\Py3bwr1OSK4PDYI5PiXOmZIgafuhRANCAASBtxCR0twc0t+gnQ/2fj89d7UJ5iXE
    \\VcZ0TsZpeCoCoWtgd3sHfnQKiM1Pry2I1yQhYeV7X41+NbsqLLSm+NYU
    \\-----END PRIVATE KEY-----
    \\
;
const go_certificate =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MHcCAQEEIHwy0apM0fLWCpG33cyfebsMN6bPS+3WSMhVVznNybrOoAoGCCqGSM49
    \\AwEHoUQDQgAEscDspJKY1NDkCrik5r7yYUCDb6qy/AG+RmkHb20pXyS7rYjdEHEO
    \\grPhUbelPrBjbJl3rMeNVyh7Mqh+jHO4jg==
    \\-----END EC PRIVATE KEY-----
    \\-----BEGIN CERTIFICATE-----
    \\MIIBRjCB7KADAgECAgEHMAoGCCqGSM49BAMCMBsxGTAXBgNVBAMTEG9sZC5leGFt
    \\cGxlLnRlc3QwIBcNMjAwMTAxMDAwMDAwWhgPMjA5MDAxMDEwMDAwMDBaMBsxGTAX
    \\BgNVBAMTEG9sZC5leGFtcGxlLnRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNC
    \\AASxwOykkpjU0OQKuKTmvvJhQINvqrL8Ab5GaQdvbSlfJLutiN0QcQ6Cs+FRt6U+
    \\sGNsmXesx41XKHsyqH6Mc7iOox8wHTAbBgNVHREEFDASghBvbGQuZXhhbXBsZS50
    \\ZXN0MAoGCCqGSM49BAMCA0kAMEYCIQCn27Val5JQ5I5XXnKBp3kGvi8OMjVjURzr
    \\sfCE+iw7NwIhALuw+CY15JRtOhpVIkkUkj5+shKTAIVH8iaZoTqwqgbM
    \\-----END CERTIFICATE-----
    \\
;

const base = "https://ca.test";

/// A certificate authority that speaks ACME. It has one account and keeps everything in its arena.
const Fake = struct {
    arena: Allocator,
    ca: Ecdsa.KeyPair,
    /// The time of the certificates that it makes.
    now: i64,
    manager: ?*acme.Manager = null,
    account: ?Ecdsa.PublicKey = null,
    nonces: std.StringArrayHashMapUnmanaged(void) = .empty,
    serial: u32 = 0,
    orders: std.ArrayList(Order) = .empty,
    requests: usize = 0,
    deactivated: usize = 0,
    // What goes wrong.
    refuse_nonce: usize = 0,
    rate_limited: bool = false,
    wrong_challenge: bool = false,

    const Order = struct {
        name: Bytes,
        token: Bytes,
        authorization: Bytes = "pending",
        status: Bytes = "pending",
        chain: Bytes = "",
        polled: bool = false,
    };

    fn transport(f: *Fake) acme.Transport {
        return .{ .context = f, .send = send };
    }

    fn nonce(f: *Fake) !Bytes {
        f.serial += 1;
        const value = try f.arena.print("nonce{d}", .{f.serial});
        try f.nonces.put(f.arena, value, {});
        return value;
    }

    fn send(context: *anyopaque, arena: Allocator, request: acme.Request) anyerror!acme.Reply {
        const f: *Fake = @ptrCast(@alignCast(context));
        f.requests += 1;
        var reply = try f.serve(arena, request);
        reply.nonce = try f.nonce();
        return reply;
    }

    fn decode(f: *Fake, text: Bytes) !Bytes {
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const out = try f.arena.alloc(u8, try decoder.calcSizeForSlice(text));
        try decoder.decode(out, text);
        return out;
    }

    fn string(value: json.Value, name: Bytes) !Bytes {
        const member = value.get(name) orelse return error.Missing;
        return if (member == .string) member.string else error.NotAString;
    }

    /// The payload of a JWS, after its nonce, URL and signature are checked.
    fn verify(f: *Fake, request: acme.Request) !?Bytes {
        const body = try json.parse(f.arena, request.body, .strict);
        const protected = try string(body, "protected");
        const payload = try string(body, "payload");
        const header = try json.parse(f.arena, try f.decode(protected), .strict);
        try testing.expectEqualStrings("ES256", try string(header, "alg"));
        try testing.expectEqualStrings(request.url, try string(header, "url"));
        if (!f.nonces.swapRemove(try string(header, "nonce"))) return null;
        const is_new = std.mem.eql(u8, request.url, base ++ "/account");
        if (header.get("jwk")) |key| {
            try testing.expect(is_new);
            var sec1: [65]u8 = undefined;
            sec1[0] = 4;
            @memcpy(sec1[1..33], try f.decode(try string(key, "x")));
            @memcpy(sec1[33..65], try f.decode(try string(key, "y")));
            f.account = try .fromSec1(&sec1);
        } else {
            try testing.expect(!is_new);
            try testing.expectEqualStrings(base ++ "/account/1", try string(header, "kid"));
        }
        const bytes = try f.decode(try string(body, "signature"));
        const signature: Ecdsa.Signature = .fromBytes(bytes[0..64].*);
        try signature.verify(try f.arena.print("{s}.{s}", .{ protected, payload }), f.account.?);
        return try f.decode(payload);
    }

    fn orderJson(f: *Fake, arena: Allocator, n: usize) !Bytes {
        const o = f.orders.items[n];
        return arena.print("{{\"status\":\"{s}\",\"authorizations\":[\"{s}/authz/{d}\"],\"finalize\":\"{s}/finalize/{d}\"," ++
            "\"certificate\":\"{s}/cert/{d}\"}}", .{ o.status, base, n, base, n, base, n });
    }

    fn serve(f: *Fake, arena: Allocator, request: acme.Request) !acme.Reply {
        const url = request.url;
        if (std.mem.eql(u8, url, base ++ "/directory")) return .{
            .status = 200,
            .body = "{\"newNonce\":\"" ++ base ++ "/nonce\",\"newAccount\":\"" ++ base ++ "/account\",\"newOrder\":\"" ++ base ++ "/order\"}",
        };
        if (std.mem.eql(u8, url, base ++ "/nonce")) return .{ .status = 200 };
        try testing.expectEqualStrings("POST", request.method);
        const bad_nonce: acme.Reply = .{ .status = 400, .body = "{\"type\":\"urn:ietf:params:acme:error:badNonce\"}" };
        const payload = try f.verify(request) orelse return bad_nonce;
        if (f.refuse_nonce > 0) {
            f.refuse_nonce -= 1;
            return bad_nonce;
        }
        if (std.mem.eql(u8, url, base ++ "/account")) {
            try testing.expectEqualStrings("{\"termsOfServiceAgreed\":true}", payload);
            return .{ .status = 201, .location = base ++ "/account/1" };
        }
        if (std.mem.eql(u8, url, base ++ "/order")) {
            if (f.rate_limited) return .{ .status = 429, .retry_after = 7200, .body = "{\"type\":\"urn:ietf:params:acme:error:rateLimited\"}" };
            const value = try json.parse(f.arena, payload, .strict);
            const name = try string(value.get("identifiers").?.array[0], "value");
            const n = f.orders.items.len;
            try f.orders.append(f.arena, .{ .name = name, .token = try f.arena.print("token_{d}", .{n}) });
            return .{ .status = 201, .body = try f.orderJson(arena, n), .location = try arena.print("{s}/order/{d}", .{ base, n }) };
        }
        var parts = std.mem.splitBackwardsScalar(u8, url, '/');
        const n = try std.fmt.parseInt(usize, parts.first(), 10);
        const kind = parts.next().?;
        const order = &f.orders.items[n];
        const eql = std.mem.eql;
        if (eql(u8, kind, "authz")) {
            if (eql(u8, payload, "{\"status\":\"deactivated\"}")) {
                f.deactivated += 1;
                return .{ .status = 200, .body = "{\"status\":\"deactivated\"}" };
            }
            try testing.expectEqualStrings("", payload);
            // The first reading after the answer finds the check still running.
            var status = order.authorization;
            if (!eql(u8, status, "pending") and !order.polled) {
                order.polled = true;
                status = "processing";
            }
            return .{ .status = 200, .retry_after = 3, .body = try arena.print("{{\"status\":\"{s}\",\"challenges\":[" ++
                "{{\"type\":\"dns-01\",\"url\":\"x\",\"token\":\"x\"}}," ++
                "{{\"type\":\"http-01\",\"url\":\"{s}/challenge/{d}\",\"token\":\"{s}\"}}]}}", .{ status, base, n, order.token }) };
        }
        if (eql(u8, kind, "challenge")) {
            try testing.expectEqualStrings("{}", payload);
            // What the authority does: ask the name on port 80.
            const path = try f.arena.print("{s}{s}", .{ acme.challenge_path, order.token });
            const got = try f.manager.?.answer(f.arena, "GET", order.name, path);
            var digest: [32]u8 = undefined;
            const public = f.account.?.toUncompressedSec1();
            const b64 = std.base64.url_safe_no_pad.Encoder;
            var x: [43]u8 = undefined;
            var y: [43]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(try f.arena.print("{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{s}\",\"y\":\"{s}\"}}", .{
                b64.encode(&x, public[1..33]), b64.encode(&y, public[33..65]),
            }), &digest, .{});
            var thumbprint: [43]u8 = undefined;
            const expected = try f.arena.print("{s}.{s}", .{ order.token, b64.encode(&thumbprint, &digest) });
            const right = got.status == 200 and eql(u8, got.body, expected) and !f.wrong_challenge;
            order.authorization = if (right) "valid" else "invalid";
            if (right) order.status = "ready";
            return .{ .status = 200, .body = "{}" };
        }
        if (eql(u8, kind, "order")) return .{ .status = 200, .body = try f.orderJson(arena, n) };
        if (eql(u8, kind, "finalize")) {
            try testing.expectEqualStrings("ready", order.status);
            const value = try json.parse(f.arena, payload, .strict);
            order.chain = try f.issue(order.name, try f.decode(try string(value, "csr")));
            order.status = "valid";
            return .{ .status = 200, .body = try f.orderJson(arena, n) };
        }
        try testing.expectEqualStrings("cert", kind);
        return .{ .status = 200, .body = try arena.dupe(u8, order.chain) };
    }

    const Element = struct { tag: u8, whole: Bytes, content: Bytes };

    fn element(bytes: *Bytes) !Element {
        const b = bytes.*;
        var at: usize = 2;
        var length: usize = b[1];
        if (length >= 128) {
            const count = length - 128;
            length = 0;
            for (b[2..][0..count]) |x| length = length * 256 + x;
            at += count;
        }
        bytes.* = b[at + length ..];
        return .{ .tag = b[0], .whole = b[0 .. at + length], .content = b[at..][0..length] };
    }

    /// Checks the request's signature and name, and signs a certificate for its key.
    fn issue(f: *Fake, name: Bytes, csr: Bytes) !Bytes {
        var outer: Bytes = csr;
        var content = (try element(&outer)).content;
        const info = try element(&content);
        _ = try element(&content);
        const signature = try element(&content);
        var fields = info.content;
        _ = try element(&fields);
        const subject = try element(&fields);
        const spki = try element(&fields);
        const attributes = try element(&fields);
        const public = spki.content[spki.content.len - 65 ..];
        try (try Ecdsa.Signature.fromDer(signature.content[1..])).verify(info.whole, try .fromSec1(public));
        const wanted = try acme.der(f.arena, 0x82, &.{name});
        try testing.expect(std.mem.find(u8, attributes.content, wanted) != null);
        try testing.expect(std.mem.find(u8, subject.content, name) != null);

        var chain: std.ArrayList(u8) = .empty;
        const extension = try acme.der(f.arena, 0x30, &.{
            acme.oid_subject_alt_name,
            try acme.der(f.arena, 0x04, &.{try acme.der(f.arena, 0x30, &.{wanted})}),
        });
        try acme.pemEncode(f.arena, &chain, "CERTIFICATE", try f.certificate(name, spki.whole, f.now - 60, f.now + 90 * day, extension));
        try acme.pemEncode(f.arena, &chain, "CERTIFICATE", try f.root());
        return chain.items;
    }

    fn time(f: *Fake, seconds: i64) !Bytes {
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const clock = epoch.getDaySeconds();
        const text = try f.arena.print("{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
            year_day.year % 100,      month_day.month.numeric(), month_day.day_index + 1,
            clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
        });
        return acme.der(f.arena, 0x17, &.{text});
    }

    fn distinguished(f: *Fake, common: Bytes) !Bytes {
        return acme.der(f.arena, 0x30, &.{try acme.der(f.arena, 0x31, &.{try acme.der(f.arena, 0x30, &.{
            acme.oid_common_name, try acme.der(f.arena, 0x0c, &.{common}),
        })})});
    }

    fn certificate(f: *Fake, subject: Bytes, spki: Bytes, from: i64, to: i64, extension: Bytes) !Bytes {
        const a = f.arena;
        const algorithm = try acme.der(a, 0x30, &.{acme.oid_ecdsa_sha256});
        f.serial += 1;
        var serial: [4]u8 = undefined;
        std.mem.writeInt(u32, &serial, f.serial, .big);
        // A leading zero would not be DER.
        serial[0] = 1;
        const tbs = try acme.der(a, 0x30, &.{
            "\xa0\x03\x02\x01\x02",
            try acme.der(a, 0x02, &.{&serial}),
            algorithm,
            try f.distinguished("test ca"),
            try acme.der(a, 0x30, &.{ try f.time(from), try f.time(to) }),
            try f.distinguished(subject),
            spki,
            try acme.der(a, 0xa3, &.{try acme.der(a, 0x30, &.{extension})}),
        });
        var buffer: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const signature = try f.ca.sign(tbs, null);
        return acme.der(a, 0x30, &.{ tbs, algorithm, try acme.der(a, 0x03, &.{ "\x00", signature.toDer(&buffer) }) });
    }

    fn root(f: *Fake) !Bytes {
        const public = f.ca.public_key.toUncompressedSec1();
        const spki = try acme.der(f.arena, 0x30, &.{
            try acme.der(f.arena, 0x30, &.{ acme.oid_ec_public_key, acme.oid_p256 }),
            try acme.der(f.arena, 0x03, &.{ "\x00", &public }),
        });
        // basicConstraints, critical: a certificate authority.
        return f.certificate("test ca", spki, f.now - day, f.now + 3650 * day, "\x30\x0f\x06\x03\x55\x1d\x13\x01\x01\xff\x04\x05\x30\x03\x01\x01\xff");
    }
};

const Setup = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    fake: Fake,
    cache: Bytes,
    now: i64,

    fn init(s: *Setup) !void {
        s.arena = .init(testing.allocator);
        s.tmp = testing.tmpDir(.{});
        const a = s.arena.allocator();
        // Certificates are checked against the real clock in the handshake; everything else takes `now`.
        s.now = Io.Timestamp.now(testing.io, .real).toSeconds();
        s.fake = .{ .arena = a, .ca = Ecdsa.KeyPair.generate(testing.io), .now = s.now };
        s.cache = try a.print(".zig-cache/tmp/{s}/.autocert_cache", .{s.tmp.sub_path});
    }

    fn deinit(s: *Setup) void {
        s.tmp.cleanup();
        s.arena.deinit();
    }

    fn manager(s: *Setup, hosts: []const Bytes) !*acme.Manager {
        const m = try acme.Manager.init(testing.allocator, .{
            .io = testing.io,
            .transport = s.fake.transport(),
            .directory_url = base ++ "/directory",
            .cache_dir = s.cache,
            .hosts = hosts,
            .poll_unit_ms = 0,
        }, s.now);
        s.fake.manager = m;
        return m;
    }

    fn file(s: *Setup, name: Bytes) !Bytes {
        const a = s.arena.allocator();
        return Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ s.cache, name }), a, .limited(1 << 20));
    }

    fn put(s: *Setup, name: Bytes, data: Bytes) !void {
        try Io.Dir.cwd().createDirPath(testing.io, s.cache);
        const path = try std.fs.path.join(s.arena.allocator(), &.{ s.cache, name });
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

fn pick(m: *acme.Manager, name: ?Bytes) ?*const tls.CertKeyPair {
    return acme.Manager.select(m, .{ .server_name = name, .accepts = undefined, .schemes = &.{}, .signing_schemes = &.{} });
}

test "certificates are issued for the listed names, kept, and loaded again" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    const hosts: []const Bytes = &.{ "Example.test", "www.example.test", "localhost", "127.0.0.1:443" };
    var first_chain: Bytes = undefined;
    {
        const m = try s.manager(hosts);
        defer m.deinit();
        s.fake.refuse_nonce = 1;
        try testing.expect(pick(m, "example.test") == null);
        const next = try m.tick(s.now);
        try testing.expectEqual(2, s.fake.orders.items.len);
        try testing.expect(pick(m, "EXAMPLE.test.") != null);
        try testing.expect(pick(m, "www.example.test") != null);
        try testing.expect(pick(m, "other.test") == null);
        try testing.expect(pick(m, null) == null);
        try testing.expect(next > s.now and next <= s.now + day);
        first_chain = try s.file("example.test");
        try testing.expectStringStartsWith(first_chain, "-----BEGIN EC PRIVATE KEY-----\n");
        const stat = try Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(s.arena.allocator(), &.{ s.cache, "example.test" }), .{});
        try testing.expectEqual(0o600, @backingInt(stat.permissions) & 0o777);
        _ = try acme.parseKey(s.arena.allocator(), try s.file("acme_account+key"));
        // The tokens are gone.
        const answer = try m.answer(s.arena.allocator(), "GET", "example.test", acme.challenge_path ++ "token_0");
        try testing.expectEqual(404, answer.status);
        try testing.expectError(error.FileNotFound, s.file("token_0+http-01"));
    }
    const account = try s.file("acme_account+key");
    const before = s.fake.requests;
    {
        const m = try s.manager(hosts);
        defer m.deinit();
        try testing.expect(pick(m, "example.test") != null);
        _ = try m.tick(s.now);
        try testing.expectEqual(before, s.fake.requests);
    }
    try testing.expectEqualStrings(account, try s.file("acme_account+key"));
}

test "a certificate is renewed a third of its life or 30 days before its end" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    const m = try s.manager(&.{"example.test"});
    defer m.deinit();
    _ = try m.tick(s.now);
    const old = pick(m, "example.test").?;
    const renew = s.now + 60 * day;
    s.fake.now = renew;
    _ = try m.tick(renew - 10);
    try testing.expectEqual(1, s.fake.orders.items.len);
    _ = try m.tick(renew + 3600);
    try testing.expectEqual(2, s.fake.orders.items.len);
    try testing.expect(pick(m, "example.test").? != old);
}

test "a refusal is not asked again before an hour, or what the server says" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    const m = try s.manager(&.{"example.test"});
    defer m.deinit();

    s.fake.wrong_challenge = true;
    try testing.expectEqual(s.now + 3600, try m.tick(s.now));
    try testing.expectEqual(1, s.fake.deactivated);
    try testing.expect(pick(m, "example.test") == null);
    var requests = s.fake.requests;
    _ = try m.tick(s.now + 3599);
    try testing.expectEqual(requests, s.fake.requests);

    s.fake.wrong_challenge = false;
    s.fake.rate_limited = true;
    try testing.expectEqual(s.now + 3600 + 7200, try m.tick(s.now + 3600));
    requests = s.fake.requests;
    _ = try m.tick(s.now + 3600 + 7199);
    try testing.expectEqual(requests, s.fake.requests);

    s.fake.rate_limited = false;
    _ = try m.tick(s.now + 3600 + 7200);
    try testing.expect(pick(m, "example.test") != null);
}

test "the cache that Go wrote is used as it is" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.put("old.example.test", go_certificate);
    try s.put("acme_account+key", go_account);
    const m = try s.manager(&.{ "old.example.test", "new.example.test" });
    defer m.deinit();
    try testing.expect(pick(m, "old.example.test") != null);
    _ = try m.tick(s.now);
    // Only the name without a certificate is asked for, with the account of before.
    try testing.expectEqual(1, s.fake.orders.items.len);
    try testing.expectEqualStrings(go_account, try s.file("acme_account+key"));
    const a = s.arena.allocator();
    const sec1 = try acme.parseKey(a, go_account);
    const pkcs8 = try acme.parseKey(a, go_account_pkcs8);
    try testing.expectEqual(sec1.secret_key.toBytes(), pkcs8.secret_key.toBytes());
    try testing.expectEqualSlices(u8, &sec1.public_key.toUncompressedSec1(), &s.fake.account.?.toUncompressedSec1());
    // Written again as Go wrote it.
    try testing.expectEqualStrings(go_account, try acme.encodeKey(a, sec1));
}

test "a cached file that is broken, expired or of another name is not used" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.put("other.example.test", go_certificate);
    try s.put("cut.example.test", go_certificate[0 .. go_certificate.len - 200]);
    try s.put("old.example.test", go_certificate);
    // After the end of the certificate, in 2090.
    s.now = 3_800_000_000;
    const m = try s.manager(&.{ "other.example.test", "cut.example.test", "old.example.test" });
    defer m.deinit();
    for ([_]Bytes{ "other.example.test", "cut.example.test", "old.example.test" }) |name| try testing.expect(pick(m, name) == null);
}

test "the plain server answers challenges and sends the rest to HTTPS" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    const m = try s.manager(&.{"example.test"});
    defer m.deinit();
    const a = s.arena.allocator();
    try s.put("shared+http-01", "from another process");
    const Case = struct { method: Bytes, host: Bytes, target: Bytes, status: u16, body: Bytes = "", location: ?Bytes = null };
    for ([_]Case{
        .{ .method = "GET", .host = "example.test", .target = acme.challenge_path ++ "shared", .status = 200, .body = "from another process" },
        .{ .method = "GET", .host = "evil.test", .target = acme.challenge_path ++ "shared", .status = 403 },
        .{ .method = "GET", .host = "example.test", .target = acme.challenge_path ++ "../acme_account+key", .status = 404 },
        .{ .method = "GET", .host = "example.test", .target = acme.challenge_path, .status = 404 },
        .{ .method = "GET", .host = "example.test", .target = "/a?b=1", .status = 302, .location = "https://example.test/a?b=1" },
        .{ .method = "HEAD", .host = "example.test:80", .target = "/", .status = 302, .location = "https://example.test:443/" },
        .{ .method = "GET", .host = "[::1]:80", .target = "/", .status = 302, .location = "https://[::1]:443/" },
        .{ .method = "GET", .host = "[::1]", .target = "/", .status = 302, .location = "https://[::1]/" },
        .{ .method = "POST", .host = "example.test", .target = "/", .status = 400, .body = "Use HTTPS" },
    }) |case| {
        errdefer std.debug.print("{s} {s} {s}\n", .{ case.method, case.host, case.target });
        const got = try m.answer(a, case.method, case.host, case.target);
        try testing.expectEqual(case.status, got.status);
        if (case.body.len > 0) try testing.expectEqualStrings(case.body, got.body);
        if (case.location) |l| try testing.expectEqualStrings(l, got.location.?);
    }
}

/// One connection: a handshake with the manager's choice, then a byte.
const Server = struct {
    listener: Io.net.Server,
    manager: *acme.Manager,

    fn serve(server: *Server) !void {
        const stream = try server.listener.accept(testing.io);
        defer stream.close(testing.io);
        var in: [tls.input_buffer_len]u8 = undefined;
        var out: [tls.output_buffer_len]u8 = undefined;
        var reader = stream.reader(testing.io, &in);
        var writer = stream.writer(testing.io, &out);
        var session = try tls.server(&reader.interface, &writer.interface, .{
            .io = testing.io,
            .gpa = testing.allocator,
            .auth = null,
            .select_certificate = server.manager.selector(),
        });
        defer session.deinit();
        var clear: [256]u8 = undefined;
        var tls_writer = session.writer(&clear);
        try tls_writer.interface.writeAll("!");
        try tls_writer.interface.flush();
    }
};

fn handshake(manager: *acme.Manager, trust: *const tls.config.TrustStore, name: Bytes) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server: Server = .{ .listener = try address.listen(testing.io, .{}), .manager = manager };
    defer server.listener.deinit(testing.io);
    var task = try testing.io.concurrent(Server.serve, .{&server});
    defer task.cancel(testing.io) catch {};
    const stream = try server.listener.socket.address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var in: [tls.input_buffer_len]u8 = undefined;
    var out: [tls.output_buffer_len]u8 = undefined;
    var reader = stream.reader(testing.io, &in);
    var writer = stream.writer(testing.io, &out);
    var session = try tls.client(&reader.interface, &writer.interface, .{ .io = testing.io, .gpa = testing.allocator, .host = name, .root_ca = trust });
    defer session.deinit();
    var clear: [256]u8 = undefined;
    var tls_reader = session.reader(&clear);
    try testing.expectEqual('!', try tls_reader.interface.takeByte());
}

test "a handshake gets the certificate of the name it asks for" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    const m = try s.manager(&.{ "one.example.test", "two.example.test" });
    defer m.deinit();
    _ = try m.tick(s.now);
    var trust: tls.config.TrustStore = try .init();
    defer trust.deinit();
    var pem: std.ArrayList(u8) = .empty;
    try acme.pemEncode(s.arena.allocator(), &pem, "CERTIFICATE", try s.fake.root());
    try trust.addPem(testing.allocator, pem.items);
    try handshake(m, &trust, "one.example.test");
    try handshake(m, &trust, "two.example.test");
    try testing.expect(std.meta.isError(handshake(m, &trust, "three.example.test")));
}

fn startAndStop(gpa: Allocator, s: *Setup) !void {
    const m = try acme.Manager.init(gpa, .{
        .io = testing.io,
        .transport = s.fake.transport(),
        .cache_dir = s.cache,
        .hosts = &.{ "old.example.test", "new.example.test" },
    }, s.now);
    m.deinit();
}

test "Manager.init frees everything when an allocation fails" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.put("old.example.test", go_certificate);
    try testing.checkAllAllocationFailures(testing.allocator, startAndStop, .{&s});
}
