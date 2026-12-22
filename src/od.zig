// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// od - GNU coreutils: -A -j -N -t (a c d f o u x, sizes, z) -v -w -b -c -d -f -h -i -l -o -s -x --endian
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const input = @import("input.zig");
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});

const Kind = enum { a, c, d, u, o, x, f };

const Spec = struct { kind: Kind, size: usize, text: bool = false };

const char_names = [_][]const u8{ "nul", "soh", "stx", "etx", "eot", "enq", "ack", "bel", "bs", "ht", "nl", "vt", "ff", "cr", "so", "si", "dle", "dc1", "dc2", "dc3", "dc4", "nak", "syn", "etb", "can", "em", "sub", "esc", "fs", "gs", "rs", "us", "sp" };

fn valueWidth(s: Spec) usize {
    return switch (s.kind) {
        .a, .c => 3,
        .o => switch (s.size) {
            1 => 3,
            2 => 6,
            4 => 11,
            else => 22,
        },
        .x => s.size * 2,
        .u => switch (s.size) {
            1 => 3,
            2 => 5,
            4 => 10,
            else => 20,
        },
        .d => switch (s.size) {
            1 => 4,
            2 => 6,
            4 => 11,
            else => 20,
        },
        .f => switch (s.size) {
            4 => 15,
            8 => 24,
            else => 40,
        },
    };
}

fn readInt(data: []const u8, size: usize, big: bool) u64 {
    var v: u64 = 0;
    var k: usize = 0;
    while (k < size) : (k += 1) {
        const b: u64 = if (k < data.len) data[k] else 0;
        if (big) v = (v << 8) | b else v |= b << @intCast(8 * k);
    }
    return v;
}

/// An integer, right-aligned in `field`.
fn putInt(s: Spec, data: []const u8, big: bool, field: []u8) void {
    var v = if (s.size == 1) data[0] else readInt(data, s.size, big);
    @memset(field, ' ');
    var i = field.len;
    if (s.kind == .o or s.kind == .x) {
        const shift: u6 = if (s.kind == .x) 4 else 3;
        for (0..valueWidth(s)) |_| {
            i -= 1;
            field[i] = "0123456789abcdef"[@intCast(v & (@as(u64, 1) << shift) - 1)];
            v >>= shift;
        }
        return;
    }
    const sign: u6 = @intCast(s.size * 8 - 1);
    const negative = s.kind == .d and v >> sign & 1 != 0;
    if (negative) v = 0 -% v & (@as(u64, 2) << sign) -% 1;
    while (true) {
        const q = if (v >> 32 == 0) v * 0xCCCCCCCD >> 35 else v / 10;
        i -= 1;
        field[i] = '0' + @as(u8, @intCast(v - q * 10));
        v = q;
        if (v == 0) break;
    }
    if (negative) field[i - 1] = '-';
}

fn fmtValue(s: Spec, data: []const u8, big: bool, o: *u.Vec(u8)) void {
    switch (s.kind) {
        .a => {
            const b = data[0] & 0x7f;
            if (b <= 32) o.pushSlice(char_names[b]) else if (b == 127) o.pushSlice("del") else o.push(b);
        },
        .c => {
            const b = data[0];
            const t: []const u8 = switch (b) {
                0 => "\\0",
                7 => "\\a",
                8 => "\\b",
                9 => "\\t",
                10 => "\\n",
                11 => "\\v",
                12 => "\\f",
                13 => "\\r",
                else => return if (b >= 32 and b < 127) o.push(b) else u.putUint(o, b, 8, 3, '0'),
            };
            o.pushSlice(t);
        },
        .d, .u, .o, .x => unreachable, // putInt
        .f => {
            const raw = readInt(data, s.size, big);
            var f: f64 = 0;
            var prec: c_int = 17;
            if (s.size == 4) {
                const f32v: f32 = @bitCast(@as(u32, @truncate(raw)));
                f = f32v;
                prec = 9;
            } else f = @bitCast(raw);
            var buf: [64]u8 = undefined;
            var p: c_int = 1;
            var n: c_int = 0;
            while (p <= prec) : (p += 1) {
                n = c.snprintf(&buf, buf.len, "%.*g", p, f);
                if (n <= 0) break;
                buf[@intCast(n)] = 0;
                if (s.size == 4) {
                    const back = c.strtof(@ptrCast(&buf), null);
                    if (back == @as(f32, @floatCast(f))) break;
                } else {
                    const back = c.strtod(@ptrCast(&buf), null);
                    if (back == f or (std.math.isNan(f) and std.math.isNan(back))) break;
                }
            }
            if (n > 0) o.pushSlice(buf[0..@intCast(n)]);
        },
    }
}

