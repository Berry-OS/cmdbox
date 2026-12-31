// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// awkbig.zig - arbitrary precision numbers for `awk -M`.
//
// A number is m * 2^e.  Integers (`int`) are exact; everything else is rounded to `prec` bits
// with one correct rounding per operation, as MPFR does.  Numbers travel through the interpreter
// as a byte string (`pack`), so they are owned, copied and freed like awk strings.
const std = @import("std");
const Int = std.math.big.int.Managed;
const Limb = std.math.big.Limb;
const Al = std.mem.Allocator;

pub const Big = struct { m: Int, e: i64 = 0, int: bool = false };
pub const Ctx = struct {
    al: Al,
    prec: usize = 53,
    /// N, Z, U, D or A
    mode: u8 = 'N',

    fn new(x: Ctx) Int {
        return Int.init(x.al) catch @panic("oom");
    }
    fn of(x: Ctx, v: anytype) Int {
        return Int.initSet(x.al, v) catch @panic("oom");
    }
    fn iadd(x: Ctx, a: Int, b: Int) Int {
        var r = x.new();
        r.add(&a, &b) catch @panic("oom");
        return r;
    }
    fn isub(x: Ctx, a: Int, b: Int) Int {
        var r = x.new();
        r.sub(&a, &b) catch @panic("oom");
        return r;
    }
    fn imul(x: Ctx, a: Int, b: Int) Int {
        var r = x.new();
        r.mul(&a, &b) catch @panic("oom");
        return r;
    }
    fn shl(x: Ctx, a: Int, n: usize) Int {
        var r = x.new();
        r.shiftLeft(&a, n) catch @panic("oom");
        return r;
    }
    /// Shift the magnitude, that is, round towards zero.
    fn shr(x: Ctx, a: Int, n: usize) Int {
        var p = a;
        p.setSign(true);
        var r = x.new();
        r.shiftRight(&p, n) catch @panic("oom");
        if (!a.isPositive() and !r.eqlZero()) r.setSign(false);
        return r;
    }
    fn sh(x: Ctx, a: Int, n: i64) Int {
        return if (n >= 0) x.shl(a, @intCast(n)) else x.shr(a, @intCast(-n));
    }
    fn divmod(x: Ctx, a: Int, b: Int) [2]Int {
        var q = x.new();
        var r = x.new();
        q.divTrunc(&r, &a, &b) catch @panic("oom");
        return .{ q, r };
    }
    fn ipow(x: Ctx, a: Int, n: u32) Int {
        var r = x.new();
        r.pow(&a, n) catch @panic("oom");
        return r;
    }

    // ---- conversions
    pub fn pack(x: Ctx, b: Big) []const u8 {
        const limbs = std.mem.sliceAsBytes(b.m.limbs[0..b.m.len()]);
        const r = x.al.alloc(u8, 10 + limbs.len) catch @panic("oom");
        r[0] = @intFromBool(b.int);
        r[1] = @intFromBool(b.m.isPositive());
        @memcpy(r[2..10], std.mem.asBytes(&b.e));
        @memcpy(r[10..], limbs);
        return r;
    }
    pub fn unpack(x: Ctx, s: []const u8) Big {
        const n = (s.len - 10) / @sizeOf(Limb);
        var m = Int.initCapacity(x.al, @max(n, 1)) catch @panic("oom");
        @memcpy(std.mem.sliceAsBytes(m.limbs[0..n]), s[10..]);
        m.setMetadata(s[1] != 0, @max(n, 1));
        if (n == 0) m.limbs[0] = 0;
        return .{ .int = s[0] != 0, .e = std.mem.bytesToValue(i64, s[2..10]), .m = m };
    }
    pub fn fromFloat(x: Ctx, v: f64) Big {
        if (v == 0) return .{ .m = x.of(0), .int = true };
        if (v == @trunc(v) and @abs(v) < 9007199254740992) return .{ .m = x.of(@as(i64, @intFromFloat(v))), .int = true };
        const f = std.math.frexp(v);
        return .{ .m = x.of(@as(i64, @intFromFloat(f.significand * 9007199254740992))), .e = @as(i64, f.exponent) - 53 };
    }
    pub fn toFloat(x: Ctx, b: Big) f64 {
        const r = (Ctx{ .al = x.al }).round(b.m, b.e, false);
        const m: f64 = @floatFromInt(r.m.toInt(i64) catch return 0);
        return std.math.ldexp(m, @intCast(std.math.clamp(r.e, -5000, 5000)));
    }
    /// `s` is a decimal number that numPrefix accepted.
    pub fn parse(x: Ctx, s: []const u8) Big {
        var d = std.ArrayListUnmanaged(u8).empty;
        var minus = false;
        var k: i64 = 0;
        var i: usize = 0;
        var whole = true;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) {
            minus = s[i] == '-';
            i += 1;
        }
        if (i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
            var m = x.new();
            m.setString(16, s[i + 2 ..]) catch {};
            if (minus) m.negate();
            return .{ .m = m, .int = true };
        }
        while (i < s.len) : (i += 1) switch (s[i]) {
            '0'...'9' => {
                d.append(x.al, s[i]) catch @panic("oom");
                if (!whole) k -= 1;
            },
            '.' => whole = false,
            else => break,
        };
        if (i < s.len) {
            whole = false;
            k += std.fmt.parseInt(i32, s[i + 1 ..], 10) catch 0;
        }
        var m = x.new();
        if (d.items.len > 0) m.setString(10, d.items) catch {};
        if (minus) m.negate();
        if (whole) return .{ .m = m, .int = true };
        k = std.math.clamp(k, -100000, 100000);
        const p = x.ipow(x.of(10), @intCast(@abs(k)));
        if (k >= 0) return x.round(x.imul(m, p), 0, false);
        return x.quotient(m, 0, p, 0);
    }
    pub fn intText(x: Ctx, m: Int) []const u8 {
        return m.toString(x.al, 10, .lower) catch @panic("oom");
    }
    /// The integer part.
    pub fn trunc(x: Ctx, b: Big) Big {
        return .{ .m = x.sh(b.m, b.e), .int = true };
    }

    // ---- rounding
    /// m * 2^e (plus a little more when `sticky`) with `prec` bits.
    pub fn round(x: Ctx, m: Int, e: i64, sticky: bool) Big {
        const bits = m.bitCountAbs();
        if (bits <= x.prec) {
            if (!sticky) return .{ .m = m, .e = e };
            // keep the information that there is more below
            const w = x.prec + 2 - bits;
            var t = x.shl(m, w);
            const one = x.of(@as(i64, if (m.isPositive()) 1 else -1));
            t = x.iadd(t, one);
            return x.round(t, e - @as(i64, @intCast(w)), false);
        }
        const drop = bits - x.prec;
        var q = x.shr(m, drop);
        var rest = x.isub(m, x.shl(q, drop));
        rest.setSign(true);
        const up = switch (x.mode) {
            'Z' => false,
            'A' => sticky or !rest.eqlZero(),
            'U' => m.isPositive() and (sticky or !rest.eqlZero()),
            'D' => !m.isPositive() and (sticky or !rest.eqlZero()),
            else => switch (rest.order(x.shl(x.of(1), drop - 1))) {
                .gt => true,
                .lt => false,
                .eq => sticky or q.isOdd(),
            },
        };
        if (up) q = x.iadd(q, x.of(@as(i64, if (m.isPositive()) 1 else -1)));
        return .{ .m = q, .e = e + @as(i64, @intCast(drop)) };
    }
    /// a / b, correctly rounded.
    fn quotient(x: Ctx, a: Int, ae: i64, b: Int, be: i64) Big {
        const have = @as(i64, @intCast(a.bitCountAbs())) - @as(i64, @intCast(b.bitCountAbs()));
        const s: i64 = @max(0, @as(i64, @intCast(x.prec)) + 2 - have);
        const r = x.divmod(x.shl(a, @intCast(s)), b);
        return x.round(r[0], ae - be - s, !r[1].eqlZero());
    }

    // ---- arithmetic
    fn aligned(x: Ctx, a: Big, b: Big) struct { Int, Int, i64 } {
        const e = @min(a.e, b.e);
        return .{ x.shl(a.m, @intCast(a.e - e)), x.shl(b.m, @intCast(b.e - e)), e };
    }
    pub fn add(x: Ctx, a: Big, b: Big, minus: bool) Big {
        if (@abs(a.e - b.e) > 1 << 22) return if (a.m.eqlZero() or (!b.m.eqlZero() and b.e > a.e)) b else a;
        const t = x.aligned(a, b);
        const r = if (minus) x.isub(t[0], t[1]) else x.iadd(t[0], t[1]);
        if (a.int and b.int) return .{ .m = r, .e = t[2], .int = true };
        return x.round(r, t[2], false);
    }
    pub fn mul(x: Ctx, a: Big, b: Big) Big {
        const r = x.imul(a.m, b.m);
        if (a.int and b.int) return .{ .m = r, .e = a.e + b.e, .int = true };
        return x.round(r, a.e + b.e, false);
    }
    pub fn div(x: Ctx, a: Big, b: Big) Big {
        if (a.int and b.int) {
            const r = x.divmod(a.m, b.m);
            if (r[1].eqlZero()) return .{ .m = r[0], .int = true };
        }
        return x.quotient(a.m, a.e, b.m, b.e);
    }
    pub fn rem(x: Ctx, a: Big, b: Big) Big {
        const t = x.aligned(a, b);
        const r = x.divmod(t[0], t[1])[1];
        if (a.int and b.int) return .{ .m = r, .int = true };
        return x.round(r, t[2], false);
    }
    pub fn pow(x: Ctx, a: Big, b: Big) Big {
        const n = x.trunc(b);
        if (x.order(n, b) == .eq and n.m.bitCountAbs() < 31) {
            const k: u32 = @intCast(@abs(n.m.toInt(i64) catch 0));
            if (a.int and n.m.isPositive()) return .{ .m = x.ipow(a.m, k), .int = true };
            // square and multiply with a few bits to spare
            const y = Ctx{ .al = x.al, .prec = x.prec + 40 };
            var r = Big{ .m = x.of(1) };
            var base = a;
            base.int = false;
            var j = k;
            while (j > 0) : (j >>= 1) {
                if (j & 1 != 0) r = y.mul(r, base);
                base = y.mul(base, base);
            }
            if (!n.m.isPositive()) r = y.quotient(x.of(1), 0, r.m, r.e);
            return x.round(r.m, r.e, false);
        }
        const y = Ctx{ .al = x.al, .prec = x.prec + 40 };
        return x.again(y.exp(y.mul(b, y.log(a))));
    }
    fn again(x: Ctx, b: Big) Big {
        return x.round(b.m, b.e, false);
    }
    pub fn neg(x: Ctx, a: Big) Big {
        var r = a;
        r.m = a.m.cloneWithDifferentAllocator(x.al) catch @panic("oom");
        if (!r.m.eqlZero()) r.m.negate();
        return r;
    }
    pub fn order(x: Ctx, a: Big, b: Big) std.math.Order {
        const d = x.add(.{ .m = a.m, .e = a.e, .int = true }, .{ .m = b.m, .e = b.e, .int = true }, true).m;
        return if (d.eqlZero()) .eq else if (d.isPositive()) .gt else .lt;
    }
    pub fn sqrt(x: Ctx, a: Big) Big {
        const bits: i64 = @intCast(a.m.bitCountAbs());
        var s: i64 = @max(0, 2 * @as(i64, @intCast(x.prec)) + 4 - bits);
        if (@mod(a.e - s, 2) != 0) s += 1;
        const m = x.shl(a.m, @intCast(s));
        var r = x.new();
        r.sqrt(&m) catch @panic("oom");
        return x.round(r, @divExact(a.e - s, 2), !x.imul(r, r).eql(m));
    }
    /// and, or, xor of two non-negative integers.
    pub fn bits2(x: Ctx, op: u8, a: Big, b: Big) Big {
        const p = x.trunc(a).m;
        const q = x.trunc(b).m;
        var r = x.new();
        (switch (op) {
            '&' => r.bitAnd(&p, &q),
            '|' => r.bitOr(&p, &q),
            else => r.bitXor(&p, &q),
        }) catch @panic("oom");
        return .{ .m = r, .int = true };
    }
    pub fn shift(x: Ctx, a: Big, n: i64) Big {
        return .{ .m = x.sh(x.trunc(a).m, n), .int = true };
    }

    // ---- elementary functions, in fixed point with w bits after the point
    fn fixed(x: Ctx, a: Big, w: i64) Int {
        return x.sh(a.m, a.e + w);
    }
    fn fmul(x: Ctx, a: Int, b: Int, w: usize) Int {
        return x.shr(x.imul(a, b), w);
    }
    /// atan (alt) or atanh of num/den.
    fn series(x: Ctx, num: Int, den: Int, w: usize, alt: bool) Int {
        var t = x.divmod(x.shl(num, w), den)[0];
        const sq = x.fmul(t, t, w);
        var sum = t;
        var k: i64 = 3;
        while (true) : (k += 2) {
            t = x.fmul(t, sq, w);
            if (t.eqlZero()) return sum;
            const d = x.divmod(t, x.of(k))[0];
            sum = if (alt and @mod(k, 4) == 3) x.isub(sum, d) else x.iadd(sum, d);
        }
    }
    fn pi(x: Ctx, w: usize) Int {
        const a = x.series(x.of(1), x.of(5), w + 8, true);
        const b = x.series(x.of(1), x.of(239), w + 8, true);
        return x.shr(x.isub(x.imul(a, x.of(16)), x.imul(b, x.of(4))), 8);
    }
    fn ln2(x: Ctx, w: usize) Int {
        return x.shr(x.shl(x.series(x.of(1), x.of(3), w + 8, false), 1), 8);
    }
    pub fn exp(x: Ctx, a: Big) Big {
        const mag = @max(0, @as(i64, @intCast(a.m.bitCountAbs())) + a.e);
        if (mag > 40) return .{ .m = x.of(@as(i64, if (a.m.isPositive()) 1 else 0)), .e = 1 << 40 };
        const w: usize = x.prec + 64 + @as(usize, @intCast(mag));
        const f = x.fixed(a, @intCast(w));
        const qr = x.divmod(f, x.ln2(w));
        const k = qr[0].toInt(i64) catch 0;
        const r = x.shr(qr[1], 8);
        var term = x.shl(x.of(1), w);
        var sum = term;
        var n: i64 = 1;
        while (true) : (n += 1) {
            term = x.divmod(x.fmul(term, r, w), x.of(n))[0];
            if (term.eqlZero()) break;
            sum = x.iadd(sum, term);
        }
        for (0..8) |_| sum = x.fmul(sum, sum, w);
        return x.round(sum, k - @as(i64, @intCast(w)), true);
    }
    pub fn log(x: Ctx, a: Big) Big {
        const bits: i64 = @intCast(a.m.bitCountAbs());
        const k = bits + a.e;
        const w: usize = x.prec + 96;
        // a = f * 2^k with f in [1/2, 1)
        const f = x.sh(a.m, @as(i64, @intCast(w)) - bits);
        const one = x.shl(x.of(1), w);
        const l = x.shl(x.series(x.isub(f, one), x.iadd(f, one), w, false), 1);
        const r = x.iadd(l, x.imul(x.ln2(w), x.of(k)));
        return x.round(r, -@as(i64, @intCast(w)), !r.eqlZero());
    }
    pub fn sin(x: Ctx, a: Big, cosine: bool) Big {
        const mag = @max(0, @as(i64, @intCast(a.m.bitCountAbs())) + a.e);
        const w: usize = x.prec + 64 + @as(usize, @intCast(@min(mag, 1 << 20)));
        const half = x.shr(x.pi(w), 1);
        const qr = x.divmod(x.fixed(a, @intCast(w)), half);
        var q: i64 = @intCast(@mod(x.divmod(qr[0], x.of(4))[1].toInt(i64) catch 0, 4));
        if (cosine) q += 1;
        const r = qr[1];
        const sq = x.fmul(r, r, w);
        var term = if (q & 1 == 0) r else x.shl(x.of(1), w);
        var sum = term;
        var n: i64 = if (q & 1 == 0) 2 else 1;
        while (true) : (n += 2) {
            term = x.divmod(x.fmul(term, sq, w), x.of(-n * (n + 1)))[0];
            if (term.eqlZero()) break;
            sum = x.iadd(sum, term);
        }
        if (q & 2 != 0) sum.negate();
        return x.round(sum, -@as(i64, @intCast(w)), !sum.eqlZero());
    }
    pub fn atan2(x: Ctx, yv: Big, xv: Big) Big {
        const w: usize = x.prec + 64;
        const wi: i64 = @intCast(w);
        var r = x.of(0);
        if (!yv.m.eqlZero()) {
            const y = Ctx{ .al = x.al, .prec = w + 32 };
            var ay = yv;
            ay.m.setSign(true);
            var ax = xv;
            ax.m.setSign(true);
            const flip = x.order(ay, ax) == .gt;
            const num = if (flip) ax else ay;
            const den = if (flip) ay else ax;
            var t = x.fixed(y.quotient(num.m, num.e, den.m, den.e), wi);
            const one = x.shl(x.of(1), w);
            // atan t = 2 atan(t / (1 + sqrt(1 + t^2))), three times
            for (0..3) |_| {
                const s = x.fixed(y.sqrt(.{ .m = x.iadd(one, x.fmul(t, t, w)), .e = -wi }), wi);
                t = x.divmod(x.shl(t, w), x.iadd(one, s))[0];
            }
            r = x.shl(x.series(t, one, w, true), 3);
            if (flip) r = x.isub(x.shr(x.pi(w), 1), r);
        }
        if (!xv.m.isPositive() and !xv.m.eqlZero()) r = x.isub(x.pi(w), r);
        if (!yv.m.isPositive()) r.negate();
        return x.round(r, -wi, !r.eqlZero());
    }

    // ---- output
    /// |b| * 10^k to the nearest integer.
    fn scaled(x: Ctx, b: Big, k: i64) Int {
        const p = x.ipow(x.of(10), @intCast(@abs(k)));
        var m = b.m;
        m.setSign(true);
        var den = x.of(1);
        if (k >= 0) m = x.imul(m, p) else den = p;
        if (b.e >= 0) m = x.shl(m, @intCast(b.e)) else den = x.shl(den, @intCast(-b.e));
        const qr = x.divmod(m, den);
        const away: ?bool = switch (x.mode) {
            'Z' => false,
            'A' => true,
            'U' => b.m.isPositive(),
            'D' => !b.m.isPositive(),
            else => null,
        };
        if (away) |up| return if (up and !qr[1].eqlZero()) x.iadd(qr[0], x.of(1)) else qr[0];
        return switch (x.shl(qr[1], 1).order(den)) {
            .lt => qr[0],
            .gt => x.iadd(qr[0], x.of(1)),
            .eq => if (qr[0].isOdd()) x.iadd(qr[0], x.of(1)) else qr[0],
        };
    }
    /// `%f`, `%e` or `%g` of |b|: digits only, no sign and no padding.
    pub fn text(x: Ctx, conv: u8, b: Big, prec: usize, alt: bool) []const u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        const lower = conv | 0x20;
        if (lower == 'f') {
            const d = x.intText(x.scaled(b, @intCast(prec)));
            fixedPoint(x.al, &out, d, prec);
            if (alt and prec == 0) out.append(x.al, '.') catch @panic("oom");
            return out.items;
        }
        const nd: usize = if (lower == 'e') prec + 1 else @max(prec, 1);
        var ex: i64 = 0;
        var d: []const u8 = undefined;
        if (b.m.eqlZero()) {
            const z = x.al.alloc(u8, nd) catch @panic("oom");
            @memset(z, '0');
            d = z;
        } else {
            const l2: f64 = @floatFromInt(@as(i64, @intCast(b.m.bitCountAbs())) + b.e);
            ex = @intFromFloat(@floor((l2 - 1) * 0.30102999566398120));
            while (true) {
                d = x.intText(x.scaled(b, @as(i64, @intCast(nd)) - 1 - ex));
                if (d.len == nd) break;
                if (d.len > nd) ex += 1 else ex -= 1;
            }
        }
        if (lower == 'g' and ex >= -4 and ex < @as(i64, @intCast(nd))) {
            const after: usize = @intCast(@as(i64, @intCast(nd)) - 1 - ex);
            fixedPoint(x.al, &out, d, after);
            if (!alt and after > 0) strip(&out);
            return out.items;
        }
        out.append(x.al, d[0]) catch @panic("oom");
        if (nd > 1 or alt) out.append(x.al, '.') catch @panic("oom");
        out.appendSlice(x.al, d[1..]) catch @panic("oom");
        if (lower == 'g' and !alt and nd > 1) strip(&out);
        const es = std.fmt.allocPrint(x.al, "{c}{c}{d:0>2}", .{ @as(u8, if (conv < 'a') 'E' else 'e'), @as(u8, if (ex < 0) '-' else '+'), @abs(ex) }) catch @panic("oom");
        out.appendSlice(x.al, es) catch @panic("oom");
        return out.items;
    }
};
fn fixedPoint(al: Al, out: *std.ArrayListUnmanaged(u8), d: []const u8, after: usize) void {
    if (d.len <= after) {
        out.appendSlice(al, "0.") catch @panic("oom");
        out.appendNTimes(al, '0', after - d.len) catch @panic("oom");
        out.appendSlice(al, d) catch @panic("oom");
        return;
    }
    out.appendSlice(al, d[0 .. d.len - after]) catch @panic("oom");
    if (after == 0) return;
    out.append(al, '.') catch @panic("oom");
    out.appendSlice(al, d[d.len - after ..]) catch @panic("oom");
}
fn strip(out: *std.ArrayListUnmanaged(u8)) void {
    while (out.items.len > 0 and out.items[out.items.len - 1] == '0') out.items.len -= 1;
    if (out.items.len > 0 and out.items[out.items.len - 1] == '.') out.items.len -= 1;
}

