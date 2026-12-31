// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// CRC-32, sixteen bytes per step, in both bit orders: `update` is MSB first (POSIX cksum and
// bzip2), `Crc32` is LSB first (gzip, zip, xz, rar) with the interface of std.hash.Crc32.
// The tables are built on first use: in BSS, not in the executable.
const std = @import("std");

fn Tables(comptime order: std.builtin.Endian) type {
    return struct {
        var t: [16][256]u32 = undefined;
        var ready = false;

        inline fn shift(c: u32) u32 {
            return if (order == .big) c << 8 else c >> 8;
        }
        /// byte `n` of `c` in processing order
        inline fn at(c: u32, comptime n: u5) usize {
            return (if (order == .big) c >> (24 - 8 * n) else c >> (8 * n)) & 255;
        }
        fn build() void {
            for (0..256) |i| {
                var c: u32 = @intCast(i);
                if (order == .big) c <<= 24;
                for (0..8) |_| c = if (order == .big)
                    (c << 1) ^ (0x04C11DB7 & (0 -% (c >> 31)))
                else
                    (c >> 1) ^ (0xEDB88320 & (0 -% (c & 1)));
                t[0][i] = c;
            }
            for (1..16) |k| for (0..256) |i| {
                const c = t[k - 1][i];
                t[k][i] = shift(c) ^ t[0][at(c, 0)];
            };
            ready = true;
        }
        fn run(initial: u32, data: []const u8) u32 {
            if (!ready) build();
            var crc = initial;
            var i: usize = 0;
            while (i + 16 <= data.len) : (i += 16) {
                const a = crc ^ std.mem.readInt(u32, data[i..][0..4], order);
                const b = std.mem.readInt(u32, data[i + 4 ..][0..4], order);
                const c = std.mem.readInt(u32, data[i + 8 ..][0..4], order);
                const d = std.mem.readInt(u32, data[i + 12 ..][0..4], order);
                crc = t[15][at(a, 0)] ^ t[14][at(a, 1)] ^ t[13][at(a, 2)] ^ t[12][at(a, 3)] ^
                    t[11][at(b, 0)] ^ t[10][at(b, 1)] ^ t[9][at(b, 2)] ^ t[8][at(b, 3)] ^
                    t[7][at(c, 0)] ^ t[6][at(c, 1)] ^ t[5][at(c, 2)] ^ t[4][at(c, 3)] ^
                    t[3][at(d, 0)] ^ t[2][at(d, 1)] ^ t[1][at(d, 2)] ^ t[0][at(d, 3)];
            }
            for (data[i..]) |byte| crc = shift(crc) ^ t[0][at(crc, 0) ^ byte];
            return crc;
        }
    };
}

pub const update = Tables(.big).run;

pub const Crc32 = struct {
    crc: u32 = 0xFFFFFFFF,

    pub fn init() Crc32 {
        return .{};
    }
    pub fn update(self: *Crc32, data: []const u8) void {
        self.crc = Tables(.little).run(self.crc, data);
    }
    pub fn final(self: Crc32) u32 {
        return ~self.crc;
    }
    pub fn hash(data: []const u8) u32 {
        return ~Tables(.little).run(0xFFFFFFFF, data);
    }
};

/// CRC-64 of xz (ECMA-182, LSB first), eight bytes per step, with the interface of
/// std.hash.crc.Crc64Xz, which takes one byte at a time.
pub const Crc64 = struct {
    crc: u64 = ~@as(u64, 0),

    var t: [8][256]u64 = undefined;
    var ready = false;

    fn build() void {
        for (0..256) |i| {
            var c: u64 = i;
            for (0..8) |_| c = (c >> 1) ^ (0xC96C5795D7870F42 & (0 -% (c & 1)));
            t[0][i] = c;
        }
        for (1..8) |k| for (0..256) |i| {
            const c = t[k - 1][i];
            t[k][i] = (c >> 8) ^ t[0][byte(c, 0)];
        };
        ready = true;
    }
    inline fn byte(c: u64, comptime n: u6) u8 {
        return @truncate(c >> n);
    }
    pub fn init() Crc64 {
        return .{};
    }
    pub fn update(self: *Crc64, data: []const u8) void {
        if (!ready) build();
        var crc = self.crc;
        var i: usize = 0;
        while (i + 8 <= data.len) : (i += 8) {
            const a = crc ^ std.mem.readInt(u64, data[i..][0..8], .little);
            crc = t[7][byte(a, 0)] ^ t[6][byte(a, 8)] ^ t[5][byte(a, 16)] ^ t[4][byte(a, 24)] ^
                t[3][byte(a, 32)] ^ t[2][byte(a, 40)] ^ t[1][byte(a, 48)] ^ t[0][byte(a, 56)];
        }
        for (data[i..]) |b| crc = (crc >> 8) ^ t[0][byte(crc, 0) ^ b];
        self.crc = crc;
    }
    pub fn final(self: Crc64) u64 {
        return ~self.crc;
    }
};

test "crc64 against std" {
    var data: [1000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 89 +% 3);
    for ([_]usize{ 0, 1, 7, 8, 9, 100, 999, 1000 }) |n| {
        var a = Crc64.init();
        a.update(data[0 .. n / 3]);
        a.update(data[n / 3 .. n]);
        try std.testing.expectEqual(std.hash.crc.Crc64Xz.hash(data[0..n]), a.final());
    }
    var b = Crc64.init();
    b.update("123456789");
    try std.testing.expectEqual(@as(u64, 0x995DC9BBDF1939FA), b.final());
}

test "long input against the bitwise definition" {
    var data: [1000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 131 +% 7);
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 64, 999, 1000 }) |n| {
        var lsb: u32 = 0xFFFFFFFF;
        var msb: u32 = 0xFFFFFFFF;
        for (data[0..n]) |b| {
            lsb ^= b;
            msb ^= @as(u32, b) << 24;
            for (0..8) |_| {
                lsb = (lsb >> 1) ^ (0xEDB88320 & (0 -% (lsb & 1)));
                msb = (msb << 1) ^ (0x04C11DB7 & (0 -% (msb >> 31)));
            }
        }
        try std.testing.expectEqual(lsb, ~Crc32.hash(data[0..n]));
        try std.testing.expectEqual(msb, update(0xFFFFFFFF, data[0..n]));
    }
}

test "check values" {
    try std.testing.expectEqual(@as(u32, 0xFC891918), ~update(0xFFFFFFFF, "123456789"));
    try std.testing.expectEqual(@as(u32, 0xCBF43926), Crc32.hash("123456789"));
}
