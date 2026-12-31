// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// SHA-1 and SHA-256 with the SHA instructions of x86-64 when the processor has them, found out
// when the program runs: the release is built for the baseline processor, for which the
// standard library has only the portable code (4 times slower for SHA-256, 2 for SHA-1).
// The interface is that of std.crypto.hash; without the instructions the standard code runs.
const std = @import("std");
const builtin = @import("builtin");

const V4u32 = @Vector(4, u32);
// LLVM only: the other backends do not take these instructions in inline assembly
const x86 = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;

fn cpuid(leaf: u32, sub: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (sub),
    );
    return .{ a, b, c, d };
}

var found: enum(u8) { unknown, yes, no } = .unknown;
/// Tests set this to try the portable code on a processor with the instructions.
pub var portable_only = false;

/// SHA (CPUID 7.EBX bit 29); SSE4.1 (1.ECX bit 19) too, which every such processor has.
pub fn available() bool {
    if (!x86 or portable_only) return false;
    if (found == .unknown) {
        var yes = false;
        if (cpuid(0, 0)[0] >= 7) {
            const l1 = cpuid(1, 0);
            const l7 = cpuid(7, 0);
            yes = l7[1] >> 29 & 1 == 1 and l1[2] >> 19 & 1 == 1;
        }
        found = if (yes) .yes else .no;
    }
    return found == .yes;
}

