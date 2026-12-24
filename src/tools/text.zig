// Ported from: unicode/tables.go, unicode/utf8/utf8.go, strings/strings.go
// Copyright 2013 The Go Authors. All rights reserved.
// Copyright 2009 The Go Authors.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//    * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//    * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//    * Neither the name of Google LLC nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
const std = @import("std");
const Bytes = []const u8;
pub const decode = @import("regexp/syntax.zig").decode;
const tables = @import("regexp/tables.zig");
const upper_ranges = [_]struct { u32, u32, ?i32 }{
    .{ 0x0061, 0x007A, -32 },
    .{ 0x00B5, 0x00B5, 743 },
    .{ 0x00E0, 0x00F6, -32 },
    .{ 0x00F8, 0x00FE, -32 },
    .{ 0x00FF, 0x00FF, 121 },
    .{ 0x0100, 0x012F, null },
    .{ 0x0131, 0x0131, -232 },
    .{ 0x0132, 0x0137, null },
    .{ 0x0139, 0x0148, null },
    .{ 0x014A, 0x0177, null },
    .{ 0x0179, 0x017E, null },
    .{ 0x017F, 0x017F, -300 },
    .{ 0x0180, 0x0180, 195 },
    .{ 0x0182, 0x0185, null },
    .{ 0x0187, 0x0188, null },
    .{ 0x018B, 0x018C, null },
    .{ 0x0191, 0x0192, null },
    .{ 0x0195, 0x0195, 97 },
    .{ 0x0198, 0x0199, null },
    .{ 0x019A, 0x019A, 163 },
    .{ 0x019B, 0x019B, 42561 },
    .{ 0x019E, 0x019E, 130 },
    .{ 0x01A0, 0x01A5, null },
    .{ 0x01A7, 0x01A8, null },
    .{ 0x01AC, 0x01AD, null },
    .{ 0x01AF, 0x01B0, null },
    .{ 0x01B3, 0x01B6, null },
    .{ 0x01B8, 0x01B9, null },
    .{ 0x01BC, 0x01BD, null },
    .{ 0x01BF, 0x01BF, 56 },
    .{ 0x01C5, 0x01C5, -1 },
    .{ 0x01C6, 0x01C6, -2 },
    .{ 0x01C8, 0x01C8, -1 },
    .{ 0x01C9, 0x01C9, -2 },
    .{ 0x01CB, 0x01CB, -1 },
    .{ 0x01CC, 0x01CC, -2 },
    .{ 0x01CD, 0x01DC, null },
    .{ 0x01DD, 0x01DD, -79 },
    .{ 0x01DE, 0x01EF, null },
    .{ 0x01F2, 0x01F2, -1 },
    .{ 0x01F3, 0x01F3, -2 },
    .{ 0x01F4, 0x01F5, null },
    .{ 0x01F8, 0x021F, null },
    .{ 0x0222, 0x0233, null },
    .{ 0x023B, 0x023C, null },
    .{ 0x023F, 0x0240, 10815 },
    .{ 0x0241, 0x0242, null },
    .{ 0x0246, 0x024F, null },
    .{ 0x0250, 0x0250, 10783 },
    .{ 0x0251, 0x0251, 10780 },
    .{ 0x0252, 0x0252, 10782 },
    .{ 0x0253, 0x0253, -210 },
    .{ 0x0254, 0x0254, -206 },
    .{ 0x0256, 0x0257, -205 },
    .{ 0x0259, 0x0259, -202 },
    .{ 0x025B, 0x025B, -203 },
    .{ 0x025C, 0x025C, 42319 },
    .{ 0x0260, 0x0260, -205 },
    .{ 0x0261, 0x0261, 42315 },
    .{ 0x0263, 0x0263, -207 },
    .{ 0x0264, 0x0264, 42343 },
    .{ 0x0265, 0x0265, 42280 },
    .{ 0x0266, 0x0266, 42308 },
    .{ 0x0268, 0x0268, -209 },
    .{ 0x0269, 0x0269, -211 },
    .{ 0x026A, 0x026A, 42308 },
    .{ 0x026B, 0x026B, 10743 },
    .{ 0x026C, 0x026C, 42305 },
    .{ 0x026F, 0x026F, -211 },
    .{ 0x0271, 0x0271, 10749 },
    .{ 0x0272, 0x0272, -213 },
    .{ 0x0275, 0x0275, -214 },
    .{ 0x027D, 0x027D, 10727 },
    .{ 0x0280, 0x0280, -218 },
    .{ 0x0282, 0x0282, 42307 },
    .{ 0x0283, 0x0283, -218 },
    .{ 0x0287, 0x0287, 42282 },
    .{ 0x0288, 0x0288, -218 },
    .{ 0x0289, 0x0289, -69 },
    .{ 0x028A, 0x028B, -217 },
    .{ 0x028C, 0x028C, -71 },
    .{ 0x0292, 0x0292, -219 },
    .{ 0x029D, 0x029D, 42261 },
    .{ 0x029E, 0x029E, 42258 },
    .{ 0x0345, 0x0345, 84 },
    .{ 0x0370, 0x0373, null },
    .{ 0x0376, 0x0377, null },
    .{ 0x037B, 0x037D, 130 },
    .{ 0x03AC, 0x03AC, -38 },
    .{ 0x03AD, 0x03AF, -37 },
    .{ 0x03B1, 0x03C1, -32 },
    .{ 0x03C2, 0x03C2, -31 },
    .{ 0x03C3, 0x03CB, -32 },
    .{ 0x03CC, 0x03CC, -64 },
    .{ 0x03CD, 0x03CE, -63 },
    .{ 0x03D0, 0x03D0, -62 },
    .{ 0x03D1, 0x03D1, -57 },
    .{ 0x03D5, 0x03D5, -47 },
    .{ 0x03D6, 0x03D6, -54 },
    .{ 0x03D7, 0x03D7, -8 },
    .{ 0x03D8, 0x03EF, null },
    .{ 0x03F0, 0x03F0, -86 },
    .{ 0x03F1, 0x03F1, -80 },
    .{ 0x03F2, 0x03F2, 7 },
    .{ 0x03F3, 0x03F3, -116 },
    .{ 0x03F5, 0x03F5, -96 },
    .{ 0x03F7, 0x03F8, null },
    .{ 0x03FA, 0x03FB, null },
    .{ 0x0430, 0x044F, -32 },
    .{ 0x0450, 0x045F, -80 },
    .{ 0x0460, 0x0481, null },
    .{ 0x048A, 0x04BF, null },
    .{ 0x04C1, 0x04CE, null },
    .{ 0x04CF, 0x04CF, -15 },
    .{ 0x04D0, 0x052F, null },
    .{ 0x0561, 0x0586, -48 },
    .{ 0x10D0, 0x10FA, 3008 },
    .{ 0x10FD, 0x10FF, 3008 },
    .{ 0x13F8, 0x13FD, -8 },
    .{ 0x1C80, 0x1C80, -6254 },
    .{ 0x1C81, 0x1C81, -6253 },
    .{ 0x1C82, 0x1C82, -6244 },
    .{ 0x1C83, 0x1C84, -6242 },
    .{ 0x1C85, 0x1C85, -6243 },
    .{ 0x1C86, 0x1C86, -6236 },
    .{ 0x1C87, 0x1C87, -6181 },
    .{ 0x1C88, 0x1C88, 35266 },
    .{ 0x1C89, 0x1C8A, null },
    .{ 0x1D79, 0x1D79, 35332 },
    .{ 0x1D7D, 0x1D7D, 3814 },
    .{ 0x1D8E, 0x1D8E, 35384 },
    .{ 0x1E00, 0x1E95, null },
    .{ 0x1E9B, 0x1E9B, -59 },
    .{ 0x1EA0, 0x1EFF, null },
    .{ 0x1F00, 0x1F07, 8 },
    .{ 0x1F10, 0x1F15, 8 },
    .{ 0x1F20, 0x1F27, 8 },
    .{ 0x1F30, 0x1F37, 8 },
    .{ 0x1F40, 0x1F45, 8 },
    .{ 0x1F51, 0x1F51, 8 },
    .{ 0x1F53, 0x1F53, 8 },
    .{ 0x1F55, 0x1F55, 8 },
    .{ 0x1F57, 0x1F57, 8 },
    .{ 0x1F60, 0x1F67, 8 },
    .{ 0x1F70, 0x1F71, 74 },
    .{ 0x1F72, 0x1F75, 86 },
    .{ 0x1F76, 0x1F77, 100 },
    .{ 0x1F78, 0x1F79, 128 },
    .{ 0x1F7A, 0x1F7B, 112 },
    .{ 0x1F7C, 0x1F7D, 126 },
    .{ 0x1F80, 0x1F87, 8 },
    .{ 0x1F90, 0x1F97, 8 },
    .{ 0x1FA0, 0x1FA7, 8 },
    .{ 0x1FB0, 0x1FB1, 8 },
    .{ 0x1FB3, 0x1FB3, 9 },
    .{ 0x1FBE, 0x1FBE, -7205 },
    .{ 0x1FC3, 0x1FC3, 9 },
    .{ 0x1FD0, 0x1FD1, 8 },
    .{ 0x1FE0, 0x1FE1, 8 },
    .{ 0x1FE5, 0x1FE5, 7 },
    .{ 0x1FF3, 0x1FF3, 9 },
    .{ 0x214E, 0x214E, -28 },
    .{ 0x2170, 0x217F, -16 },
    .{ 0x2183, 0x2184, null },
    .{ 0x24D0, 0x24E9, -26 },
    .{ 0x2C30, 0x2C5F, -48 },
    .{ 0x2C60, 0x2C61, null },
    .{ 0x2C65, 0x2C65, -10795 },
    .{ 0x2C66, 0x2C66, -10792 },
    .{ 0x2C67, 0x2C6C, null },
    .{ 0x2C72, 0x2C73, null },
    .{ 0x2C75, 0x2C76, null },
    .{ 0x2C80, 0x2CE3, null },
    .{ 0x2CEB, 0x2CEE, null },
    .{ 0x2CF2, 0x2CF3, null },
    .{ 0x2D00, 0x2D25, -7264 },
    .{ 0x2D27, 0x2D27, -7264 },
    .{ 0x2D2D, 0x2D2D, -7264 },
    .{ 0xA640, 0xA66D, null },
    .{ 0xA680, 0xA69B, null },
    .{ 0xA722, 0xA72F, null },
    .{ 0xA732, 0xA76F, null },
    .{ 0xA779, 0xA77C, null },
    .{ 0xA77E, 0xA787, null },
    .{ 0xA78B, 0xA78C, null },
    .{ 0xA790, 0xA793, null },
    .{ 0xA794, 0xA794, 48 },
    .{ 0xA796, 0xA7A9, null },
    .{ 0xA7B4, 0xA7C3, null },
    .{ 0xA7C7, 0xA7CA, null },
    .{ 0xA7CC, 0xA7DB, null },
    .{ 0xA7F5, 0xA7F6, null },
    .{ 0xAB53, 0xAB53, -928 },
    .{ 0xAB70, 0xABBF, -38864 },
    .{ 0xFF41, 0xFF5A, -32 },
    .{ 0x10428, 0x1044F, -40 },
    .{ 0x104D8, 0x104FB, -40 },
    .{ 0x10597, 0x105A1, -39 },
    .{ 0x105A3, 0x105B1, -39 },
    .{ 0x105B3, 0x105B9, -39 },
    .{ 0x105BB, 0x105BC, -39 },
    .{ 0x10CC0, 0x10CF2, -64 },
    .{ 0x10D70, 0x10D85, -32 },
    .{ 0x118C0, 0x118DF, -32 },
    .{ 0x16E60, 0x16E7F, -32 },
    .{ 0x16EBB, 0x16ED3, -27 },
    .{ 0x1E922, 0x1E943, -34 },
};