fn parseType(t: []const u8, specs: *u.Vec(Spec)) bool {
    var i: usize = 0;
    while (i < t.len) {
        const ch = t[i];
        i += 1;
        var kind: Kind = undefined;
        var size: usize = 0;
        switch (ch) {
            'a', 'c' => {
                var text = false;
                if (i < t.len and t[i] == 'z') {
                    text = true;
                    i += 1;
                }
                specs.push(.{ .kind = if (ch == 'a') .a else .c, .size = 1, .text = text });
                continue;
            },
            'd' => kind = .d,
            'o' => kind = .o,
            'u' => kind = .u,
            'x' => kind = .x,
            'f' => kind = .f,
            else => return false,
        }
        // size: digits or C/S/I/L (F/D/L for floats)
        if (i < t.len and std.ascii.isDigit(t[i])) {
            var v: usize = 0;
            while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) v = v * 10 + (t[i] - '0');
            size = v;
        } else if (i < t.len and std.mem.indexOfScalar(u8, "CSILFD", t[i]) != null) {
            const l = t[i];
            i += 1;
            size = switch (l) {
                'C' => 1,
                'S' => 2,
                'I' => 4,
                'L' => if (kind == .f) 16 else 8,
                'F' => 4,
                'D' => 8,
                else => 4,
            };
        } else size = if (kind == .f) 8 else 4;
        if (kind == .f) {
            if (size != 4 and size != 8 and size != 16) return false;
            if (size == 16) size = 8;
        } else if (size != 1 and size != 2 and size != 4 and size != 8) return false;
        var text = false;
        if (i < t.len and t[i] == 'z') {
            text = true;
            i += 1;
        }
        specs.push(.{ .kind = kind, .size = size, .text = text });
    }
    return true;
}

fn parseOffset(s: []const u8) ?u64 {
    var v = s;
    var mult: u64 = 1;
    if (std.mem.startsWith(u8, v, "0x") or std.mem.startsWith(u8, v, "0X")) {
        // hex offsets may not take size suffixes except b
    } else if (v.len > 1) {
        switch (v[v.len - 1]) {
            'b' => {
                mult = 512;
                v = v[0 .. v.len - 1];
            },
            'k' => {
                mult = 1024;
                v = v[0 .. v.len - 1];
            },
            'm' => {
                mult = 1 << 20;
                v = v[0 .. v.len - 1];
            },
            else => {},
        }
    }
    const n = std.fmt.parseInt(u64, v, 0) catch return null;
    return n * mult;
}