inline fn be(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

const K256 = [64]u32{
    0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
    0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
    0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
    0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
    0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
    0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
    0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
    0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
};

/// Whole 64-byte blocks into the state, the way std.crypto.hash.sha2 does it with these
/// instructions, but with SSE in place of AVX.
fn blocks256(s: *[8]u32, data: []const u8) void {
    var x: V4u32 = .{ s[5], s[4], s[1], s[0] };
    var y: V4u32 = .{ s[7], s[6], s[3], s[2] };
    var at: usize = 0;
    while (at + 64 <= data.len) : (at += 64) {
        const b = data[at..][0..64];
        var w: [16]V4u32 = undefined;
        inline for (0..4) |i| w[i] = .{ be(b[16 * i ..]), be(b[16 * i + 4 ..]), be(b[16 * i + 8 ..]), be(b[16 * i + 12 ..]) };
        const x0 = x;
        const y0 = y;
        inline for (0..16) |k| {
            if (k < 12) {
                const t: V4u32 = asm ("sha256msg1 %[b], %[a]"
                    : [a] "=x" (-> V4u32),
                    : [_] "0" (w[k]),
                      [b] "x" (w[k + 1]),
                );
                const aligned = @shuffle(u32, w[k + 2], w[k + 3], [4]i32{ 1, 2, 3, -1 });
                w[k + 4] = asm ("sha256msg2 %[b], %[a]"
                    : [a] "=x" (-> V4u32),
                    : [_] "0" (t +% aligned),
                      [b] "x" (w[k + 3]),
                );
            }
            const wk: V4u32 = w[k] +% @as(V4u32, K256[4 * k ..][0..4].*);
            y = asm ("sha256rnds2 %[x], %[y]"
                : [y] "=x" (-> V4u32),
                : [_] "0" (y),
                  [x] "x" (x),
                  [_] "{xmm0}" (wk),
            );
            x = asm ("sha256rnds2 %[y], %[x]"
                : [x] "=x" (-> V4u32),
                : [_] "0" (x),
                  [y] "x" (y),
                  [_] "{xmm0}" (@as(V4u32, @bitCast(@as(u128, @bitCast(wk)) >> 64))),
            );
        }
        x +%= x0;
        y +%= y0;
    }
    s.* = .{ x[3], x[2], y[3], y[2], x[1], x[0], y[1], y[0] };
}

inline fn rnds4(comptime f: u2, abcd: V4u32, e: V4u32) V4u32 {
    return asm ("sha1rnds4 $" ++ .{"0123"[f]} ++ ", %[e], %[a]"
        : [a] "=x" (-> V4u32),
        : [_] "0" (abcd),
          [e] "x" (e),
    );
}
inline fn nexte(e: V4u32, m: V4u32) V4u32 {
    return asm ("sha1nexte %[m], %[e]"
        : [e] "=x" (-> V4u32),
        : [_] "0" (e),
          [m] "x" (m),
    );
}
inline fn msg1(a: V4u32, b: V4u32) V4u32 {
    return asm ("sha1msg1 %[b], %[a]"
        : [a] "=x" (-> V4u32),
        : [_] "0" (a),
          [b] "x" (b),
    );
}
inline fn msg2(a: V4u32, b: V4u32) V4u32 {
    return asm ("sha1msg2 %[b], %[a]"
        : [a] "=x" (-> V4u32),
        : [_] "0" (a),
          [b] "x" (b),
    );
}

/// Whole 64-byte blocks into a SHA-1 state: 20 steps of four rounds, the message words
/// computed four at a time three steps ahead.
fn blocks1(s: *[8]u32, data: []const u8) void {
    var abcd: V4u32 = .{ s[3], s[2], s[1], s[0] };
    var e0: V4u32 = .{ 0, 0, 0, s[4] };
    var at: usize = 0;
    while (at + 64 <= data.len) : (at += 64) {
        const b = data[at..][0..64];
        const abcd0 = abcd;
        const e_saved = e0;
        var m: [4]V4u32 = undefined;
        inline for (0..4) |i| m[i] = .{ be(b[16 * i + 12 ..]), be(b[16 * i + 8 ..]), be(b[16 * i + 4 ..]), be(b[16 * i ..]) };
        var e1: V4u32 = undefined;
        inline for (0..20) |g| {
            const f: u2 = @intCast(g / 5);
            const cur = m[g % 4];
            if (g == 0) {
                e0 +%= cur;
                e1 = abcd;
                abcd = rnds4(f, abcd, e0);
            } else if (g % 2 == 1) {
                e1 = nexte(e1, cur);
                e0 = abcd;
                if (g >= 3 and g <= 18) m[(g + 1) % 4] = msg2(m[(g + 1) % 4], cur);
                abcd = rnds4(f, abcd, e1);
            } else {
                e0 = nexte(e0, cur);
                e1 = abcd;
                if (g >= 3 and g <= 18) m[(g + 1) % 4] = msg2(m[(g + 1) % 4], cur);
                abcd = rnds4(f, abcd, e0);
            }
            if (g >= 1 and g <= 16) m[(g + 3) % 4] = msg1(m[(g + 3) % 4], cur);
            if (g >= 2 and g <= 17) m[(g + 2) % 4] ^= cur;
        }
        e0 = nexte(e0, e_saved);
        abcd +%= abcd0;
    }
    s[0] = abcd[3];
    s[1] = abcd[2];
    s[2] = abcd[1];
    s[3] = abcd[0];
    s[4] = e0[3];
}

inline fn rotr(x: u32, comptime n: u5) u32 {
    return std.math.rotr(u32, x, n);
}
inline fn round256(a: u32, b: u32, c: u32, d: *u32, e: u32, f: u32, g: u32, h: *u32, kw: u32) void {
    const t1 = h.* +% (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) +% (g ^ (e & (f ^ g))) +% kw;
    d.* +%= t1;
    h.* = t1 +% (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) +% ((a & b) | (c & (a | b)));
}
/// The same without the instructions: 16 rounds unrolled, so that the variables only change
/// names and the schedule stays in sixteen words (the standard code is 1.6 times slower in a
/// small build).
fn blocks256Portable(s: *[8]u32, data: []const u8) void {
    var at: usize = 0;
    while (at < data.len) : (at += 64) {
        var w: [16]u32 = undefined;
        inline for (0..16) |i| w[i] = be(data[at + 4 * i ..]);
        var a = s[0];
        var b = s[1];
        var c = s[2];
        var d = s[3];
        var e = s[4];
        var f = s[5];
        var g = s[6];
        var h = s[7];
        var r: usize = 0;
        while (r < 64) : (r += 16) {
            inline for (0..16) |j| {
                if (r > 0) {
                    const x = w[(j + 1) & 15];
                    const y = w[(j + 14) & 15];
                    w[j] +%= (rotr(y, 17) ^ rotr(y, 19) ^ (y >> 10)) +% w[(j + 9) & 15] +% (rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3));
                }
                const kw = K256[r + j] +% w[j];
                switch (j % 8) {
                    0 => round256(a, b, c, &d, e, f, g, &h, kw),
                    1 => round256(h, a, b, &c, d, e, f, &g, kw),
                    2 => round256(g, h, a, &b, c, d, e, &f, kw),
                    3 => round256(f, g, h, &a, b, c, d, &e, kw),
                    4 => round256(e, f, g, &h, a, b, c, &d, kw),
                    5 => round256(d, e, f, &g, h, a, b, &c, kw),
                    6 => round256(c, d, e, &f, g, h, a, &b, kw),
                    else => round256(b, c, d, &e, f, g, h, &a, kw),
                }
            }
        }
        s[0] +%= a;
        s[1] +%= b;
        s[2] +%= c;
        s[3] +%= d;
        s[4] +%= e;
        s[5] +%= f;
        s[6] +%= g;
        s[7] +%= h;
    }
}

