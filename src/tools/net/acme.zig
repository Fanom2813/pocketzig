// Partial port of: golang.org/x/crypto/acme/autocert as far as apis/serve.go uses it (missing: tls-alpn-01, RSA
// certificates for clients without ECDSA, certificates on demand for names that are not listed)
//! Certificates from an ACME server (RFC 8555), for a fixed list of host names, answered with http-01, kept in the
//! directory that Go's autocert uses and in its format, so an installation keeps its certificates and its account.
//!
//! Differences from autocert: certificates are fetched by `run` before and not during a handshake, because the
//! handshake's choice (`select`) must not wait; and only http-01 is spoken, so port 80 has to reach the server.
const std = @import("std");
const tls = @import("tls");
const json = @import("../json.zig");
const http_client = @import("http_client.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const base64 = std.base64.url_safe_no_pad.Encoder;

const log = std.log.scoped(.acme);

pub const lets_encrypt = "https://acme-v02.api.letsencrypt.org/directory";
pub const challenge_path = "/.well-known/acme-challenge/";
/// autocert's names in the cache.
const account_file = "acme_account+key";
const legacy_account_file = "acme_account.key";
const token_suffix = "+http-01";
/// Go retries a failed renewal within the hour.
const retry_after_failure = 3600;
const max_file = 1 << 20;
const max_polls = 60;

// What is sent to the server and what comes back.

pub const Request = struct {
    method: Bytes,
    url: Bytes,
    /// A JWS for a POST, else empty.
    body: Bytes = "",
};

pub const Reply = struct {
    status: u16,
    body: Bytes = "",
    location: ?Bytes = null,
    nonce: ?Bytes = null,
    /// Seconds.
    retry_after: ?u32 = null,
};

/// How requests travel: `overHttp`, or the server of a test. The reply lives in `arena`.
pub const Transport = struct {
    context: *anyopaque,
    send: *const fn (context: *anyopaque, arena: Allocator, request: Request) anyerror!Reply,

    pub fn overHttp(client: *http_client.Client) Transport {
        return .{ .context = client, .send = sendHttp };
    }

    fn sendHttp(context: *anyopaque, arena: Allocator, request: Request) anyerror!Reply {
        // As made by `overHttp`.
        const client: *http_client.Client = @ptrCast(@alignCast(context));
        const response = try client.send(arena, .{
            .method = request.method,
            .url = request.url,
            .headers = if (request.body.len > 0) &.{.{ .name = "Content-Type", .value = "application/jose+json" }} else &.{},
            .body = if (request.body.len > 0) .{ .bytes = request.body } else .none,
            // A redirect would carry a signed request elsewhere.
            .max_redirects = 0,
        });
        defer response.close();
        var reply: Reply = .{ .status = response.status };
        if (response.header("Location")) |v| reply.location = try arena.dupe(u8, v);
        if (response.header("Replay-Nonce")) |v| reply.nonce = try arena.dupe(u8, v);
        // The other form, a date, counts as not said.
        if (response.header("Retry-After")) |v| reply.retry_after = std.fmt.parseInt(u32, v, 10) catch null;
        reply.body = try response.readAll(arena, max_file);
        return reply;
    }
};

// PEM and DER.

pub fn pemEncode(arena: Allocator, out: *std.ArrayList(u8), label: Bytes, data: Bytes) !void {
    const Standard = std.base64.standard.Encoder;
    const text = Standard.encode(try arena.alloc(u8, Standard.calcSize(data.len)), data);
    try out.print(arena, "-----BEGIN {s}-----\n", .{label});
    var at: usize = 0;
    while (at < text.len) : (at += 64) try out.print(arena, "{s}\n", .{text[at..@min(at + 64, text.len)]});
    try out.print(arena, "-----END {s}-----\n", .{label});
}

pub const Block = struct { label: Bytes, der: Bytes, rest: Bytes };

pub fn pemNext(arena: Allocator, text: Bytes) !?Block {
    const begin = "-----BEGIN ";
    const start = std.mem.find(u8, text, begin) orelse return null;
    const after = text[start + begin.len ..];
    const label_end = std.mem.find(u8, after, "-----") orelse return error.InvalidPem;
    const label = after[0..label_end];
    const body = after[label_end + 5 ..];
    const end = std.mem.find(u8, body, "-----END ") orelse return error.InvalidPem;
    const close = std.mem.findPos(u8, body, end + 9, "-----") orelse return error.InvalidPem;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const data = try arena.alloc(u8, decoder.calcSizeUpperBound(end));
    const n = decoder.decode(data, body[0..end]) catch return error.InvalidPem;
    return .{ .label = label, .der = data[0..n], .rest = body[close + 5 ..] };
}

/// One DER element of `tag` around the parts.
pub fn der(arena: Allocator, tag: u8, parts: []const Bytes) !Bytes {
    var length: usize = 0;
    for (parts) |p| length += p.len;
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, tag);
    if (length < 128) {
        // Below 128.
        try out.append(arena, @intCast(length));
    } else {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, length, .big);
        const skip = @clz(length) / 8;
        // One to eight bytes.
        try out.append(arena, 0x80 | @as(u8, @intCast(8 - skip)));
        try out.appendSlice(arena, bytes[skip..]);
    }
    for (parts) |p| try out.appendSlice(arena, p);
    return out.items;
}