pub fn run(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "address-radix", .key = 'A', .arg = .req },
        .{ .name = "skip-bytes", .key = 'j', .arg = .req },
        .{ .name = "read-bytes", .key = 'N', .arg = .req },
        .{ .name = "format", .key = 't', .arg = .req },
        .{ .name = "output-duplicates", .key = 'v' },
        .{ .name = "width", .key = 'w', .arg = .opt },
        .{ .name = "strings", .key = 'S', .arg = .opt },
        .{ .name = "endian", .key = 130, .arg = .req },
        .{ .key = 'a' },
        .{ .key = 'b' },
        .{ .key = 'c' },
        .{ .key = 'd' },
        .{ .key = 'f' },
        .{ .key = 'h' },
        .{ .key = 'i' },
        .{ .key = 'l' },
        .{ .key = 'o' },
        .{ .key = 's' },
        .{ .key = 'x' },
        .{ .name = "traditional", .key = 131 },
        .{ .name = "help", .key = 200 },
        .{ .name = "version", .key = 201 },
    };
    var p = g.Parser.init("od", args, &opts);
    var radix: u8 = 'o';
    var skip: u64 = 0;
    var limit: ?u64 = null;
    var specs = u.Vec(Spec).init(u.alloc);
    var verbose = false;
    var width: usize = 16;
    var big = false;
    while (p.next() catch return 1) |it| {
        switch (it.key) {
            'A' => {
                const v = it.val.?;
                if (v.len != 1 or std.mem.indexOfScalar(u8, "doxn", v[0]) == null) {
                    u.errf("od: invalid output address radix '{s}'; it must be one character from [doxn]\n", .{v});
                    return 1;
                }
                radix = v[0];
            },
            'j' => skip = parseOffset(it.val.?) orelse {
                u.errf("od: invalid skip argument '{s}'\n", .{it.val.?});
                return 1;
            },
            'N' => limit = parseOffset(it.val.?) orelse {
                u.errf("od: invalid limit argument '{s}'\n", .{it.val.?});
                return 1;
            },
            't' => if (!parseType(it.val.?, &specs)) {
                u.errf("od: invalid type string '{s}'\n", .{it.val.?});
                return 1;
            },
            'v' => verbose = true,
            'w' => width = if (it.val) |v| (std.fmt.parseInt(usize, v, 10) catch {
                u.errf("od: invalid -w argument '{s}'\n", .{v});
                return 1;
            }) else 32,
            'S' => {},
            130 => big = std.mem.eql(u8, it.val.?, "big"),
            'a' => _ = parseType("a", &specs),
            'b' => _ = parseType("o1", &specs),
            'c' => _ = parseType("c", &specs),
            'd' => _ = parseType("u2", &specs),
            'f' => _ = parseType("fF", &specs),
            'h' => _ = parseType("x2", &specs),
            'i' => _ = parseType("dI", &specs),
            'l' => _ = parseType("dL", &specs),
            'o' => _ = parseType("o2", &specs),
            's' => _ = parseType("d2", &specs),
            'x' => _ = parseType("x2", &specs),
            131 => {},
            200 => {
                u.out("Usage: od [OPTION]... [FILE]...\n  or:  od [-abcdfilosx]... [FILE] [[+]OFFSET[.][b]]\nWrite an unambiguous representation, octal bytes by default, of FILE to standard output.\n");
                return 0;
            },
            201 => {
                u.out("od (cmdbox)\n");
                return 0;
            },
            else => {},
        }
    }
    if (specs.items.len == 0) specs.push(.{ .kind = .o, .size = 2 });
    // line width must be a multiple of the largest element
    var maxsz: usize = 1;
    for (specs.items) |s| maxsz = @max(maxsz, s.size);
    if (width % maxsz != 0) {
        u.errf("od: warning: invalid width {d}; using {d} instead\n", .{ width, maxsz });
        width = maxsz;
    }
    if (width == 0) width = 16;
    var files = p.operands;
    if (files.items.len == 0) files.push("-");
    var in = input.Concat{ .names = files.items };
    if (in.skip(skip) < skip) {
        u.err("od: cannot skip past end of combined input\n");
        return 1;
    }
    // field geometry
    var max_total: usize = 0;
    for (specs.items) |s| {
        const n = width / s.size;
        max_total = @max(max_total, n * (valueWidth(s) + 1));
    }
    var o = u.Vec(u8).init(u.alloc);
    const addrW: usize = switch (radix) {
        'x' => 6,
        'n' => 0,
        else => 7,
    };
    const addr = struct {
        fn put(out: *u.Vec(u8), rdx: u8, w: usize, v: u64) void {
            if (rdx == 'n') return;
            u.putUint(out, v, if (rdx == 'x') 16 else if (rdx == 'd') 10 else 8, w, '0');
        }
    }.put;
    const block = u.alloc.alloc(u8, width) catch @panic("oom");
    const last = u.alloc.alloc(u8, width) catch @panic("oom"); // the previous full line
    var have_last = false;
    var vb = u.Vec(u8).init(u.alloc);
    var off: u64 = 0;
    var squeezing = false;
    while (true) {
        const chunk = in.read(block[0..@intCast(@min(width, if (limit) |l| l - off else width))]);
        if (chunk.len == 0) break;
        defer off += chunk.len;
        if (!verbose and have_last and chunk.len == width and std.mem.eql(u8, last, chunk)) {
            if (!squeezing) {
                o.pushSlice("*\n");
                squeezing = true;
            }
            continue;
        }
        squeezing = false;
        have_last = chunk.len == width;
        if (have_last) @memcpy(last, chunk);
        for (specs.items, 0..) |s, si| {
            if (si == 0) addr(&o, radix, addrW, skip + off) else o.pushN(' ', addrW);
            const nfull = width / s.size;
            const n = (chunk.len + s.size - 1) / s.size;
            const w = valueWidth(s);
            const pad = (max_total - nfull * (w + 1)) / nfull;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const lo = k * s.size;
                const hi = @min(chunk.len, lo + s.size);
                if (s.kind != .a and s.kind != .c and s.kind != .f) {
                    const at = o.items.len;
                    o.reserve(1 + w + pad);
                    o.items.len += 1 + w + pad;
                    putInt(s, chunk[lo..hi], big, o.items[at..]);
                    continue;
                }
                vb.items.len = 0;
                fmtValue(s, chunk[lo..hi], big, &vb);
                o.push(' ');
                if (vb.items.len < w + pad) o.pushN(' ', w + pad - vb.items.len);
                o.pushSlice(vb.items);
            }
            if (s.text) {
                // pad the unused fields, then the character column
                var m = n;
                while (m < nfull) : (m += 1) o.pushN(' ', w + pad + 1);
                o.pushSlice("  >");
                for (chunk) |b| o.push(if (b >= 32 and b < 127) b else '.');
                o.push('<');
            }
            o.push('\n');
        }
        if (o.items.len >= 32 * 1024) {
            u.out(o.items);
            o.items.len = 0;
        }
    }
    if (radix != 'n') {
        addr(&o, radix, addrW, skip + off);
        o.push('\n');
    }
    u.out(o.items);
    return @intFromBool(in.failed > 0);
}
