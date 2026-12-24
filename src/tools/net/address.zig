// Ported from: apis/record_auth_with_oauth2.go (the address check of safeHTTPClient)
//! Which addresses a request to a URL that a stranger chose may connect to.
const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

/// False for what Go refuses (loopback, unspecified, private, link-local, multicast), IPv4 written as IPv6
/// included. Stricter than Go: also 0.0.0.0/8, 100.64.0.0/10 (carrier NAT and VPNs), 240.0.0.0/4, and IPv6
/// addresses that carry such an IPv4 address (compatible, NAT64, 6to4).
pub fn isPublic(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |a| public4(a.bytes),
        .ip6 => |a| public6(a.bytes),
    };
}

fn public4(a: [4]u8) bool {
    return switch (a[0]) {
        0, 10, 127 => false,
        100 => a[1] < 64 or a[1] > 127,
        169 => a[1] != 254,
        172 => a[1] < 16 or a[1] > 31,
        192 => a[1] != 168,
        // Multicast, reserved and broadcast.
        224...255 => false,
        else => true,
    };
}

fn public6(a: [16]u8) bool {
    const zeros: [10]u8 = @splat(0);
    if (std.mem.startsWith(u8, &a, &zeros)) {
        // IPv4-mapped is judged as the IPv4 address it is. The rest of ::/80 has ::, ::1 and the compatible ones.
        return a[10] == 0xff and a[11] == 0xff and public4(a[12..16].*);
    }
    // NAT64 (64:ff9b::/96 and the local 64:ff9b:1::/48) and 6to4 (2002::/16) lead to the IPv4 address inside.
    if (std.mem.startsWith(u8, &a, &.{ 0, 0x64, 0xff, 0x9b })) return std.mem.allEqual(u8, a[4..12], 0) and public4(a[12..16].*);
    if (a[0] == 0x20 and a[1] == 0x02) return public4(a[2..6].*);
    // fc00::/7 private, fe80::/10 link-local, fec0::/10 site-local, ff00::/8 multicast.
    return !(a[0] & 0xfe == 0xfc or (a[0] == 0xfe and a[1] & 0x80 != 0) or a[0] == 0xff);
}

test isPublic {
    for ([_][]const u8{
        "127.0.0.1",        "127.255.255.254",  "0.0.0.0",          "0.1.2.3",          "10.0.0.1",
        "172.16.0.1",       "172.31.255.255",   "192.168.1.1",      "169.254.169.254",  "100.64.0.1",
        "100.100.100.200",  "224.0.0.1",        "239.1.1.1",        "255.255.255.255",  "240.0.0.1",
        "::",               "::1",              "::ffff:127.0.0.1", "::ffff:10.0.0.1",  "::ffff:169.254.169.254",
        "::127.0.0.1",      "fc00::1",          "fd12:3456::1",     "fe80::1",          "fec0::1",
        "ff02::1",          "ff05::2",          "64:ff9b::7f00:1",  "64:ff9b:1::a00:1", "2002:7f00:1::",
        "2002:c0a8:101::1",
    }) |text| {
        std.testing.expect(!isPublic(try IpAddress.parse(text, 80))) catch |err| {
            std.debug.print("passed: {s}\n", .{text});
            return err;
        };
    }
    for ([_][]const u8{
        "1.1.1.1",        "8.8.8.8", "100.63.255.255", "100.128.0.1",          "172.15.0.1",      "172.32.0.1",      "192.167.0.1",
        "223.255.255.255", "2606:4700::1111", "2001:4860:4860::8888", "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1",
    }) |text| {
        std.testing.expect(isPublic(try IpAddress.parse(text, 80))) catch |err| {
            std.debug.print("refused: {s}\n", .{text});
            return err;
        };
    }
}
