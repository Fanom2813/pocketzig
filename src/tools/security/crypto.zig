// Ported from: tools/security/crypto.go
const std = @import("std");
const sha = std.crypto.hash.sha2;
const mac = std.crypto.auth.hmac.sha2;
const fast = @import("sha256.zig");
const Bytes = []const u8;

pub fn equal(left: Bytes, right: Bytes) bool {
    if (left.len != right.len) return false;
    var diff: u8 = 0;
    for (left, right) |x, y| diff |= x ^ y;
    return std.crypto.timing_safe.eql([1]u8, .{diff}, .{0});
}
pub fn s256Challenge(code: Bytes) [43]u8 {
    var hash: [32]u8 = undefined;
    fast.Sha256.hash(code, &hash, .{});
    var out: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &hash);
    return out;
}
pub fn md5(msg: Bytes) [32]u8 {
    var out: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(msg, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}
pub fn sha256(msg: Bytes) [64]u8 {
    var out: [32]u8 = undefined;
    fast.Sha256.hash(msg, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}
pub fn sha512(msg: Bytes) [128]u8 {
    var out: [64]u8 = undefined;
    sha.Sha512.hash(msg, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}
pub fn hs256(msg: Bytes, key: Bytes) [64]u8 {
    var out: [32]u8 = undefined;
    fast.HmacSha256.create(&out, msg, key);
    return std.fmt.bytesToHex(out, .lower);
}
pub fn hs512(msg: Bytes, key: Bytes) [128]u8 {
    var out: [64]u8 = undefined;
    mac.HmacSha512.create(&out, msg, key);
    return std.fmt.bytesToHex(out, .lower);
}
test "S256Challenge" {
    try std.testing.expectEqualStrings("47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU", &s256Challenge(""));
    try std.testing.expectEqualStrings("pmWkWSBCL51Bfkhn79xPuKBKHz__H6B-mY6G9_eieuM", &s256Challenge("123"));
}
test "MD5" {
    try std.testing.expectEqualStrings("d41d8cd98f00b204e9800998ecf8427e", &md5(""));
    try std.testing.expectEqualStrings("202cb962ac59075b964b07152d234b70", &md5("123"));
}
test "SHA256" {
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &sha256(""));
    try std.testing.expectEqualStrings("a665a45920422f9d417e4867efdc4fb8a04a1f3fff1fa07e998e86f7f7a27ae3", &sha256("123"));
}
test "SHA512" {
    try std.testing.expectEqualStrings("cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e", &sha512(""));
    try std.testing.expectEqualStrings("3c9909afec25354d551dae21590bb26e38d53f2173b8d3dc3eee4c047e7ab1c1eb8b85103e3be7ba613b31bb5c9c36214dc9f14a42fd7a2fdb84856bca5c44c2", &sha512("123"));
}
test "HS256" {
    try std.testing.expectEqualStrings("9fb4e4a12d50728683a222b4fc466a69ee977332cfcdd6b9ebb44c7121dbd99f", &hs256(" ", "test"));
    try std.testing.expectEqualStrings("d792417a504716e22805d940125ec12e68e8cb18fc84674703bd96c59f1e1228", &hs256(" ", "test2"));
    try std.testing.expectEqualStrings("f151ea24bda91a18e89b8bb5793ef324b2a02133cce15a28a719acbd2e58a986", &hs256("hello", "test"));
    try std.testing.expectEqualStrings("16436e8dcbf3d7b5b0455573b27e6372699beb5bfe94e6a2a371b14b4ae068f4", &hs256("hello", "test2"));
}
test "HS512" {
    try std.testing.expectEqualStrings("eb3bdb0352c95c38880c1f645fc7e1d1332644f938f50de0d73876e42d6f302e599bb526531ba79940e8b314369aaef3675322d8d851f9fc6ea9ed121286d196", &hs512(" ", "test"));
    try std.testing.expectEqualStrings("8b69e84e9252af78ae8b1c4bed3c9f737f69a3df33064cfbefe76b36d19d1827285e543cdf066cdc8bd556cc0cd0e212d52e9c12a50cd16046181ff127f4cf7f", &hs512(" ", "test2"));
    try std.testing.expectEqualStrings("44f280e11103e295c26cd61dd1cdd8178b531b860466867c13b1c37a26b6389f8af110efbe0bb0717b9d9c87f6fe1c97b3b1690936578890e5669abf279fe7fd", &hs512("hello", "test"));
    try std.testing.expectEqualStrings("d7f10b1b66941b20817689b973ca9dfc971090e28cfb8becbddd6824569b323eca6a0cdf2c387aa41e15040007dca5a011dd4e4bb61cfd5011aa7354d866f6ef", &hs512("hello", "test2"));
}
test "Equal" {
    try std.testing.expect(equal("", "") == true);
    try std.testing.expect(equal("abc", "abd") == false);
    try std.testing.expect(equal("abc", "abc") == true);
}
