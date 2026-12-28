// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// shuf - a random permutation of lines, arguments or numbers. With --random-source the result is
// the one of GNU shuf (the same way of drawing numbers from the bytes).
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const bulk = @import("bulk.zig");
const linux = std.os.linux;

const Random = struct {
    fd: i32 = -1, // -1: the kernel's
    name: []const u8 = "",
    buf: [512]u8 = undefined,
    pos: usize = 512,
    end: usize = 512,
    num: u64 = 0,
    max: u64 = 0,

    fn byte(self: *Random) u8 {
        if (self.pos == self.end) {
            const rc = if (self.fd < 0) linux.getrandom(&self.buf, self.buf.len, 0) else linux.read(self.fd, &self.buf, self.buf.len);
            if (!u.ok(rc) or rc == 0) {
                u.errf("shuf: {s}: end of file\n", .{self.name});
                u.flush();
                linux.exit_group(1);
            }
            self.pos = 0;
            self.end = rc;
        }
        defer self.pos += 1;
        return self.buf[self.pos];
    }
    /// 0..n-1
    fn below(self: *Random, n: u64) u64 {
        const top = n - 1;
        var num = self.num;
        var max = self.max;
        while (true) {
            while (max < top) {
                num = num << 8 | self.byte();
                max = max << 8 | 255;
            }
            if (max == top) {
                self.num = 0;
                self.max = 0;
                return num;
            }
            const excess = max - top;
            const unusable = excess % n;
            const last = max - unusable;
            if (num <= last) {
                self.num = num / n;
                self.max = excess / n;
                return num % n;
            }
            num -= last + 1;
            max = unusable - 1;
        }
    }
};

const opts = [_]g.Opt{
    .{ .name = "echo", .key = 'e' },
    .{ .name = "input-range", .key = 'i', .arg = .req },
    .{ .name = "head-count", .key = 'n', .arg = .req },
    .{ .name = "output", .key = 'o', .arg = .req },
    .{ .name = "random-source", .key = 128, .arg = .req },
    .{ .name = "repeat", .key = 'r' },
    .{ .name = "zero-terminated", .key = 'z' },
} ++ g.help_version;

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    u.errf("shuf: " ++ fmt ++ "\n", args);
    return 1;
}
pub fn run(args: []const []const u8) u8 {
    var p = g.Parser.init("shuf", args, &opts);
    var echo = false;
    var range: ?[2]u64 = null;
    var count: u64 = std.math.maxInt(u64);
    var output: ?[]const u8 = null;
    var repeat = false;
    var end: u8 = '\n';
    var rnd = Random{};
    while (p.next() catch return 1) |it| {
        if (g.common("shuf", it.key, "Usage: shuf [OPTION]... [FILE]\n  or:  shuf -e [OPTION]... [ARG]...\n  or:  shuf -i LO-HI [OPTION]...\nWrite a random permutation of the input lines to standard output.\n\n  -e, --echo                treat each ARG as an input line\n  -i, --input-range=LO-HI   treat each number LO through HI as an input line\n  -n, --head-count=COUNT    output at most COUNT lines\n  -o, --output=FILE         write to FILE\n      --random-source=FILE  get random bytes from FILE\n  -r, --repeat              output lines can be repeated\n  -z, --zero-terminated     lines end with NUL\n")) |rc| return rc;
        switch (it.key) {
            'e' => echo = true,
            'i' => {
                const v = it.val.?;
                const dash = std.mem.indexOfScalar(u8, v, '-') orelse return fail("invalid input range: '{s}'", .{v});
                const lo = std.fmt.parseInt(u64, v[0..dash], 10) catch return fail("invalid input range: '{s}'", .{v[0..dash]});
                const hi = std.fmt.parseInt(u64, v[dash + 1 ..], 10) catch return fail("invalid input range: '{s}'", .{v[dash + 1 ..]});
                if (range != null) return fail("multiple -i options specified", .{});
                if (lo > hi and lo != hi + 1) return fail("invalid input range: '{s}'", .{v});
                range = .{ lo, hi };
            },
            'n' => count = @min(count, std.fmt.parseInt(u64, it.val.?, 10) catch return fail("invalid line count: '{s}'", .{it.val.?})),
            'o' => output = it.val.?,
            128 => {
                rnd.name = it.val.?;
                const f = u.File.open(rnd.name, .{ .ACCMODE = .RDONLY }, 0) orelse return fail("{s}: No such file or directory", .{rnd.name});
                rnd.fd = f.fd;
            },
            'r' => repeat = true,
            else => end = 0,
        }
    }
    const names = p.operands.items;
    if (echo and range != null) return fail("cannot combine -e and -i options", .{});
    if (!echo and names.len > @intFromBool(range == null)) return fail("extra operand '{s}'\nTry 'shuf --help' for more information.", .{names[names.len - 1]});
    var lines = bulk.Lines{ .delim = end };
    var n: u64 = 0;
    if (echo) {
        n = names.len;
    } else if (range) |x| n = x[1] +% 1 -% x[0] else if (count > 0) {
        const name = if (names.len > 0) names[0] else "-";
        const f = if (u.same(name, "-")) u.File{ .fd = 0 } else u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse return fail("{s}: {s}", .{ name, u.strerr(u.errno(u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0))) });
        const limit = bulk.budget();
        lines.text = .open(f.fd, limit);
        lines.step = 1;
        lines.most = limit / 32;
        lines.index();
        lines.text.window = 4096;
        n = lines.count;
    }
    if (output) |name| {
        const f = u.File.open(name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666) orelse return fail("{s}: cannot create", .{name});
        _ = linux.dup2(f.fd, 1);
    }
    u.buffered = true;
    defer u.flush();
    const first: u64 = if (range) |x| x[0] else 0;
    if (repeat) {
        if (count == 0) return 0;
        if (n == 0) return fail("no lines to repeat", .{});
        while (count > 0) : (count -= 1) put(&lines, if (echo) names else &.{}, first, rnd.below(n), end);
        return 0;
    }
    // Most of the lines: a table of them takes less room than the map below.
    if (!echo and range == null and count > n / 16) {
        const order = u.alloc.alloc(u32, lines.count) catch bulk.exhausted();
        for (order, 0..) |*x, k| x.* = @intCast(k);
        for (order[0..@intCast(@min(count, n))], 0..) |*x, k| {
            std.mem.swap(u32, x, &order[k + @as(usize, @intCast(rnd.below(n - k)))]);
            put(&lines, &.{}, 0, x.*, end);
        }
        return 0;
    }
    // Fisher-Yates; the numbers that moved are kept in a map, so -i 1-1000000000 -n 3 is cheap
    var moved = std.AutoHashMap(u64, u64).init(u.alloc);
    var i: u64 = 0;
    while (i < @min(count, n)) : (i += 1) {
        const j = i + rnd.below(n - i);
        const here = moved.get(i) orelse i;
        const there = moved.get(j) orelse j;
        moved.put(j, here) catch bulk.exhausted();
        _ = moved.remove(i);
        put(&lines, if (echo) names else &.{}, first, there, end);
    }
    return 0;
}
fn put(lines: *bulk.Lines, words: []const []const u8, first: u64, k: u64, end: u8) void {
    if (lines.count > 0) {
        const l = lines.get(@intCast(k));
        u.out(l);
        if (l[l.len - 1] == end) return;
    } else if (words.len > 0) u.out(words[@intCast(k)]) else u.outf("{d}", .{first + k});
    u.out(&.{end});
}