pub const oid_ec_public_key = "\x06\x07\x2a\x86\x48\xce\x3d\x02\x01";
pub const oid_p256 = "\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07";
pub const oid_ecdsa_sha256 = "\x06\x08\x2a\x86\x48\xce\x3d\x04\x03\x02";
pub const oid_common_name = "\x06\x03\x55\x04\x03";
const oid_extension_request = "\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x09\x0e";
pub const oid_subject_alt_name = "\x06\x03\x55\x1d\x11";

/// "EC PRIVATE KEY" (SEC 1), as Go's x509.MarshalECPrivateKey writes it.
pub fn encodeKey(arena: Allocator, pair: Ecdsa.KeyPair) !Bytes {
    const secret = pair.secret_key.toBytes();
    const public = pair.public_key.toUncompressedSec1();
    const key = try der(arena, 0x30, &.{
        "\x02\x01\x01",
        try der(arena, 0x04, &.{&secret}),
        try der(arena, 0xa0, &.{oid_p256}),
        try der(arena, 0xa1, &.{try der(arena, 0x03, &.{ "\x00", &public })}),
    });
    var out: std.ArrayList(u8) = .empty;
    try pemEncode(arena, &out, "EC PRIVATE KEY", key);
    return out.items;
}

/// The key of a SEC 1 or PKCS #8 block, which hold the 32 secret bytes after the version as an OCTET STRING.
pub fn parseKey(arena: Allocator, text: Bytes) !Ecdsa.KeyPair {
    const block = try pemNext(arena, text) orelse return error.InvalidKey;
    if (!std.mem.endsWith(u8, block.label, "PRIVATE KEY")) return error.InvalidKey;
    const marker = "\x02\x01\x01\x04\x20";
    const at = std.mem.find(u8, block.der, marker) orelse return error.UnsupportedKey;
    const from = at + marker.len;
    if (block.der.len < from + 32) return error.InvalidKey;
    const secret = try Ecdsa.SecretKey.fromBytes(block.der[from..][0..32].*);
    return .fromSecretKey(secret);
}

