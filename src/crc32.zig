// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// CRC-32, eight bytes per step, in both bit orders: `update` is MSB first (POSIX cksum and
// bzip2), `Crc32` is LSB first (gzip, zip, xz, rar) with the interface of std.hash.Crc32.
// The tables are built on first use: BSS instead of 16 KiB in the executable.
const std = @import("std");

fn Tables(comptime order: std.builtin.Endian) type {
    return struct {
        var t: [8][256]u32 = undefined;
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
            for (1..8) |k| for (0..256) |i| {
                const c = t[k - 1][i];
                t[k][i] = shift(c) ^ t[0][at(c, 0)];
            };
            ready = true;
        }
        fn run(initial: u32, data: []const u8) u32 {
            if (!ready) build();
            var crc = initial;
            var i: usize = 0;
            while (i + 8 <= data.len) : (i += 8) {
                const a = crc ^ std.mem.readInt(u32, data[i..][0..4], order);
                const b = std.mem.readInt(u32, data[i + 4 ..][0..4], order);
                crc = t[7][at(a, 0)] ^ t[6][at(a, 1)] ^ t[5][at(a, 2)] ^ t[4][at(a, 3)] ^
                    t[3][at(b, 0)] ^ t[2][at(b, 1)] ^ t[1][at(b, 2)] ^ t[0][at(b, 3)];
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

test "check values" {
    try std.testing.expectEqual(@as(u32, 0xFC891918), ~update(0xFFFFFFFF, "123456789"));
    try std.testing.expectEqual(@as(u32, 0xCBF43926), Crc32.hash("123456789"));
}