fn Hash(comptime Std: type, comptime iv: []const u32, comptime blocks: fn (*[8]u32, []const u8) void) type {
    if (!x86) return Std;
    // built for a processor with them: the standard library uses them itself
    if (comptime builtin.cpu.hasAll(.x86, &.{ .sha, .avx2 }) and Std != std.crypto.hash.Sha1) return Std;
    return struct {
        const Self = @This();
        pub const digest_length = Std.digest_length;
        pub const block_length = 64;
        pub const Options = struct {};

        fast: bool,
        slow: Std = undefined,
        s: [8]u32 = undefined,
        buf: [64]u8 = undefined,
        buf_len: usize = 0,
        total: u64 = 0,

        pub fn init(_: Options) Self {
            var self = Self{ .fast = available() or own_portable };
            if (self.fast) @memcpy(self.s[0..iv.len], iv) else self.slow = Std.init(.{});
            return self;
        }
        // SHA-256 has portable code of its own here
        const own_portable = Std == std.crypto.hash.sha2.Sha256;
        inline fn run(st: *[8]u32, data: []const u8) void {
            if (own_portable and !available()) blocks256Portable(st, data) else blocks(st, data);
        }
        pub fn update(self: *Self, data: []const u8) void {
            if (!self.fast) return self.slow.update(data);
            self.total +%= data.len;
            var d = data;
            if (self.buf_len > 0) {
                const n = @min(64 - self.buf_len, d.len);
                @memcpy(self.buf[self.buf_len..][0..n], d[0..n]);
                self.buf_len += n;
                d = d[n..];
                if (self.buf_len < 64) return;
                run(&self.s, &self.buf);
                self.buf_len = 0;
            }
            const whole = d.len / 64 * 64;
            if (whole > 0) run(&self.s, d[0..whole]);
            d = d[whole..];
            @memcpy(self.buf[0..d.len], d);
            self.buf_len = d.len;
        }
        pub fn final(self: *Self, out: *[digest_length]u8) void {
            if (!self.fast) return self.slow.final(out);
            var pad: [128]u8 = @splat(0);
            pad[0] = 0x80;
            const n = if (self.buf_len < 56) 56 - self.buf_len else 120 - self.buf_len;
            std.mem.writeInt(u64, pad[n..][0..8], self.total *% 8, .big);
            const bits = self.total;
            self.update(pad[0 .. n + 8]);
            self.total = bits;
            for (0..digest_length / 4) |i| std.mem.writeInt(u32, out[4 * i ..][0..4], self.s[i], .big);
        }
    };
}

pub const Sha256 = Hash(std.crypto.hash.sha2.Sha256, &.{ 0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19 }, blocks256);
pub const Sha1 = Hash(std.crypto.hash.Sha1, &.{ 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0 }, blocks1);

fn check(comptime H: type, comptime Std: type) !void {
    var data: [3000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(&data);
    for ([_]usize{ 0, 1, 3, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 1000, 3000 }) |n| {
        for ([_]usize{ 1, 7, 64, 100, 5000 }) |piece| {
            var h = H.init(.{});
            var at: usize = 0;
            while (at < n) : (at += piece) h.update(data[at..@min(n, at + piece)]);
            var a: [H.digest_length]u8 = undefined;
            h.final(&a);
            var b: [H.digest_length]u8 = undefined;
            Std.hash(data[0..n], &b, .{});
            try std.testing.expectEqualSlices(u8, &b, &a);
        }
    }
}

test "the same digests as std, with the instructions when there are any" {
    try check(Sha256, std.crypto.hash.sha2.Sha256);
    try check(Sha1, std.crypto.hash.Sha1);
    portable_only = true;
    defer portable_only = false;
    try check(Sha256, std.crypto.hash.sha2.Sha256);
    try check(Sha1, std.crypto.hash.Sha1);
}
