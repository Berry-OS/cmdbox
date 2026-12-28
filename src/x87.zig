//! floor, ceil, round and rint for x86 without SSE2. Those of Zig 0.16 add and
//! subtract 2^52 there with the extra precision of the x87, so floor(1.7) is 0.7.
//! @floor and @ceil call them too. main.zig exports them for such processors,
//! except rint, which Zig exports itself: jq calls the one here.
const std = @import("std");
const builtin = @import("builtin");

pub const needed = builtin.cpu.arch == .x86 and !builtin.cpu.has(.x86, .sse2);

/// Only bits, no arithmetic that could round.
fn whole(comptime F: type, x: F, up: bool) F {
    const U = std.meta.Int(.unsigned, @bitSizeOf(F));
    const digits = std.math.floatMantissaBits(F);
    const bias = std.math.floatExponentMax(F);
    const sign = @as(U, 1) << (@bitSizeOf(F) - 1);
    const b: U = @bitCast(x);
    const e = @as(i32, @intCast((b & ~sign) >> digits)) - bias;
    if (e >= digits or b & ~sign == 0) return x; // whole, infinite, not a number
    const away = (b & sign != 0) != up; // the magnitude grows
    if (e < 0) return @bitCast((b & sign) | if (away) @as(U, @bitCast(@as(F, 1))) else 0);
    const rest = (@as(U, 1) << @intCast(digits - e)) - 1;
    if (b & rest == 0) return x;
    return @bitCast((if (away) b + rest else b) & ~rest);
}
pub fn floor(x: f64) callconv(.c) f64 {
    return whole(f64, x, false);
}
pub fn ceil(x: f64) callconv(.c) f64 {
    return whole(f64, x, true);
}
pub fn floorf(x: f32) callconv(.c) f32 {
    return whole(f32, x, false);
}
pub fn ceilf(x: f32) callconv(.c) f32 {
    return whole(f32, x, true);
}

/// To the nearest; .5 away from zero, or to the even number.
fn nearest(x: f64, even: bool) f64 {
    const sign = @as(u64, 1) << 63;
    const b: u64 = @bitCast(x);
    const a: f64 = @bitCast(b & ~sign);
    if (!(a < 1 << 52)) return x;
    const low = whole(f64, a, false);
    const rest = a - low; // exact
    const odd = @as(u64, @intFromFloat(low)) & 1 != 0;
    const r = if (rest > 0.5 or rest == 0.5 and (!even or odd)) low + 1 else low;
    return @bitCast(@as(u64, @bitCast(r)) | (b & sign));
}
pub fn round(x: f64) callconv(.c) f64 {
    return nearest(x, false);
}
pub fn rint(x: f64) callconv(.c) f64 {
    return nearest(x, true);
}

test "same as the processor" {
    var r = std.Random.DefaultPrng.init(1);
    for (0..200000) |i| {
        const x: f64 = if (i % 2 == 0) @bitCast(r.random().int(u64)) else (r.random().float(f64) - 0.5) * 20;
        if (std.math.isNan(x)) continue;
        try std.testing.expectEqual(@as(u64, @bitCast(@floor(x))), @as(u64, @bitCast(floor(x))));
        try std.testing.expectEqual(@as(u64, @bitCast(@ceil(x))), @as(u64, @bitCast(ceil(x))));
        try std.testing.expectEqual(@as(u64, @bitCast(@round(x))), @as(u64, @bitCast(round(x))));
        const half = @floor(x * 2) / 2;
        try std.testing.expectEqual(@as(u64, @bitCast(@round(half))), @as(u64, @bitCast(round(half))));
        if (@abs(@rem(half, 1)) != 0.5) try std.testing.expectEqual(@as(u64, @bitCast(@round(half))), @as(u64, @bitCast(rint(half))));
        const y: f32 = @floatCast(@min(@max(x, -1e30), 1e30));
        try std.testing.expectEqual(@as(u32, @bitCast(@floor(y))), @as(u32, @bitCast(floorf(y))));
        try std.testing.expectEqual(@as(u32, @bitCast(@ceil(y))), @as(u32, @bitCast(ceilf(y))));
    }
    for ([_][2]f64{ .{ 0.5, 0 }, .{ 1.5, 2 }, .{ 2.5, 2 }, .{ -2.5, -2 }, .{ -3.5, -4 }, .{ 2.4, 2 }, .{ 2.6, 3 } }) |c| try std.testing.expectEqual(c[1], rint(c[0]));
}