/// A certificate request for one name, signed with `pair`.
pub fn certificateRequest(arena: Allocator, pair: Ecdsa.KeyPair, name: Bytes) !Bytes {
    const public = pair.public_key.toUncompressedSec1();
    const subject = try der(arena, 0x30, &.{try der(arena, 0x31, &.{try der(arena, 0x30, &.{ oid_common_name, try der(arena, 0x0c, &.{name}) })})});
    const spki = try der(arena, 0x30, &.{
        try der(arena, 0x30, &.{ oid_ec_public_key, oid_p256 }),
        try der(arena, 0x03, &.{ "\x00", &public }),
    });
    const names = try der(arena, 0x30, &.{try der(arena, 0x82, &.{name})});
    const extensions = try der(arena, 0x30, &.{try der(arena, 0x30, &.{ oid_subject_alt_name, try der(arena, 0x04, &.{names}) })});
    const attributes = try der(arena, 0xa0, &.{try der(arena, 0x30, &.{ oid_extension_request, try der(arena, 0x31, &.{extensions}) })});
    const info = try der(arena, 0x30, &.{ "\x02\x01\x00", subject, spki, attributes });
    const signature = try pair.sign(info, null);
    var buffer: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    return der(arena, 0x30, &.{
        info,
        try der(arena, 0x30, &.{oid_ecdsa_sha256}),
        try der(arena, 0x03, &.{ "\x00", signature.toDer(&buffer) }),
    });
}

// JSON Web Signatures.

fn encode(arena: Allocator, bytes: Bytes) !Bytes {
    return base64.encode(try arena.alloc(u8, base64.calcSize(bytes.len)), bytes);
}

/// The members of the key in the order in which its thumbprint is made.
fn jwk(arena: Allocator, pair: Ecdsa.KeyPair) !Bytes {
    const public = pair.public_key.toUncompressedSec1();
    return arena.print("{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{s}\",\"y\":\"{s}\"}}", .{
        try encode(arena, public[1..33]), try encode(arena, public[33..65]),
    });
}

/// What the server must find at the path of a token (RFC 8555 8.1).
pub fn keyAuthorization(arena: Allocator, pair: Ecdsa.KeyPair, token: Bytes) !Bytes {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(try jwk(arena, pair), &digest, .{});
    return arena.print("{s}.{s}", .{ token, try encode(arena, &digest) });
}

fn jws(arena: Allocator, pair: Ecdsa.KeyPair, kid: ?Bytes, nonce: Bytes, url: Bytes, payload: Bytes) !Bytes {
    var header: std.Io.Writer.Allocating = .init(arena);
    const w = &header.writer;
    try w.writeAll("{\"alg\":\"ES256\",");
    if (kid) |id| {
        try w.writeAll("\"kid\":");
        try json.writeString(w, id);
    } else try w.print("\"jwk\":{s}", .{try jwk(arena, pair)});
    try w.writeAll(",\"nonce\":");
    try json.writeString(w, nonce);
    try w.writeAll(",\"url\":");
    try json.writeString(w, url);
    try w.writeByte('}');
    const protected = try encode(arena, header.written());
    const body = try encode(arena, payload);
    const signature = try pair.sign(try arena.print("{s}.{s}", .{ protected, body }), null);
    const bytes = signature.toBytes();
    return arena.print("{{\"protected\":\"{s}\",\"payload\":\"{s}\",\"signature\":\"{s}\"}}", .{
        protected, body, try encode(arena, &bytes),
    });
}

// The client of one issuance. Everything is in its arena.

const Directory = struct { nonce: Bytes, account: Bytes, order: Bytes };

