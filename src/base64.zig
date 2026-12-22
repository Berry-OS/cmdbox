// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
const std = @import("std");
const u = @import("util.zig");
const input = @import("input.zig");
const same = u.same;
const values = blk: {
    var t: [256]u8 = @splat(255);
    for (std.base64.standard_alphabet_chars, 0..) |ch, v| t[ch] = v;
    t['='] = 64;
    break :blk t;
};
pub fn run(args: []const []const u8) u8 {
    var decode = false;
    var ignore = false;
    var wrap: usize = 76;
    var name: ?[]const u8 = null;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and same(arg, "--decode")) {
            decode = true;
            continue;
        }
        if (options and same(arg, "--ignore-garbage")) {
            ignore = true;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--wrap=")) {
            wrap = std.fmt.parseInt(usize, arg[7..], 10) catch return bad();
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            var k: usize = 1;
            while (k < arg.len) : (k += 1) switch (arg[k]) {
                'd' => decode = true,
                'i' => ignore = true,
                'w' => {
                    const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        if (i == args.len) return bad();
                        break :blk args[i];
                    };
                    wrap = std.fmt.parseInt(usize, value, 10) catch return bad();
                    break;
                },
                else => return bad(),
            };
        } else {
            if (name != null) return bad();
            name = arg;
        }
    }
    var rd = input.Reader.open(name orelse "-", false, '\n') orelse return 1;
    defer rd.close();
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    if (!decode) {
        const encoder = std.base64.standard.Encoder;
        var text: [4096]u8 = undefined;
        var col: usize = 0;
        while (true) {
            const more = rd.fill();
            while (rd.end - rd.start >= 3 or !more and rd.end > rd.start) {
                // whole triples only, except at the end of the input
                var n = @min(rd.end - rd.start, text.len / 4 * 3);
                if (more or n > 3) n -= n % 3;
                var encoded = encoder.encode(&text, rd.buf[rd.start..][0..n]);
                rd.start += n;
                if (wrap == 0) u.out(encoded) else while (encoded.len > 0) {
                    const k = @min(encoded.len, wrap - col);
                    u.out(encoded[0..k]);
                    encoded = encoded[k..];
                    col += k;
                    if (col == wrap) {
                        u.out("\n");
                        col = 0;
                    }
                }
            }
            if (!more) break;
        }
        if (rd.failed) return 1;
        if (col > 0) u.out("\n");
        return 0;
    }
    var quartet: [4]u8 = undefined;
    var count: usize = 0;
    var plain: [3072]u8 = undefined;
    while (rd.fill()) while (rd.start < rd.end) {
        // whole groups without anything special between them
        while (count == 0) {
            var n: usize = 0;
            while (n < plain.len and rd.end - rd.start >= 4) : (n += 3) {
                const s = rd.buf[rd.start..][0..4];
                const x = [4]u32{ values[s[0]], values[s[1]], values[s[2]], values[s[3]] };
                if (x[0] | x[1] | x[2] | x[3] > 63) break;
                const v = x[0] << 18 | x[1] << 12 | x[2] << 6 | x[3];
                plain[n..][0..3].* = .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) };
                rd.start += 4;
            }
            if (n == 0) break;
            u.out(plain[0..n]);
        }
        if (rd.start == rd.end) break;
        const byte = rd.buf[rd.start];
        rd.start += 1;
        if (byte == '\n') continue;
        const value = values[byte];
        if (value == 255) {
            if (ignore) continue;
            return bad();
        }
        if (value == 64 and count < 2) return bad();
        quartet[count] = value;
        count += 1;
        // Emit valid prefixes even if a subsequent byte is malformed.
        if (count == 2 and quartet[1] != 64) u.out(&.{(quartet[0] << 2) | (quartet[1] >> 4)});
        if (count == 3 and value != 64) u.out(&.{(quartet[1] << 4) | (value >> 2)});
        if (count == 4) {
            if (quartet[2] == 64 and value != 64) return bad();
            if (value != 64) u.out(&.{(quartet[2] << 6) | value});
            count = 0;
        }
    };
    if (rd.failed) return 1;
    return if (count == 0 or count == 2 or count == 3 and quartet[2] != 64) 0 else bad();
}
fn bad() u8 {
    u.errf("base64: invalid input\n", .{});
    return 1;
}
