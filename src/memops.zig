// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Memory primitives. A ReleaseSmall build otherwise gets byte-at-a-time memcpy/memset from
// compiler_rt and a memcmp-per-position substring search from std; these cost a few hundred
// bytes and are used by every applet.
const std = @import("std");
const builtin = @import("builtin");

const W = 16;
const V = @Vector(W, u8);
const have_simd = std.simd.suggestVectorLength(u8) != null;

comptime {
    // strong definitions; compiler_rt's are weak
    if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        @export(&copy, .{ .name = "memcpy" });
        @export(&set, .{ .name = "memset" });
    }
}

inline fn move(comptime T: type, d: [*]u8, s: [*]const u8) void {
    @as(*align(1) T, @ptrCast(d)).* = @as(*align(1) const T, @ptrCast(s)).*;
}

/// Two possibly overlapping moves cover every length in [sizeOf(T), 2 * sizeOf(T)].
inline fn ends(comptime T: type, d: [*]u8, s: [*]const u8, n: usize) void {
    const tail = n - @sizeOf(T);
    move(T, d, s);
    move(T, d + tail, s + tail);
}

fn copy(noalias dest: ?[*]u8, noalias src: ?[*]const u8, n: usize) callconv(.c) ?[*]u8 {
    @disableIntrinsics(); // keep the loop from being compiled into a call to memcpy
    @setRuntimeSafety(false);
    if (n == 0) return dest;
    const d = dest.?;
    const s = src.?;
    if (n >= W) {
        var i: usize = 0;
        while (i + W < n) : (i += W) move(V, d + i, s + i);
        move(V, d + n - W, s + n - W);
    } else if (n >= 8) ends(u64, d, s, n) else if (n >= 4) ends(u32, d, s, n) else if (n >= 2) ends(u16, d, s, n) else d[0] = s[0];
    return dest;
}

fn set(dest: ?[*]u8, value: c_int, n: usize) callconv(.c) ?[*]u8 {
    @disableIntrinsics();
    @setRuntimeSafety(false);
    if (n == 0) return dest;
    const d = dest.?;
    const byte: u8 = @truncate(@as(c_uint, @bitCast(value)));
    if (n >= W) {
        const v: V = @splat(byte);
        var i: usize = 0;
        while (i + W < n) : (i += W) @as(*align(1) V, @ptrCast(d + i)).* = v;
        @as(*align(1) V, @ptrCast(d + n - W)).* = v;
    } else for (0..n) |i| {
        d[i] = byte;
    }
    return dest;
}

/// How often `byte` occurs in `data`.
pub fn count(data: []const u8, byte: u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    if (have_simd) while (i + W <= data.len) : (i += W) {
        const hits: u16 = @bitCast(@as(V, data[i..][0..W].*) == @as(V, @splat(byte)));
        total += @popCount(hits);
    };
    for (data[i..]) |b| total += @intFromBool(b == byte);
    return total;
}

/// First occurrence of `needle` at or after `start`: candidates must match its first and last byte.
pub fn find(hay: []const u8, start: usize, needle: []const u8) ?usize {
    return findImpl(false, hay, start, needle);
}
/// The same, ignoring the case of ASCII letters.
pub fn findNoCase(hay: []const u8, start: usize, needle: []const u8) ?usize {
    return findImpl(true, hay, start, needle);
}

fn findImpl(comptime fold: bool, hay: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return start;
    if (hay.len < needle.len) return null;
    const stop = hay.len - needle.len + 1; // one past the last possible start
    const last = needle.len - 1;
    // or-ing in 0x20 makes both cases of a letter equal
    const ma: u8 = if (fold and std.ascii.isAlphabetic(needle[0])) 0x20 else 0;
    const mz: u8 = if (fold and std.ascii.isAlphabetic(needle[last])) 0x20 else 0;
    const a = needle[0] | ma;
    const z = needle[last] | mz;
    const equal = if (fold) std.ascii.eqlIgnoreCase else eql;
    var i = start;
    if (have_simd) while (i + W <= stop) : (i += W) {
        const va = (@as(V, hay[i..][0..W].*) | @as(V, @splat(ma))) == @as(V, @splat(a));
        const vz = (@as(V, hay[i + last ..][0..W].*) | @as(V, @splat(mz))) == @as(V, @splat(z));
        var hits: u16 = @as(u16, @bitCast(va)) & @as(u16, @bitCast(vz));
        while (hits != 0) : (hits &= hits - 1) {
            const at = i + @ctz(hits);
            if (equal(hay[at..][0..needle.len], needle)) return at;
        }
    };
    while (i < stop) : (i += 1) {
        if (hay[i] | ma == a and equal(hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "find and count agree with a naive scan" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    var hay: [90]u8 = undefined;
    for (0..20000) |_| {
        const h = hay[0..r.uintAtMost(usize, hay.len)];
        for (h) |*b| b.* = 'a' + r.uintLessThan(u8, 3);
        const from = r.uintAtMost(usize, h.len);
        var nb: [4]u8 = undefined;
        const n = nb[0..r.intRangeAtMost(usize, 1, 4)];
        for (n) |*b| b.* = 'a' + r.uintLessThan(u8, 3);
        try std.testing.expectEqual(std.mem.indexOfPos(u8, h, from, n), find(h, from, n));
        for (n) |*b| if (r.boolean()) {
            b.* ^= 0x20;
        };
        const any = if (from + n.len <= h.len) std.ascii.indexOfIgnoreCasePos(h, from, n) else null;
        try std.testing.expectEqual(any, findNoCase(h, from, n));
        var c: usize = 0;
        for (h) |b| c += @intFromBool(b == 'b');
        try std.testing.expectEqual(c, count(h, 'b'));
    }
}

test "copy and set touch exactly n bytes" {
    var src: [100]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @intCast(i + 1);
    for (0..90) |n| {
        var dst: [100]u8 = @splat(0);
        _ = copy(&dst, &src, n);
        for (dst, 0..) |b, i| try std.testing.expectEqual(if (i < n) src[i] else 0, b);
        _ = set(&dst, 0x1ff, n);
        for (dst, 0..) |b, i| try std.testing.expectEqual(@as(u8, if (i < n) 0xff else 0), b);
    }
}