pub fn upper(code: u32) u32 {
    if (code < 128) return std.ascii.toUpper(@intCast(code));
    var ranges: []const @TypeOf(upper_ranges[0]) = &upper_ranges;
    while (ranges.len > 0) {
        const mid = ranges.len / 2;
        const row = ranges[mid];
        if (code < row[0]) {
            ranges = ranges[0..mid];
        } else if (code > row[1]) {
            ranges = ranges[mid + 1 ..];
        } else if (row[2]) |delta| {
            // code is within a row of the table, so both fit.
            return @intCast(@as(i32, @intCast(code)) + delta);
        } else return code - ((code - row[0]) % 2);
    }
    return code;
}
pub fn alphanumeric(code: u32) bool {
    if (code < 128) return std.ascii.isAlphanumeric(@intCast(code));
    for (tables.classes) |class| {
        if (class.name.len != 1 or (class.name[0] != 'l' and class.name[0] != 'n')) continue;
        var ranges = class.ranges;
        while (ranges.len > 0) {
            const mid = ranges.len / 2;
            const row = ranges[mid];
            if (code < row[0]) {
                ranges = ranges[0..mid];
            } else if (code > row[1]) {
                ranges = ranges[mid + 1 ..];
            } else return (code - row[0]) % row[2] == 0;
        }
    }
    return false;
}
pub fn append(allocator: std.mem.Allocator, output: *std.ArrayList(u8), code: u32) !void {
    var buf: [4]u8 = undefined;
    const rune = std.math.cast(u21, code) orelse return output.appendSlice(allocator, "�");
    const n = std.unicode.utf8Encode(rune, &buf) catch return output.appendSlice(allocator, "�");
    try output.appendSlice(allocator, buf[0..n]);
}
/// Borrows valid input. Replacement bytes live in the supplied arena.
pub fn clean(arena: std.mem.Allocator, input: Bytes) !Bytes {
    if (std.unicode.utf8ValidateSlice(input)) return input;
    var output: std.ArrayList(u8) = .empty;
    var rest = input;
    while (rest.len > 0) {
        const rune = decode(rest);
        try append(arena, &output, rune.c);
        rest = rest[rune.size..];
    }
    return output.items;
}
pub fn trim(input: Bytes) Bytes {
    var first = input.len;
    var last: usize = 0;
    var index: usize = 0;
    while (index < input.len) {
        const rune = decode(input[index..]);
        switch (rune.c) {
            9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
            else => {
                first = @min(first, index);
                last = index + rune.size;
            },
        }
        index += rune.size;
    }
    return input[@min(first, last)..last];
}