test "numbers of any size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const x = Ctx{ .al = arena.allocator(), .prec = 200 };
    const eq = std.testing.expectEqualStrings;
    const n = struct {
        fn n(y: Ctx, s: []const u8) Big {
            return y.parse(s);
        }
    }.n;
    try eq("1267650600228229401496703205376", x.intText(x.pow(n(x, "2"), n(x, "100")).m));
    try eq("0.33333333333333333333333333333333333333333333333333", x.text('f', x.div(n(x, "1"), n(x, "3")), 50, false));
    try eq("1.41421356237309504880168872420969807856967187537695", x.text('f', x.sqrt(n(x, "2")), 50, false));
    try eq("2.71828182845904523536028747135266249775724709369996", x.text('f', x.exp(n(x, "1")), 50, false));
    try eq("2.30258509299404568401799145468436420760110148862877", x.text('f', x.log(n(x, "10")), 50, false));
    try eq("0.84147098480789650665250232163029899962256306079837", x.text('f', x.sin(n(x, "1"), false), 50, false));
    try eq("0.98999249660044545727157279473126130239367909661559", x.text('f', x.sin(n(x, "3"), true), 50, false));
    try eq("3.14159265358979323846264338327950288419716939937511", x.text('f', x.mul(x.atan2(n(x, "1"), n(x, "1")), n(x, "4")), 50, false));
    try eq("1.5e-07", x.text('g', n(x, "0.00000015"), 6, false));
    try eq("1.000000e+30", x.text('e', n(x, "1000000000000000000000000000000"), 6, false));
    const f = x.unpack(x.pack(n(x, "-12345678901234567890123")));
    try eq("-12345678901234567890123", x.intText(f.m));
    try std.testing.expectEqual(@as(f64, 0.1), x.toFloat(n(x, "0.1")));
}
