// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// lzw.zig - decoder for compress(1) files (.Z).
const std = @import("std");
const u = @import("util.zig");

/// Decode everything after the two magic bytes from `reader` to `writer`.
pub fn decode(reader: *std.Io.Reader, writer: *std.Io.Writer) !u64 {
    const flags = try reader.takeByte();
    const max_bits: u5 = @intCast(flags & 0x1f);
    if (max_bits < 9 or max_bits > 16) return error.BadLzw;
    const has_clear = flags & 0x80 != 0;
    const first_free: u32 = if (has_clear) 257 else 256;
    const prefix = try u.alloc.alloc(u16, 1 << 16);
    defer u.alloc.free(prefix);
    const suffix = try u.alloc.alloc(u8, 1 << 16);
    defer u.alloc.free(suffix);
    const stack = try u.alloc.alloc(u8, 1 << 16);
    defer u.alloc.free(stack);
    for (suffix[0..256], 0..) |*s, i| s.* = @intCast(i);
    var free = first_free;
    var bits: u5 = 9;
    var group: [16]u8 = undefined; // eight codes of `bits` bits are `bits` bytes
    var have: usize = 0; // bits in the group
    var at: usize = 0;
    var previous: ?u32 = null;
    var first: u8 = 0;
    var total: u64 = 0;
    while (true) {
        if (at + bits > have) {
            const n = try reader.readSliceShort(group[0..bits]);
            have = n * 8;
            at = 0;
            if (have < bits) return total;
        }
        var code: u32 = 0;
        for (0..bits) |i| code |= @as(u32, group[(at + i) / 8] >> @intCast((at + i) % 8) & 1) << @intCast(i);
        at += bits;
        if (code == 256 and has_clear) {
            free = first_free;
            bits = 9;
            have = 0;
            previous = null;
            continue;
        }
        const old = previous orelse {
            if (code > 255) return error.BadLzw;
            first = @intCast(code);
            try writer.writeByte(first);
            total += 1;
            previous = code;
            continue;
        };
        var top = stack.len;
        var c = code;
        if (code >= free) {
            if (code > free) return error.BadLzw;
            top -= 1;
            stack[top] = first;
            c = old;
        }
        while (c > 255) {
            if (top == 0) return error.BadLzw;
            top -= 1;
            stack[top] = suffix[c];
            c = prefix[c];
        }
        first = @intCast(c);
        if (top == 0) return error.BadLzw;
        top -= 1;
        stack[top] = first;
        try writer.writeAll(stack[top..]);
        total += stack.len - top;
        if (free < @as(u32, 1) << max_bits) {
            prefix[free] = @intCast(old);
            suffix[free] = first;
            free += 1;
            // a wider code starts a new group
            if (free > (@as(u32, 1) << bits) - 1 and bits < max_bits) {
                bits += 1;
                have = 0;
            }
        }
        previous = code;
    }
}
