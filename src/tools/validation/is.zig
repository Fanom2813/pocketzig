// Partial port of: ozzo-validation/is/rules.go, govalidator/validator.go and patterns.go
// (only the rules PocketBase uses: Domain, EmailFormat, HexColor, Host, JSON, URL, and IsIP)
// The MIT License (MIT)
//
// Copyright (c) 2014-2020 Alex Saskevich
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
const std = @import("std");
const Bytes = []const u8;
const ascii = std.ascii;
const mem = std.mem;
const Regexp = @import("../regexp/Regexp.zig");
const decode = Regexp.syntax.decode;

pub fn id(input_bytes: Bytes) bool {
    for (input_bytes) |c| if (c != '_' and !ascii.isAlphanumeric(c)) return false;
    return input_bytes.len != 0;
}
pub fn recordId(input_bytes: Bytes) bool {
    for (input_bytes) |c| if (!ascii.isLower(c) and !ascii.isDigit(c)) return false;
    return input_bytes.len != 0;
}
pub fn hexColor(input: Bytes) bool {
    const input_bytes = if (mem.startsWith(u8, input, "#")) input[1..] else input;
    if (input_bytes.len != 3 and input_bytes.len != 6) return false;
    for (input_bytes) |c| if (!ascii.isHex(c)) return false;
    return true;
}
pub fn domain(input_bytes: Bytes) bool {
    if (input_bytes.len > 255) return false;
    const dot = mem.findScalarLast(u8, input_bytes, '.') orelse return false;
    const tld = input_bytes[dot + 1 ..];
    if (mem.startsWith(u8, tld, " xn--")) {
        if (tld.len < 6 or tld.len > 64) return false;
        for (tld[5..]) |c| if (!ascii.isLower(c) and !ascii.isDigit(c)) return false;
    } else {
        if (tld.len == 0 or tld.len > 63) return false;
        for (tld) |c| if (!ascii.isAlphabetic(c)) return false;
    }
    var it = mem.splitScalar(u8, input_bytes[0..dot], '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63 or !ascii.isAlphanumeric(label[0])) return false;
        const last = label[label.len - 1];
        if (label.len > 1 and (last == '-' or ascii.isUpper(last))) return false;
        for (label) |c| if (!ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}
pub fn ip(input_bytes: Bytes) bool {
    if (mem.findScalar(u8, input_bytes, '%') != null) return false;
    const address = std.Io.net.IpAddress.parse(input_bytes, 0) catch return false;
    if (address == .ip4 or mem.find(u8, input_bytes, "::") == null) return true;
    // Go refuses a "::" that stands for no group, std accepts it.
    var groups: usize = 0;
    var it = mem.tokenizeScalar(u8, input_bytes, ':');
    while (it.next()) |group| groups += if (mem.findScalar(u8, group, '.') == null) 1 else 2;
    return groups < 8;
}
pub fn host(input_bytes: Bytes) bool {
    if (ip(input_bytes)) return true;
    const name = if (mem.endsWith(u8, input_bytes, ".")) input_bytes[0 .. input_bytes.len - 1] else input_bytes;
    var it = mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    while (it.next()) |label| {
        count += label.len;
        if (label.len == 0 or label[0] == '-' or label.len > 63) {
            if (label.len != 64 or label[0] == '-' or it.peek() != null or name.len != input_bytes.len or label[63] != '_') return false;
        }
        for (label) |c| if (!ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return count <= 255;
}
fn mailChars(input_bytes: Bytes, extra: Bytes) bool {
    var i: usize = 0;
    while (i < input_bytes.len) {
        const r = decode(input_bytes[i..]);
        const c = r.c;
        if (c < 128) {
            if (!ascii.isAlphanumeric(input_bytes[i]) and mem.findScalar(u8, extra, input_bytes[i]) == null) return false;
        } else if (!(c >= 0xa0 and c <= 0xd7ff or c >= 0xf900 and c <= 0xfdcf or c >= 0xfdf0 and c <= 0xffef)) return false;
        i += r.size;
    }
    return true;
}
fn edge(c: u8, digit: bool) bool {
    return c >= 128 or ascii.isAlphabetic(c) or (digit and ascii.isDigit(c));
}
fn quotedLocal(input_bytes: Bytes) bool {
    var i: usize = 0;
    var folded = false;
    while (i < input_bytes.len) {
        const c = input_bytes[i];
        if (c == '\r') {
            if (folded or input_bytes.len - i < 3 or input_bytes[i + 1] != '\n' or (input_bytes[i + 2] != ' ' and input_bytes[i + 2] != '\t')) return false;
            folded = true;
            i += 3;
            continue;
        }
        if (c != ' ' and c != '\t') folded = false;
        if (c == 0 or c == '\n') return false;
        if (c == '"' or c == '\\') {
            // The second alternative in govalidator starts with a literal '('.
            if (i == 0 or input_bytes[i - 1] != '(') return false;
        }
        const r = decode(input_bytes[i..]);
        if (c >= 128 and !mailChars(input_bytes[i .. i + r.size], "")) return false;
        i += r.size;
    }
    return true;
}
pub fn emailFormat(input: Bytes) bool {
    const input_bytes = if (mem.endsWith(u8, input, ".")) input[0 .. input.len - 1] else input;
    const at = mem.findScalarLast(u8, input_bytes, '@') orelse return false;
    const local = input_bytes[0..at];
    if (local.len == 0) return false;
    if (local[0] == '"') {
        if (local.len < 2 or local[local.len - 1] != '"') return false;
        if (!quotedLocal(local[1 .. local.len - 1])) return false;
    } else {
        var it = mem.splitScalar(u8, local, '.');
        while (it.next()) |atom| if (atom.len == 0 or !mailChars(atom, "!#$%&'*+-/=?^_\x60{|}~")) return false;
    }
    const dns = input_bytes[at + 1 ..];
    const dot = mem.findScalarLast(u8, dns, '.') orelse return false;
    const top = dns[dot + 1 ..];
    if (dot == 0 or top.len == 0) return false;
    return edge(dns[0], true) and edge(dns[dot - 1], true) and edge(top[0], false) and edge(top[top.len - 1], false) and mailChars(dns[0..dot], "-._~") and mailChars(top, "-_~");
}
/// govalidator's IsURL: a length check, what it asks of url.Parse, then its regular expression.
/// Out of memory counts as invalid. Only for callers without an allocator: the others use urlWith.
pub fn url(input: Bytes) bool {
    // The one global allocator left: this signature has none to give.
    return urlWith(std.heap.page_allocator, input) catch false;
}
pub fn urlWith(scratch: mem.Allocator, input: Bytes) mem.Allocator.Error!bool {
    if (input.len <= 3 or input[0] == '.' or runeCount(input) >= 2083) return false;
    if (!urlParses(input)) return false;
    if (plainUrl(input)) return true;
    // Only the rare addresses get here. They compile the expression each time, so that no global keeps it.
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    const expression = try urlRegexp(arena.allocator());
    return expression.isMatch(arena.allocator(), input);
}
fn runeCount(input: Bytes) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (count += 1) i += decode(input[i..]).size;
    return count;
}

/// The usual web address, accepted without the regular expression. Only a subset of what that accepts:
/// two or more names of two or more bytes, a port and a path.
fn plainUrl(input: Bytes) bool {
    var rest = input;
    if (mem.cutPrefix(u8, rest, "https://")) |after| {
        rest = after;
    } else if (mem.cutPrefix(u8, rest, "http://")) |after| rest = after;
    const host_end = mem.findAny(u8, rest, ":/?#") orelse rest.len;
    var names = mem.splitScalar(u8, rest[0..host_end], '.');
    var count: usize = 0;
    while (names.next()) |name| : (count += 1) {
        if (name.len < 2 or mem.find(u8, name, "--") != null) return false;
        for ([_]usize{ 0, 1, name.len - 2, name.len - 1 }) |i| if (!ascii.isAlphanumeric(name[i])) return false;
        for (name) |c| if (!ascii.isAlphanumeric(c) and c != '-') return false;
        if (names.peek() == null) for (name) |c| if (!ascii.isAlphabetic(c)) return false;
    }
    if (count < 2) return false;
    rest = rest[host_end..];
    if (mem.cutPrefix(u8, rest, ":")) |after| {
        var digits: usize = 0;
        while (digits < after.len and ascii.isDigit(after[digits])) digits += 1;
        if (digits == 0 or digits > 5) return false;
        rest = after[digits..];
    }
    if (rest.len == 0) return true;
    return mem.findScalar(u8, "/?#", rest[0]) != null and mem.findAny(u8, rest, " \t\n\x0c\r") == null;
}

/// url.Parse of net/url as far as IsURL looks at it: whether it fails, the host and the path.
fn urlParses(input: Bytes) bool {
    const hash = mem.findScalar(u8, input, '#') orelse input.len;
    if (hash < input.len and !escapesValid(input[hash + 1 ..])) return false;
    var rest = input[0..hash];
    for (rest) |c| if (c < ' ' or c == 127) return false;
    // IsURL puts http:// before "host:port".
    const prefixed = mem.findScalar(u8, input, ':') != null and mem.find(u8, input, "://") == null;
    var scheme: Bytes = "";
    if (prefixed) {
        scheme = "http";
    } else {
        // A path without a dot.
        if (mem.eql(u8, rest, "*")) return false;
        for (rest, 0..) |c, i| {
            if (ascii.isAlphabetic(c)) continue;
            if (i != 0 and (ascii.isDigit(c) or c == '+' or c == '-' or c == '.')) continue;
            if (c != ':') break;
            if (i == 0) return false;
            scheme = rest[0..i];
            rest = rest[i + 1 ..];
            break;
        }
    }
    if (mem.findScalar(u8, rest, '?')) |query| rest = rest[0..query];
    var has_authority = prefixed;
    if (!prefixed) {
        if (!mem.startsWith(u8, rest, "/")) {
            if (scheme.len != 0) return true; // opaque: no host, no path
            const segment = rest[0 .. mem.findScalar(u8, rest, '/') orelse rest.len];
            if (mem.findScalar(u8, segment, ':') != null) return false;
        }
        if (mem.startsWith(u8, rest, "//") and (scheme.len != 0 or !mem.startsWith(u8, rest, "///"))) {
            has_authority = true;
            rest = rest[2..];
        }
    }
    var host_name: Bytes = "";
    if (has_authority) {
        const end = mem.findScalar(u8, rest, '/') orelse rest.len;
        const authority = rest[0..end];
        rest = rest[end..];
        host_name = authority;
        if (mem.findScalarLast(u8, authority, '@')) |at| {
            host_name = authority[at + 1 ..];
            const user = authority[0..at];
            for (user) |c| if (!ascii.isAlphanumeric(c) and mem.findScalar(u8, "-._:~!$&'()*+,;=%@", c) == null) return false;
            if (!escapesValid(user)) return false;
        }
        const web = ascii.eqlIgnoreCase(scheme, "http") or ascii.eqlIgnoreCase(scheme, "https");
        if (!urlHost(host_name, web)) return false;
    }
    if (!escapesValid(rest)) return false;
    if (host_name.len == 0 and rest.len != 0) {
        return mem.findScalar(u8, rest, '.') != null or ascii.findIgnoreCase(rest, "%2e") != null;
    }
    return !mem.startsWith(u8, host_name, ".");
}
fn escapesValid(text: Bytes) bool {
    for (text, 0..) |c, i| {
        if (c == '%' and (text.len - i < 3 or !ascii.isHex(text[i + 1]) or !ascii.isHex(text[i + 2]))) return false;
    }
    return true;
}
fn hostByte(c: u8) bool {
    return c >= 128 or ascii.isAlphanumeric(c) or mem.findScalar(u8, "!\"$&'()*+,-.:;<=>[]_~", c) != null;
}
/// A host may escape only non-ASCII bytes and the percent sign.
fn hostText(text: Bytes) bool {
    if (!escapesValid(text)) return false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%') {
            if (text[i + 1] < '8' and !mem.eql(u8, text[i..][0..3], "%25")) return false;
            i += 2;
        } else if (!hostByte(text[i])) return false;
    }
    return true;
}
fn portValid(text: Bytes) bool {
    if (text.len == 0) return true;
    if (text[0] != ':') return false;
    for (text[1..]) |c| if (!ascii.isDigit(c)) return false;
    return true;
}
/// parseHost of net/url. web: http and https allow one colon only.
fn urlHost(host_port: Bytes, web: bool) bool {
    if (mem.findScalarLast(u8, host_port, '[')) |open| {
        if (open != 0) return false;
        const close = mem.findScalarLast(u8, host_port, ']') orelse return false;
        if (!portValid(host_port[close + 1 ..])) return false;
        const literal = host_port[1..close];
        const zone = mem.find(u8, literal, "%25") orelse literal.len;
        const address = literal[0..zone];
        if (mem.findScalar(u8, address, ':') == null or !ip(address)) return false;
        return zone == literal.len or zoneValid(literal[zone + 3 ..]);
    }
    if (mem.findScalar(u8, host_port, ':')) |first| {
        // There is a last colon, as there is a first one.
        const colon = if (web) first else mem.findScalarLast(u8, host_port, ':').?;
        if (!portValid(host_port[colon..])) return false;
    }
    return hostText(host_port);
}
/// An IPv6 zone, after its %25. It may escape a space and what a host may hold.
fn zoneValid(zone: Bytes) bool {
    if (zone.len == 0 or !escapesValid(zone)) return false;
    var i: usize = 0;
    while (i < zone.len) : (i += 1) {
        if (zone[i] == '%') {
            const byte = std.fmt.parseInt(u8, zone[i + 1 ..][0..2], 16) catch return false;
            if (byte != '%' and byte != ' ' and (byte >= 128 or !hostByte(byte))) return false;
            i += 2;
        } else if (!hostByte(zone[i])) return false;
    }
    return true;
}

/// govalidator's URL expression, put together as in its patterns.go.
const url_pattern = blk: {
    const ip_pattern =
        \\(([0-9a-fA-F]{1,4}:){7,7}[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,7}:|([0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,5}(:[0-9a-fA-F]{1,4}){1,2}|([0-9a-fA-F]{1,4}:){1,4}(:[0-9a-fA-F]{1,4}){1,3}|([0-9a-fA-F]{1,4}:){1,3}(:[0-9a-fA-F]{1,4}){1,4}|([0-9a-fA-F]{1,4}:){1,2}(:[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:((:[0-9a-fA-F]{1,4}){1,6})|:((:[0-9a-fA-F]{1,4}){1,7}|:)|fe80:(:[0-9a-fA-F]{0,4}){0,4}%[0-9a-zA-Z]{1,}|::(ffff(:0{1,4}){0,1}:){0,1}((25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])\.){3,3}(25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])|([0-9a-fA-F]{1,4}:){1,4}:((25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9])\.){3,3}(25[0-5]|(2[0-4]|1{0,1}[0-9]){0,1}[0-9]))
    ;
    const schema =
        \\((ftp|tcp|udp|wss?|https?):\/\/)
    ;
    const username =
        \\(\S+(:\S*)?@)
    ;
    const path =
        \\((\/|\?|#)[^\s]*)
    ;
    const port =
        \\(:(\d{1,5}))
    ;
    const url_ip =
        \\([1-9]\d?|1\d\d|2[01]\d|22[0-3]|24\d|25[0-5])(\.(\d{1,2}|1\d\d|2[0-4]\d|25[0-5])){2}(?:\.([0-9]\d?|1\d\d|2[0-4]\d|25[0-5]))
    ;
    const subdomain =
        \\((www\.)|([a-zA-Z0-9]+([-_\.]?[a-zA-Z0-9])*[a-zA-Z0-9]\.[a-zA-Z0-9]+))
    ;
    const first_name =
        \\(([a-zA-Z0-9]([a-zA-Z0-9-_]+)?[a-zA-Z0-9]([-\.][a-zA-Z0-9]+)*)|(
    ;
    const last_names =
        \\?))?(([a-zA-Z\x{00a1}-\x{ffff}0-9]+-?-?)*[a-zA-Z\x{00a1}-\x{ffff}0-9]+)(?:\.([a-zA-Z\x{00a1}-\x{ffff}]{1,}))?))\.?
    ;
    break :blk "^" ++ schema ++ "?" ++ username ++ "?((" ++ url_ip ++ "|(\\[" ++ ip_pattern ++ "\\])|" ++
        first_name ++ subdomain ++ last_names ++ port ++ "?" ++ path ++ "?$";
};
fn urlRegexp(gpa: mem.Allocator) mem.Allocator.Error!Regexp {
    // The pattern is constant: only memory can fail.
    return Regexp.compile(gpa, url_pattern) catch error.OutOfMemory;
}

pub fn json(allocator: mem.Allocator, input_bytes: Bytes) mem.Allocator.Error!bool {
    return std.json.Scanner.validate(allocator, input_bytes);
}

test "ozzo Domain over 255 bytes" {
    const allocator = std.testing.allocator;
    const long = try allocator.alloc(u8, 256);
    defer allocator.free(long);
    @memset(long, 'a');
    try std.testing.expect(!domain(long));
}

test "govalidator TestIsURL" {
    const cases = [_]struct { Bytes, bool }{
        .{ "", false },
        .{ "http://foo.bar#com", true },
        .{ "http://foobar.com", true },
        .{ "https://foobar.com", true },
        .{ "foobar.com", true },
        .{ "http://foobar.coffee/", true },
        .{ "http://foobar.中文网/", true },
        .{ "http://foobar.org/", true },
        .{ "http://foobar.ORG", true },
        .{ "http://foobar.org:8080/", true },
        .{ "ftp://foobar.ru/", true },
        .{ "ftp.foo.bar", true },
        .{ "http://user:pass@www.foobar.com/", true },
        .{ "http://user:pass@www.foobar.com/path/file", true },
        .{ "http://127.0.0.1/", true },
        .{ "http://duckduckgo.com/?q=%2F", true },
        .{ "http://localhost:3000/", true },
        .{ "http://foobar.com/?foo=bar#baz=qux", true },
        .{ "http://foobar.com?foo=bar", true },
        .{ "http://www.xn--froschgrn-x9a.net/", true },
        .{ "http://foobar.com/a-", true },
        .{ "http://foobar.پاکستان/", true },
        .{ "http://foobar.c_o_m", false },
        .{ "http://_foobar.com", false },
        .{ "http://foo_bar.com", true },
        .{ "http://user:pass@foo_bar_bar.bar_foo.com", true },
        .{ "", false },
        .{ "xyz://foobar.com", false },
        .{ ".com", false },
        .{ "rtmp://foobar.com", false },
        .{ "http://localhost:3000/", true },
        .{ "http://foobar.com#baz=qux", true },
        .{ "http://foobar.com/t$-_.+!*\\'(),", true },
        .{ "http://www.foobar.com/~foobar", true },
        .{ "http://www.-foobar.com/", false },
        .{ "http://www.foo---bar.com/", false },
        .{ "http://r6---snnvoxuioq6.googlevideo.com", true },
        .{ "mailto:someone@example.com", true },
        .{ "irc://irc.server.org/channel", false },
        .{ "irc://#channel@network", true },
        .{ "/abs/test/dir", false },
        .{ "./rel/test/dir", false },
        .{ "http://foo^bar.org", false },
        .{ "http://foo&*bar.org", false },
        .{ "http://foo&bar.org", false },
        .{ "http://foo bar.org", false },
        .{ "http://foo.bar.org", true },
        .{ "http://www.foo.bar.org", true },
        .{ "http://www.foo.co.uk", true },
        .{ "foo", false },
        .{ "http://.foo.com", false },
        .{ "http://,foo.com", false },
        .{ ",foo.com", false },
        .{ "http://myservice.:9093/", true },
        .{ "https://pbs.twimg.com/profile_images/560826135676588032/j8fWrmYY_normal.jpeg", true },
        .{ "http://prometheus-alertmanager.service.q:9093", true },
        .{ "aio1_alertmanager_container-63376c45:9093", true },
        .{ "https://www.logn-123-123.url.with.sigle.letter.d:12345/url/path/foo?bar=zzz#user", true },
        .{ "http://me.example.com", true },
        .{ "http://www.me.example.com", true },
        .{ "https://farm6.static.flickr.com", true },
        .{ "https://zh.wikipedia.org/wiki/Wikipedia:%E9%A6%96%E9%A1%B5", true },
        .{ "google", false },
        .{ "http://hyphenated-host-name.example.co.in", true },
        .{ "http://cant-end-with-hyphen-.example.com", false },
        .{ "http://-cant-start-with-hyphen.example.com", false },
        .{ "http://www.domain-can-have-dashes.com", true },
        .{ "http://m.abcd.com/test.html", true },
        .{ "http://m.abcd.com/a/b/c/d/test.html?args=a&b=c", true },
        .{ "http://[::1]:9093", true },
        .{ "http://[::1]:909388", false },
        .{ "1200::AB00:1234::2552:7777:1313", false },
        .{ "http://[2001:db8:a0b:12f0::1]/index.html", true },
        .{ "http://[1200:0000:AB00:1234:0000:2552:7777:1313]", true },
        .{ "http://user:pass@[::1]:9093/a/b/c/?a=v#abc", true },
        .{ "https://127.0.0.1/a/b/c?a=v&c=11d", true },
        .{ "https://foo_bar.example.com", true },
        .{ "http://foo_bar.example.com", true },
        .{ "http://foo_bar_fizz_buzz.example.com", true },
        .{ "http://_cant_start_with_underescore", false },
        .{ "http://cant_end_with_underescore_", false },
        .{ "foo_bar.example.com", true },
        .{ "foo_bar_fizz_buzz.example.com", true },
        .{ "http://hello_world.example.com", true },
        .{ "foo_bar-fizz-buzz:1313", true },
        .{ "foo_bar-fizz-buzz:13:13", false },
        .{ "foo_bar-fizz-buzz://1313", false },
    };
    for (cases) |case| try std.testing.expect(url(case[0]) == case[1]);
}

test "govalidator TestIsEmail" {
    const cases = [_]struct { Bytes, bool }{
        .{ "", false },
        .{ "foo@bar.com", true },
        .{ "x@x.x", true },
        .{ "foo@bar.com.au", true },
        .{ "foo+bar@bar.com", true },
        .{ "foo@bar.coffee", true },
        .{ "foo@bar.coffee..coffee", false },
        .{ "foo@bar.bar.coffee", true },
        .{ "foo@bar.中文网", true },
        .{ "invalidemail@", false },
        .{ "invalid.com", false },
        .{ "@invalid.com", false },
        .{ "test|123@m端ller.com", true },
        .{ "hans@m端ller.com", true },
        .{ "hans.m端ller@test.com", true },
        .{ "NathAn.daVIeS@DomaIn.cOM", true },
        .{ "NATHAN.DAVIES@DOMAIN.CO.UK", true },
    };
    for (cases) |case| try std.testing.expect(emailFormat(case[0]) == case[1]);
}

test "govalidator TestIsHexcolor" {
    const cases = [_]struct { Bytes, bool }{
        .{ "", false },
        .{ "#ff", false },
        .{ "fff0", false },
        .{ "#ff12FG", false },
        .{ "CCccCC", true },
        .{ "fff", true },
        .{ "#f00", true },
    };
    for (cases) |case| try std.testing.expect(hexColor(case[0]) == case[1]);
}

test "govalidator TestIsHost" {
    const cases = [_]struct { Bytes, bool }{
        .{ "localhost", true },
        .{ "localhost.localdomain", true },
        .{ "2001:db8:0000:1:1:1:1:1", true },
        .{ "::1", true },
        .{ "play.golang.org", true },
        .{ "localhost.localdomain.intern:65535", false },
        .{ "-[::1]", false },
        .{ "-localhost", false },
        .{ ".localhost", false },
    };
    for (cases) |case| try std.testing.expect(host(case[0]) == case[1]);
}

test "govalidator TestIsIP" {
    const cases = [_]struct { Bytes, bool }{
        .{ "", false },
        .{ "127.0.0.1", true },
        .{ "0.0.0.0", true },
        .{ "255.255.255.255", true },
        .{ "1.2.3.4", true },
        .{ "::1", true },
        .{ "2001:db8:0000:1:1:1:1:1", true },
        .{ "300.0.0.0", false },
        .{ "", false },
        .{ "127.0.0.1", true },
        .{ "0.0.0.0", true },
        .{ "255.255.255.255", true },
        .{ "1.2.3.4", true },
        .{ "::1", false },
        .{ "2001:db8:0000:1:1:1:1:1", false },
        .{ "300.0.0.0", false },
        .{ "", false },
        .{ "127.0.0.1", false },
        .{ "0.0.0.0", false },
        .{ "255.255.255.255", false },
        .{ "1.2.3.4", false },
        .{ "::1", true },
        .{ "2001:db8:0000:1:1:1:1:1", true },
        .{ "300.0.0.0", false },
    };
    for (cases, 0..) |case, index| {
        const valid = ip(case[0]) and switch (index / 8) {
            1 => mem.findScalar(u8, case[0], ':') == null,
            2 => mem.findScalar(u8, case[0], ':') != null,
            else => true,
        };
        try std.testing.expect(valid == case[1]);
    }
}

test "plain addresses are a subset of the URL expression" {
    var expression = try urlRegexp(std.testing.allocator);
    defer expression.deinit();
    const alphabet = "aaaabbcc019--__..::/?# %@";
    var random: std.Random.DefaultPrng = .init(1);
    var buffer: [24]u8 = undefined;
    var accepted: usize = 0;
    for (0..200_000) |round| {
        const scheme: Bytes = if (round % 2 == 0) "http://" else "";
        const size = scheme.len + 3 + random.random().uintLessThan(usize, 14);
        @memcpy(buffer[0..scheme.len], scheme);
        for (buffer[scheme.len..size]) |*c| c.* = alphabet[random.random().uintLessThan(usize, alphabet.len)];
        if (!plainUrl(buffer[0..size])) continue;
        accepted += 1;
        try std.testing.expect(try expression.isMatch(std.testing.allocator, buffer[0..size]));
    }
    try std.testing.expect(accepted > 100);
}

test "what url.Parse refuses" {
    for ([_]Bytes{ "http://a.com/%zz", "http://a.com#%1", "http://a%41.com", "http://a:1:2", "http://[::1", "http://x[::1]", "http://[127.0.0.1]", "http://[1:2:3:4::5:6:7:8]", "a.com\x01" }) |input| {
        try std.testing.expect(!url(input));
    }
    for ([_]Bytes{ "http://[fe80::1%25en0]:80/", "irc://#channel@network", "http://a.com/?%zz" }) |input| {
        try std.testing.expect(url(input));
    }
}

test "govalidator TestIsDNSName" {
    const cases = [_]struct { Bytes, bool }{
        .{ "localhost", true },
        .{ "a.bc", true },
        .{ "a.b.", true },
        .{ "a.b..", false },
        .{ "localhost.local", true },
        .{ "localhost.localdomain.intern", true },
        .{ "l.local.intern", true },
        .{ "ru.link.n.svpncloud.com", true },
        .{ "-localhost", false },
        .{ "localhost.-localdomain", false },
        .{ "localhost.localdomain.-int", false },
        .{ "_localhost", true },
        .{ "localhost._localdomain", true },
        .{ "localhost.localdomain._int", true },
        .{ "l\u{d6}calhost", false },
        .{ "localhost.l\u{d6}caldomain", false },
        .{ "localhost.localdomain.\u{fc}ntern", false },
        .{ "__", true },
        .{ "localhost/", false },
        // Addresses are no DNS names, but they are hosts.
        .{ "127.0.0.1", true },
        .{ "[::1]", false },
        .{ "50.50.50.50", true },
        .{ "localhost.localdomain.intern:65535", false },
        .{ "\u{6f22}\u{5b57}\u{6c49}\u{5b57}", false },
        .{ "www.jubfvq1v3p38i51622y0dvmdk1mymowjyeu26gbtw9andgynj1gg8z3msb1kl5z6906k846pj3sulm4kiyk82ln5teqj9nsht59opr0cs5ssltx78lfyvml19lfq1wp4usbl0o36cmiykch1vywbttcus1p9yu0669h8fj4ll7a6bmop505908s1m83q2ec2qr9nbvql2589adma3xsq2o38os2z3dmfh2tth4is4ixyfasasasefqwe4t2ub2fz1rme.de", false },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], host(case[0]));
}

test "govalidator TestIsJSON" {
    const cases = [_]struct { Bytes, bool }{
        .{ "", false },
        .{ "145", true },
        .{ "asdf", false },
        .{ "123:f00", false },
        .{ "{\"Name\":\"Alice\",\"Body\":\"Hello\",\"Time\":1294706395881547000}", true },
        .{ "{}", true },
        .{ "{\"Key\":{\"Key\":{\"Key\":123}}}", true },
        .{ "[]", true },
        .{ "null", true },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], try json(std.testing.allocator, case[0]));
}

test "quoted mailboxes" {
    try std.testing.expect(emailFormat("\"John Doe\"@example.com"));
    try std.testing.expect(emailFormat("\"a@b\"@example.com"));
    try std.testing.expect(emailFormat("\"John\r\n Doe\"@example.com"));
    try std.testing.expect(!emailFormat("\"not closed@example.com"));
    try std.testing.expect(!emailFormat("John Doe <john@example.com>"));
}

test "url and json free all they take when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: mem.Allocator) !void {
            try std.testing.expect(try urlWith(gpa, "http://127.0.0.1:8090/a"));
            try std.testing.expect(try json(gpa, "[[[{\"a\":[1]}]]]"));
        }
    }.run, .{});
}
