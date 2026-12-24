// Partial port of: strconv/ftoa.go, decimal.go (missing: the 'b' and 'x' formats, float32)
//! Every digit of a float, so that rounding to a precision gives what Go gives.
const std = @import("std");
const Writer = std.Io.Writer;

/// The value is 0.d[0]d[1]...d[len-1] times ten to the power `point`. A float64 has at most 767 digits.
const Decimal = struct {
    d: [800]u8 = @splat(0),
    len: usize = 0,
    point: i32 = 0,

    fn multiply(self: *Decimal, factor: u64) void {
        var carry: u64 = 0;
        var i = self.len;
        while (i > 0) {
            i -= 1;
            const n = self.d[i] * factor + carry;
            self.d[i] = @intCast(n % 10); // A remainder of ten fits.
            carry = n / 10;
        }
        while (carry > 0) : (carry /= 10) {
            std.mem.copyBackwards(u8, self.d[1 .. self.len + 1], self.d[0..self.len]);
            self.d[0] = @intCast(carry % 10);
            self.len += 1;
            self.point += 1;
        }
    }

    fn init(magnitude: f64) Decimal {
        const bits: u64 = @bitCast(magnitude);
        const biased: i32 = @intCast(bits >> 52 & 0x7ff); // Eleven bits.
        var mantissa = bits & ((1 << 52) - 1);
        if (biased != 0) mantissa |= 1 << 52;
        var exponent: i32 = if (biased == 0) 1 else biased;
        exponent -= 1075;
        var self: Decimal = .{};
        if (mantissa == 0) return self;
        var rest = mantissa;
        var reversed: [20]u8 = @splat(0);
        var n: usize = 0;
        while (rest > 0) : (rest /= 10) {
            reversed[n] = @intCast(rest % 10);
            n += 1;
        }
        for (0..n) |i| self.d[i] = reversed[n - 1 - i];
        self.len = n;
        self.point = @intCast(n); // At most 20.
        while (exponent > 0) : (exponent -= 1) self.multiply(2);
        // m / 2^k is m * 5^k / 10^k.
        const divided: i32 = if (exponent < 0) -exponent else 0;
        for (0..@intCast(divided)) |_| self.multiply(5);
        self.point -= divided;
        return self;
    }

    /// Keeps `keep` digits, rounding half to even.
    fn round(self: *Decimal, keep: i64) void {
        if (keep >= self.len) return;
        if (keep < 0) {
            self.len = 0;
            return;
        }
        const k: usize = @intCast(keep); // Between 0 and len.
        var up = self.d[k] > 5;
        if (self.d[k] == 5) {
            up = for (self.d[k + 1 .. self.len]) |later| {
                if (later != 0) break true;
            } else k > 0 and self.d[k - 1] % 2 == 1;
        }
        self.len = k;
        if (up) {
            var i = k;
            while (i > 0 and self.d[i - 1] == 9) i -= 1;
            if (i == 0) {
                self.d[0] = 1;
                self.len = 1;
                self.point += 1;
            } else {
                self.d[i - 1] += 1;
                self.len = i;
            }
        }
    }

    fn digit(self: *const Decimal, i: i64) u8 {
        return if (i >= 0 and i < self.len) '0' + self.d[@intCast(i)] else '0';
    }

    fn fixed(self: *const Decimal, w: *Writer, precision: usize) Writer.Error!void {
        if (self.len == 0 or self.point <= 0) try w.writeByte('0') else {
            var i: i64 = 0;
            while (i < self.point) : (i += 1) try w.writeByte(self.digit(i));
        }
        if (precision == 0) return;
        try w.writeByte('.');
        for (0..precision) |i| {
            const at: i64 = @as(i64, if (self.len == 0) 0 else self.point) + @as(i64, @intCast(i));
            try w.writeByte(self.digit(at));
        }
    }

    fn scientific(self: *const Decimal, w: *Writer, precision: usize, upper: bool) Writer.Error!void {
        try w.writeByte(self.digit(0));
        if (precision > 0) {
            try w.writeByte('.');
            for (1..precision + 1) |i| try w.writeByte(self.digit(@intCast(i)));
        }
        const exponent: i32 = if (self.len == 0) 0 else self.point - 1;
        const sign: u8 = if (exponent < 0) '-' else '+';
        try w.print("{c}{c}{d:0>2}", .{ @as(u8, if (upper) 'E' else 'e'), sign, @abs(exponent) });
    }
};

/// strconv.FormatFloat of a finite number that is not negative, with the format 'f', 'e', 'E', 'g' or 'G'
/// and a precision the caller has limited.
pub fn write(w: *Writer, magnitude: f64, format: u8, precision: usize) Writer.Error!void {
    var d: Decimal = .init(magnitude);
    const p: i64 = @intCast(precision); // Limited by the caller.
    switch (format) {
        'f' => {
            d.round(d.point + p);
            try d.fixed(w, precision);
        },
        'e', 'E' => {
            d.round(p + 1);
            try d.scientific(w, precision, format == 'E');
        },
        else => {
            const wanted = @max(precision, 1);
            d.round(@intCast(wanted));
            while (d.len > 0 and d.d[d.len - 1] == 0) d.len -= 1;
            const digits: i32 = @intCast(d.len); // At most 800.
            var limit: i64 = @intCast(wanted);
            if (limit > digits and digits >= d.point) limit = digits;
            const exponent: i32 = if (d.len == 0) 0 else d.point - 1;
            if (exponent < -4 or exponent >= limit) {
                try d.scientific(w, @min(wanted, @max(d.len, 1)) - 1, format == 'G');
            } else {
                const shown: i64 = if (@as(i64, @intCast(wanted)) > d.point) digits else @intCast(wanted);
                try d.fixed(w, @intCast(@max(shown - @as(i64, if (d.len == 0) 0 else d.point), 0)));
            }
        },
    }
}

test "digits like Go" {
    const cases = [_]struct { f64, u8, usize, []const u8 }{
        .{ 2.675, 'f', 2, "2.67" },       .{ 2.5, 'f', 0, "2" },          .{ 3.5, 'f', 0, "4" },
        .{ 1e6, 'f', 2, "1000000.00" },   .{ 0, 'f', 3, "0.000" },        .{ 0.0005, 'f', 3, "0.001" },
        .{ 0.00005, 'f', 3, "0.000" },    .{ 9.999, 'f', 2, "10.00" },    .{ 1234.5678, 'e', 6, "1.234568e+03" },
        .{ 0, 'e', 2, "0.00e+00" },       .{ 1234.5678, 'g', 3, "1.23e+03" }, .{ 100, 'g', 3, "100" },
        .{ 0.0001234, 'g', 2, "0.00012" }, .{ 1.5, 'g', 10, "1.5" },      .{ 1e100, 'G', 2, "1E+100" },
        .{ 5e-324, 'e', 3, "4.941e-324" }, .{ 0.1, 'f', 25, "0.1000000000000000055511151" },
        .{ 1.7976931348623157e308, 'g', 17, "1.7976931348623157e+308" },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try write(&w, case[0], case[1], case[2]);
        try std.testing.expectEqualStrings(case[3], w.buffered());
    }
}
