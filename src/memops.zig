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
    @export(&shift, .{ .name = "memmove" });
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

/// memmove
fn shift(dest: ?[*]u8, src: ?[*]const u8, n: usize) callconv(.c) ?[*]u8 {
    @disableIntrinsics();
    @setRuntimeSafety(false);
    if (n == 0 or dest == src) return dest;
    const d = dest.?;
    const s = src.?;
    const T = if (have_simd) V else usize;
    const w = @sizeOf(T);
    const P = *align(1) T;
    const C = *align(1) const T;
    if (n >= w) {
        // what the loop does not reach is read before anything is overwritten
        if (@intFromPtr(d) -% @intFromPtr(s) >= n) {
            const tail = @as(C, @ptrCast(s + n - w)).*;
            var i: usize = 0;
            while (i + w < n) : (i += w) move(T, d + i, s + i);
            @as(P, @ptrCast(d + n - w)).* = tail;
        } else {
            const head = @as(C, @ptrCast(s)).*;
            var i = n;
            while (i > w) {
                i -= w;
                move(T, d + i, s + i);
            }
            @as(P, @ptrCast(d)).* = head;
        }
    } else if (@intFromPtr(d) < @intFromPtr(s)) {
        for (0..n) |i| d[i] = s[i];
    } else {
        var i = n;
        while (i > 0) {
            i -= 1;
            d[i] = s[i];
        }
    }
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

/// Where two texts of the same length first differ, null if nowhere.
pub fn firstDiff(a: []const u8, b: []const u8) ?usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    if (have_simd) while (i + W <= n) : (i += W) {
        const same: u16 = @bitCast(@as(V, a[i..][0..W].*) == @as(V, b[i..][0..W].*));
        if (same != 0xffff) return i + @ctz(~same);
    };
    while (i < n) : (i += 1) if (a[i] != b[i]) return i;
    return null;
}

/// Characters in UTF-8 text: the bytes that do not continue one (10xxxxxx).
pub fn utf8Chars(data: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    if (have_simd) while (i + W <= data.len) : (i += W) {
        const cont: u16 = @bitCast((@as(V, data[i..][0..W].*) & @as(V, @splat(0xc0))) == @as(V, @splat(0x80)));
        total += W - @popCount(cont);
    };
    for (data[i..]) |b| total += @intFromBool(b & 0xc0 != 0x80);
    return total;
}