const Session = struct {
    arena: Allocator,
    manager: *Manager,
    directory: Directory = undefined,
    key: Ecdsa.KeyPair,
    /// The account's URL.
    kid: ?Bytes = null,
    nonce: ?Bytes = null,

    fn send(s: *Session, request: Request) !Reply {
        const reply = try s.manager.options.transport.send(s.manager.options.transport.context, s.arena, request);
        if (reply.nonce) |n| s.nonce = n;
        return reply;
    }

    fn member(s: *Session, object: json.Value, name: Bytes) !Bytes {
        _ = s;
        const value = object.get(name) orelse return error.AcmeProtocol;
        return if (value == .string) value.string else error.AcmeProtocol;
    }

    fn parse(s: *Session, reply: Reply) !json.Value {
        return json.parse(s.arena, reply.body, .strict) catch error.AcmeProtocol;
    }

    /// A signed POST. An empty payload reads (POST-as-GET). A nonce that the server refuses is replaced.
    fn post(s: *Session, url: Bytes, payload: Bytes) !Reply {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (s.nonce == null) {
                _ = try s.send(.{ .method = "HEAD", .url = s.directory.nonce });
            }
            const nonce = s.nonce orelse return error.AcmeProtocol;
            s.nonce = null;
            const body = try jws(s.arena, s.key, s.kid, nonce, url, payload);
            const reply = try s.send(.{ .method = "POST", .url = url, .body = body });
            if (reply.status < 300) return reply;

            const problem = json.parse(s.arena, reply.body, .strict) catch json.Value.null;
            const kind = if (problem.get("type")) |v| if (v == .string) v.string else "" else "";
            const detail = if (problem.get("detail")) |v| if (v == .string) v.string else "" else "";
            if (std.mem.eql(u8, kind, "urn:ietf:params:acme:error:badNonce") and tries < 3) continue;
            log.warn("{s} answered {d}: {s} {s}", .{ url, reply.status, kind, detail });
            if (reply.status == 429 or std.mem.eql(u8, kind, "urn:ietf:params:acme:error:rateLimited")) {
                s.manager.hold_seconds = reply.retry_after orelse retry_after_failure;
                return error.RateLimited;
            }
            return error.AcmeRefused;
        }
    }

    fn start(s: *Session) !void {
        const reply = try s.send(.{ .method = "GET", .url = s.manager.options.directory_url });
        if (reply.status != 200) return error.AcmeRefused;
        const value = try s.parse(reply);
        s.directory = .{
            .nonce = try s.member(value, "newNonce"),
            .account = try s.member(value, "newAccount"),
            .order = try s.member(value, "newOrder"),
        };
        // A new account, or the one that the key already has.
        const account = try s.post(s.directory.account, "{\"termsOfServiceAgreed\":true}");
        s.kid = account.location orelse return error.AcmeProtocol;
    }

    /// Reads `url` until its status is none of `waiting`.
    fn poll(s: *Session, url: Bytes, waiting: []const Bytes) !json.Value {
        for (0..max_polls) |_| {
            const reply = try s.post(url, "");
            const value = try s.parse(reply);
            const status = try s.member(value, "status");
            for (waiting) |w| {
                if (std.mem.eql(u8, status, w)) break;
            } else return value;
            const seconds = @min(reply.retry_after orelse 1, 10);
            try s.manager.options.io.sleep(.fromMilliseconds(@as(i64, seconds) * s.manager.options.poll_unit_ms), .awake);
        }
        return error.AcmeTimeout;
    }

    /// Proves that the name of the authorization at `url` leads here.
    fn authorize(s: *Session, url: Bytes) !void {
        const authorization = try s.parse(try s.post(url, ""));
        const status = try s.member(authorization, "status");
        if (std.mem.eql(u8, status, "valid")) return;
        if (!std.mem.eql(u8, status, "pending")) return error.AuthorizationFailed;
        const challenges = authorization.get("challenges") orelse return error.AcmeProtocol;
        if (challenges != .array) return error.AcmeProtocol;
        for (challenges.array) |challenge| {
            if (!std.mem.eql(u8, try s.member(challenge, "type"), "http-01")) continue;
            const token = try s.member(challenge, "token");
            // It becomes a file name.
            if (!isToken(token)) return error.AcmeProtocol;
            try s.manager.putToken(s.arena, token, try keyAuthorization(s.arena, s.key, token));
            defer s.manager.removeToken(s.arena, token);
            _ = try s.post(try s.member(challenge, "url"), "{}");
            const result = try s.poll(url, &.{ "pending", "processing" });
            if (!std.mem.eql(u8, try s.member(result, "status"), "valid")) return error.AuthorizationFailed;
            return;
        }
        return error.NoChallenge;
    }

    /// The chain in PEM for `name` and the key of the request `csr`.
    fn issue(s: *Session, name: Bytes, csr: Bytes) !Bytes {
        var payload: std.Io.Writer.Allocating = .init(s.arena);
        try payload.writer.writeAll("{\"identifiers\":[{\"type\":\"dns\",\"value\":");
        try json.writeString(&payload.writer, name);
        try payload.writer.writeAll("}]}");
        const created = try s.post(s.directory.order, payload.written());
        const order_url = created.location orelse return error.AcmeProtocol;
        var order = try s.parse(created);

        const authorizations = order.get("authorizations") orelse return error.AcmeProtocol;
        if (authorizations != .array) return error.AcmeProtocol;
        for (authorizations.array) |url| {
            if (url != .string) return error.AcmeProtocol;
            s.authorize(url.string) catch |err| {
                s.deactivate(authorizations.array);
                return err;
            };
        }

        order = try s.poll(order_url, &.{"pending"});
        if (std.mem.eql(u8, try s.member(order, "status"), "ready")) {
            const finalize = try s.arena.print("{{\"csr\":\"{s}\"}}", .{try encode(s.arena, csr)});
            _ = try s.post(try s.member(order, "finalize"), finalize);
            order = try s.poll(order_url, &.{ "ready", "processing" });
        }
        if (!std.mem.eql(u8, try s.member(order, "status"), "valid")) return error.OrderFailed;
        const chain = try s.post(try s.member(order, "certificate"), "");
        return chain.body;
    }

    /// Pending authorizations count against the limits of the server.
    fn deactivate(s: *Session, urls: []const json.Value) void {
        for (urls) |url| if (url == .string) {
            _ = s.post(url.string, "{\"status\":\"deactivated\"}") catch |err| {
                // A stop is for the caller to see.
                if (err == error.Canceled) return s.manager.options.io.recancel();
            };
        };
    }
};

