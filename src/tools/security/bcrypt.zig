// Ported from: core/field_password.go (bcrypt operations)
// Run on a worker. Hash creation rejects long passwords, verification truncates like Go.
const std = @import("std");
const worker = @import("../worker.zig");
const alphabet = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".*;
const enc = std.base64.Base64Encoder.init(alphabet, null);
const dec = std.base64.Base64Decoder.init(alphabet, null);

fn derive(password: []const u8, salt: [16]u8, cost: u6) [60]u8 {
    var out: [60]u8 = undefined;
    out[0..7].* = .{ '$', '2', 'a', '$', '0' + cost / 10, '0' + cost % 10, '$' };
    _ = enc.encode(out[7..29], &salt);
    const raw = std.crypto.pwhash.bcrypt.bcrypt(password, &salt, .{ .rounds_log = cost, .silently_truncate_password = true });
    _ = enc.encode(out[29..], &raw);
    return out;
}
pub fn hash(io: std.Io, password: []const u8, cost: u6) ![60]u8 {
    var job = try worker.io(io).concurrent(hashWorker, .{ io, password, cost });
    return job.await(io);
}
pub fn verify(io: std.Io, password: []const u8, stored: []const u8) !bool {
    var job = try worker.io(io).concurrent(verifyWorker, .{ password, stored });
    return job.await(io);
}
fn hashWorker(io: std.Io, password: []const u8, cost: u6) ![60]u8 {
    if (password.len > 72) return error.PasswordTooLong;
    if (cost > 31) return error.InvalidCost;
    var salt: [16]u8 = undefined;
    try io.randomSecure(&salt);
    return derive(password, salt, if (cost < 4) 10 else cost);
}
fn verifyWorker(password: []const u8, stored: []const u8) bool {
    if (stored.len != 60 or !std.mem.startsWith(u8, stored, "$2") or
        std.mem.findScalar(u8, "aby", stored[2]) == null or stored[3] != '$' or stored[6] != '$') return false;
    if (!std.ascii.isDigit(stored[4]) or !std.ascii.isDigit(stored[5])) return false;
    const cost = std.fmt.parseInt(u6, stored[4..6], 10) catch return false;
    if (cost < 4 or cost > 31) return false;
    var salt: [16]u8 = undefined;
    dec.decode(&salt, stored[7..29]) catch return false;
    const result = derive(password, salt, cost);
    return std.crypto.timing_safe.eql([53]u8, result[7..].*, stored[7..60].*);
}
test "Go bcrypt boundary" {
    const pass: [73]u8 = @splat('p');
    try std.testing.expectError(error.PasswordTooLong, hash(std.testing.io, &pass, 4));
    const digest = try hash(std.testing.io, pass[0..72], 4);
    try std.testing.expect(try verify(std.testing.io, &pass, &digest));
    try std.testing.expect(!try verify(std.testing.io, "wrong", &digest));
}

test "Go x/crypto/bcrypt vectors" {
    try std.testing.expect(try verify(std.testing.io, "allmine", "$2a$10$XajjQvNhvvRt5GSeFk1xFeyqRrsxkhBkUiQeg0dt.wU1qD4aFDcga"));
    try std.testing.expect(try verify(std.testing.io, "012345678901234567890123456789012345678901234567890123456", "$2a$10$XajjQvNhvvRt5GSeFk1xFe5l47dONXg781AmZtd869sO8zfsHuw7C"));
}

test "fixed cost 8 and 72 byte truncation" {
    const io = std.testing.io;
    try std.testing.expect(try verify(io, "The devil himself", "$2a$08$WUQKyBCaKpziCwUXHiMVvu40dYVjkTxtWJlftl0PpjY2BxWSvFIEe"));
    var bytes: [73]u8 = @splat('a');
    const digest = try hash(io, bytes[0..72], 4);
    try std.testing.expectEqualStrings("$2a$04$", digest[0..7]);
    bytes[72] = 'b';
    try std.testing.expect(try verify(io, &bytes, &digest));
    bytes[71] = 'b';
    try std.testing.expect(!try verify(io, &bytes, &digest));
}