/// Byte-wise order of two texts (std.mem.order), a machine word at a time.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i + @sizeOf(usize) <= n) : (i += @sizeOf(usize)) {
        const x = std.mem.readInt(usize, a[i..][0..@sizeOf(usize)], .big);
        const y = std.mem.readInt(usize, b[i..][0..@sizeOf(usize)], .big);
        if (x != y) return std.math.order(x, y);
    }
    while (i < n) : (i += 1) if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    return std.math.order(a.len, b.len);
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
/// One of several texts to look for at once, with its two rarest bytes.
pub const Needle = struct {
    text: []const u8, // in lower case when folded
    fold: bool,
    at: [2]usize,
    byte: [2]u8,
    mask: [2]u8,

    pub fn init(text: []const u8, fold: bool) Needle {
        const common = "zqjxkvbywgpfmucdlhrsnioate_ "; // rare ones first
        var n = Needle{ .text = text, .fold = fold, .at = .{ 0, 0 }, .byte = undefined, .mask = undefined };
        var best: [2]usize = .{ 99, 99 };
        for (text, 0..) |c, i| {
            const rank = std.mem.indexOfScalar(u8, common, std.ascii.toLower(c)) orelse 12;
            if (rank < best[0]) {
                best = .{ rank, best[0] };
                n.at = .{ i, if (i == 0) 0 else n.at[0] };
            } else if (rank < best[1]) {
                best[1] = rank;
                n.at[1] = i;
            }
        }
        for (0..2) |k| {
            const c = text[n.at[k]];
            n.mask[k] = if (fold and std.ascii.isAlphabetic(c)) 0x20 else 0;
            n.byte[k] = c | n.mask[k];
        }
        return n;
    }
    fn here(self: *const Needle, hay: []const u8, at: usize) bool {
        if (hay.len - at < self.text.len) return false;
        const h = hay[at..][0..self.text.len];
        return if (self.fold) std.ascii.eqlIgnoreCase(h, self.text) else eql(h, self.text);
    }
};
pub const max_needles = 8;
/// First occurrence of any of the needles at or after `start`.
pub fn findAny(hay: []const u8, start: usize, needles: []const Needle) ?usize {
    var longest: usize = 0;
    for (needles) |*n| longest = @max(longest, n.text.len);
    var i = start;
    var wide: [max_needles]struct { byte: [2]V, mask: [2]V } = undefined;
    for (needles, wide[0..needles.len]) |*n, *w| w.* = .{ .byte = .{ @splat(n.byte[0]), @splat(n.byte[1]) }, .mask = .{ @splat(n.mask[0]), @splat(n.mask[1]) } };
    if (have_simd) while (i + longest + W <= hay.len) : (i += W) {
        var any: @Vector(W, bool) = @splat(false);
        for (needles, wide[0..needles.len]) |*n, *w| {
            const a = (@as(V, hay[i + n.at[0] ..][0..W].*) | w.mask[0]) == w.byte[0];
            const b = (@as(V, hay[i + n.at[1] ..][0..W].*) | w.mask[1]) == w.byte[1];
            any = any | (a & b);
        }
        var all: u16 = @bitCast(any);
        while (all != 0) : (all &= all - 1) {
            const at = i + @ctz(all);
            for (needles) |*n| if (n.here(hay, at)) return at;
        }
    };
    while (i < hay.len) : (i += 1) {
        for (needles) |*n| if (hay[i] | 0x20 == n.text[0] | 0x20 and n.here(hay, i)) return i;
    }
    return null;
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "findAny agrees with a naive scan" {
    var prng = std.Random.DefaultPrng.init(2);
    const r = prng.random();
    var hay: [90]u8 = undefined;
    for (0..20000) |_| {
        const h = hay[0..r.uintAtMost(usize, hay.len)];
        for (h) |*c| c.* = "abAB_"[r.uintLessThan(usize, 5)];
        var texts: [3][4]u8 = undefined;
        var list: [3]Needle = undefined;
        for (&texts, &list) |*t, *n| {
            for (t) |*c| c.* = "ab_"[r.uintLessThan(usize, 3)];
            n.* = .init(t[0..r.intRangeAtMost(usize, 1, 4)], r.boolean());
        }
        const from = r.uintAtMost(usize, h.len);
        const want = for (from..h.len) |i| {
            if (list[0].here(h, i) or list[1].here(h, i) or list[2].here(h, i)) break i;
        } else null;
        try std.testing.expectEqual(want, findAny(h, from, &list));
    }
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

test "order agrees with std" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    var x: [40]u8 = undefined;
    var y: [40]u8 = undefined;
    for (0..20000) |_| {
        for (&x, &y) |*p, *q| {
            p.* = r.uintLessThan(u8, 3);
            q.* = if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(u8, 3) else p.*;
        }
        const a = x[0..r.uintLessThan(usize, 41)];
        const b = y[0..r.uintLessThan(usize, 41)];
        try std.testing.expectEqual(std.mem.order(u8, a, b), order(a, b));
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

test "moves within a buffer" {
    var r = std.Random.DefaultPrng.init(2);
    for (0..20000) |_| {
        var a: [200]u8 = undefined;
        r.random().bytes(&a);
        const n = r.random().uintAtMost(usize, 100);
        const from = r.random().uintAtMost(usize, 100);
        const to = r.random().uintAtMost(usize, 100);
        var want = a;
        @memcpy(want[to..][0..n], a[from..][0..n]);
        _ = shift(a[to..].ptr, a[from..].ptr, n);
        try std.testing.expectEqualSlices(u8, &want, &a);
    }
}