fn isToken(token: Bytes) bool {
    if (token.len == 0 or token.len > 200) return false;
    for (token) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

// The manager.

/// A certificate in use.
pub const Certificate = struct {
    pair: tls.CertKeyPair,
    /// Seconds since 1970.
    not_before: i64,
    not_after: i64,
    renew_at: i64,

    fn destroy(c: *Certificate, gpa: Allocator) void {
        c.pair.deinit(gpa);
        gpa.destroy(c);
    }
};

const Host = struct {
    name: Bytes,
    current: std.atomic.Value(?*Certificate) = .init(null),
    /// The one before, which a handshake may still hold.
    retired: ?*Certificate = null,
    next_attempt: i64 = 0,
};

pub const Manager = struct {
    pub const Options = struct {
        io: Io,
        transport: Transport,
        directory_url: Bytes = lets_encrypt,
        /// `<data dir>/.autocert_cache`.
        cache_dir: Bytes,
        /// The names that certificates are asked for, and no others (autocert.HostWhitelist).
        hosts: []const Bytes,
        /// What one second of the server's "Retry-After" lasts. Zero in tests.
        poll_unit_ms: i64 = 1000,
    };

    gpa: Allocator,
    options: Options,
    arena: std.heap.ArenaAllocator,
    hosts: []Host,
    /// Guards `tokens`.
    mutex: Io.Mutex = .init,
    /// Token to key authorization, of the challenges that wait for the server. Both in `gpa`.
    tokens: std.StringHashMapUnmanaged(Bytes) = .empty,
    /// Set by a refusal for too many requests: nothing is asked for so long.
    hold_seconds: u32 = 0,
    held_until: i64 = 0,

    /// Loads what the cache already holds. `deinit` it. The strings of `options` must outlive it.
    pub fn init(gpa: Allocator, options: Options, now: i64) !*Manager {
        const m = try gpa.create(Manager);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .options = options, .arena = .init(gpa), .hosts = &.{} };
        errdefer m.arena.deinit();
        const a = m.arena.allocator();
        var hosts: std.ArrayList(Host) = .empty;
        for (options.hosts) |raw| {
            const name = try std.ascii.allocLowerString(a, std.mem.trimEnd(u8, raw, "."));
            // Names without a dot and addresses get no certificate.
            if (std.mem.findScalar(u8, name, '.') == null or std.mem.findAny(u8, name, "/\\:") != null) continue;
            try hosts.append(a, .{ .name = name });
        }
        m.hosts = hosts.items;
        errdefer for (m.hosts) |*h| if (h.current.load(.acquire)) |c| c.destroy(gpa);
        for (m.hosts) |*h| m.load(h, now) catch |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory => return err,
            else => log.warn("the cached certificate of {s} is not used: {t}", .{ h.name, err }),
        };
        return m;
    }

    /// When no handshake runs any more.
    pub fn deinit(m: *Manager) void {
        const gpa = m.gpa;
        for (m.hosts) |*h| {
            if (h.current.load(.acquire)) |c| c.destroy(gpa);
            if (h.retired) |c| c.destroy(gpa);
        }
        var entries = m.tokens.iterator();
        while (entries.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        m.tokens.deinit(gpa);
        m.arena.deinit();
        gpa.destroy(m);
    }

    fn find(m: *Manager, name: Bytes) ?*Host {
        const trimmed = std.mem.trimEnd(u8, name, ".");
        for (m.hosts) |*h| if (std.ascii.eqlIgnoreCase(h.name, trimmed)) return h;
        return null;
    }

    /// The certificate of a handshake, for `tls.config.SelectCertificate`. Never waits.
    pub fn select(context: ?*anyopaque, hello: tls.config.SelectCertificate.Hello) ?*const tls.CertKeyPair {
        // As made by `selector`.
        const m: *Manager = @ptrCast(@alignCast(context.?));
        const host = m.find(hello.server_name orelse return null) orelse return null;
        const current = host.current.load(.acquire) orelse return null;
        return &current.pair;
    }

    pub fn selector(m: *Manager) tls.config.SelectCertificate {
        return .{ .context = m, .callback = select };
    }

    // The cache.

    fn path(m: *Manager, arena: Allocator, name: Bytes) !Bytes {
        return std.fs.path.join(arena, &.{ m.options.cache_dir, name });
    }

    fn read(m: *Manager, arena: Allocator, name: Bytes) !Bytes {
        return Io.Dir.cwd().readFileAlloc(m.options.io, try m.path(arena, name), arena, .limited(max_file));
    }

    /// As DirCache.Put: a file that only the owner reads, written aside and renamed into place.
    fn write(m: *Manager, arena: Allocator, name: Bytes, data: Bytes) !void {
        const io = m.options.io;
        try Io.Dir.cwd().createDirPath(io, m.options.cache_dir);
        var dir = try Io.Dir.cwd().openDir(io, m.options.cache_dir, .{});
        defer dir.close(io);
        var random: [8]u8 = undefined;
        io.random(&random);
        const temporary = try arena.print("{s}.{x}", .{ name, &random });
        try dir.writeFile(io, .{ .sub_path = temporary, .data = data, .flags = .{ .permissions = .fromMode(0o600) } });
        errdefer dir.deleteFile(io, temporary) catch {};
        try dir.rename(temporary, dir, name, io);
    }

    fn accountKey(m: *Manager, arena: Allocator) !Ecdsa.KeyPair {
        for ([_]Bytes{ account_file, legacy_account_file }) |name| {
            const text = m.read(arena, name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return parseKey(arena, text);
        }
        const pair = Ecdsa.KeyPair.generate(m.options.io);
        try m.write(arena, account_file, try encodeKey(arena, pair));
        return pair;
    }

    /// The file of a certificate: the key, then the chain, each in PEM.
    fn load(m: *Manager, host: *Host, now: i64) !void {
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const text = try m.read(arena.allocator(), host.name);
        m.publish(host, try m.certificate(host.name, text, now));
    }

    /// Checked as autocert's validCert: in its time, for this name, and with its key.
    fn certificate(m: *Manager, name: Bytes, text: Bytes, now: i64) !*Certificate {
        const result = try m.gpa.create(Certificate);
        errdefer m.gpa.destroy(result);
        // The key block is skipped as a certificate, and the certificates as a key.
        const split = std.mem.find(u8, text, "-----BEGIN CERTIFICATE-----") orelse return error.InvalidCertificate;
        result.pair = try tls.CertKeyPair.fromSlice(m.gpa, text[split..], text[0..split]);
        errdefer result.pair.deinit(m.gpa);
        // The TLS library has read it, so it is well formed, which std's parser assumes.
        const parsed = try (std.crypto.Certificate{ .buffer = result.pair.chain[0], .index = 0 }).parse();
        result.not_before = std.math.cast(i64, parsed.validity.not_before) orelse return error.InvalidCertificate;
        result.not_after = std.math.cast(i64, parsed.validity.not_after) orelse return error.InvalidCertificate;
        if (now < result.not_before) return error.CertificateNotYetValid;
        if (now > result.not_after) return error.CertificateExpired;
        try parsed.verifyHostName(name);
        result.renew_at = m.renewAt(result.not_before, result.not_after);
        return result;
    }

    /// A third of the lifetime before the end, at most 30 days, and up to an hour later at random.
    fn renewAt(m: *Manager, not_before: i64, not_after: i64) i64 {
        const threshold = @min(@divTrunc(not_after - not_before, 3), 30 * 24 * 3600);
        const most = @max(1, @min(@divTrunc(threshold, 10), 3600));
        var random: [8]u8 = undefined;
        m.options.io.random(&random);
        // Below `most`, at most an hour.
        const jitter: i64 = @intCast(std.mem.readInt(u64, &random, .little) % @as(u64, @intCast(most)));
        return not_after - (threshold - jitter);
    }

    fn publish(m: *Manager, host: *Host, next: *Certificate) void {
        const old = host.current.swap(next, .acq_rel);
        // Renewals are weeks apart and a handshake takes seconds: the one before the last has no user.
        if (host.retired) |c| c.destroy(m.gpa);
        host.retired = old;
    }

    // Issuing.

    fn obtain(m: *Manager, host: *Host, now: i64) !void {
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var session: Session = .{ .arena = a, .manager = m, .key = try m.accountKey(a) };
        try session.start();
        const pair = Ecdsa.KeyPair.generate(m.options.io);
        const chain = try session.issue(host.name, try certificateRequest(a, pair, host.name));

        var file: std.ArrayList(u8) = .empty;
        try file.appendSlice(a, try encodeKey(a, pair));
        var rest = chain;
        while (try pemNext(a, rest)) |block| : (rest = block.rest) {
            if (std.mem.eql(u8, block.label, "CERTIFICATE")) try pemEncode(a, &file, "CERTIFICATE", block.der);
        }
        // Checked before it replaces what is there.
        const made = try m.certificate(host.name, file.items, now);
        errdefer made.destroy(m.gpa);
        try m.write(a, host.name, file.items);
        m.publish(host, made);
    }

    /// Fetches what is missing or due at `now`. Gives the time of the next call.
    pub fn tick(m: *Manager, now: i64) Io.Cancelable!i64 {
        var next: i64 = now + 24 * 3600;
        for (m.hosts) |*host| {
            const current = host.current.load(.acquire);
            const due = if (current) |c| c.renew_at else 0;
            if (now >= @max(due, host.next_attempt, m.held_until)) {
                m.hold_seconds = 0;
                m.obtain(host, now) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    log.warn("no certificate for {s}: {t}", .{ host.name, err });
                    host.next_attempt = now + retry_after_failure;
                    if (err == error.RateLimited) m.held_until = now + @max(m.hold_seconds, retry_after_failure);
                };
            }
            const after = if (host.current.load(.acquire)) |c| c.renew_at else 0;
            next = @min(next, @max(after, host.next_attempt, m.held_until, now + 1));
        }
        return next;
    }

    /// Keeps the certificates until canceled.
    pub fn run(m: *Manager) Io.Cancelable!void {
        const io = m.options.io;
        while (true) {
            const now = Io.Timestamp.now(io, .real).toSeconds();
            const next = try m.tick(now);
            try io.sleep(.fromSeconds(next - now), .real);
        }
    }

    // http-01.

    fn putToken(m: *Manager, arena: Allocator, token: Bytes, value: Bytes) !void {
        {
            m.mutex.lockUncancelable(m.options.io);
            defer m.mutex.unlock(m.options.io);
            try m.tokens.ensureUnusedCapacity(m.gpa, 1);
            const key = try m.gpa.dupe(u8, token);
            errdefer m.gpa.free(key);
            const owned = try m.gpa.dupe(u8, value);
            const entry = m.tokens.getOrPutAssumeCapacity(key);
            if (entry.found_existing) {
                m.gpa.free(key);
                m.gpa.free(entry.value_ptr.*);
            }
            entry.value_ptr.* = owned;
        }
        // For another process on the same directory that answers for this one. As in Go, this one serves without it.
        m.write(arena, try arena.print("{s}" ++ token_suffix, .{token}), value) catch |err| switch (err) {
            error.Canceled => {
                m.removeToken(arena, token);
                return error.Canceled;
            },
            else => log.warn("the challenge token is not in the cache: {t}", .{err}),
        };
    }

    fn removeToken(m: *Manager, arena: Allocator, token: Bytes) void {
        {
            m.mutex.lockUncancelable(m.options.io);
            defer m.mutex.unlock(m.options.io);
            if (m.tokens.fetchRemove(token)) |entry| {
                m.gpa.free(entry.key);
                m.gpa.free(entry.value);
            }
        }
        const name = arena.print("{s}" ++ token_suffix, .{token}) catch return;
        const full = m.path(arena, name) catch return;
        Io.Dir.cwd().deleteFile(m.options.io, full) catch |err| {
            if (err == error.Canceled) m.options.io.recancel();
        };
    }

    fn tokenValue(m: *Manager, arena: Allocator, token: Bytes) !?Bytes {
        {
            m.mutex.lockUncancelable(m.options.io);
            defer m.mutex.unlock(m.options.io);
            if (m.tokens.get(token)) |value| return try arena.dupe(u8, value);
        }
        const value = m.read(arena, try arena.print("{s}" ++ token_suffix, .{token})) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return value;
    }

    pub const Answer = struct { status: u16, body: Bytes = "", location: ?Bytes = null };

    /// The answer of the plain HTTP server, as autocert's HTTPHandler(nil): the challenges, and every other GET
    /// and HEAD sent to HTTPS. `host` is the Host header, `target` the path with its query.
    pub fn answer(m: *Manager, arena: Allocator, method: Bytes, host: Bytes, target: Bytes) !Answer {
        const path_end = std.mem.findScalar(u8, target, '?') orelse target.len;
        const requested = target[0..path_end];
        if (std.mem.startsWith(u8, requested, challenge_path)) {
            if (m.find(host) == null) return .{ .status = 403, .body = "acme/autocert: host not configured in HostWhitelist" };
            const token = requested[challenge_path.len..];
            if (isToken(token)) {
                if (try m.tokenValue(arena, token)) |value| return .{ .status = 200, .body = value };
            }
            return .{ .status = 404, .body = "acme/autocert: certificate cache miss" };
        }
        if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
            return .{ .status = 400, .body = "Use HTTPS" };
        }
        // Go's stripPort: a port becomes 443, a host without one stays.
        const colon = std.mem.findScalarLast(u8, host, ':');
        const has_port = if (colon) |i| std.mem.findScalar(u8, host[i..], ']') == null and
            (std.mem.findScalar(u8, host, ':') == i or host[0] == '[') else false;
        const name = if (has_port) try arena.print("{s}:443", .{host[0..colon.?]}) else host; // has_port says so
        return .{ .status = 302, .location = try arena.print("https://{s}{s}", .{ name, target }) };
    }
};

fn keepToken(gpa: Allocator, cache_dir: Bytes) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try Manager.init(gpa, .{ .io = std.testing.io, .transport = undefined, .cache_dir = cache_dir, .hosts = &.{"a.test"} }, 0);
    defer m.deinit();
    try m.putToken(arena.allocator(), "token", "first");
    try m.putToken(arena.allocator(), "token", "second");
    try std.testing.expectEqualStrings("second", (try m.tokenValue(arena.allocator(), "token")).?);
}

test "a challenge token is freed when an allocation fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, keepToken, .{dir});
}

test {
    _ = @import("acme_test.zig");
}
