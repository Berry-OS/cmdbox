// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const u = @import("util.zig");
const input = @import("input.zig");
const mem = @import("memops.zig");
const c = @cImport({
    @cInclude("wchar.h");
    @cInclude("wctype.h");
    @cInclude("stdlib.h");
    @cInclude("locale.h");
    @cInclude("langinfo.h");
});
const same = u.same;
const Block = @Vector(16, u8);
const block_scan = std.simd.suggestVectorLength(u8) != null;
const Counts = struct { lines: u64 = 0, words: u64 = 0, chars: u64 = 0, bytes: u64 = 0, longest: u64 = 0 };
const Flags = struct { lines: bool = false, words: bool = false, chars: bool = false, bytes: bool = false, longest: bool = false };
/// Incremental counter: feed() may be called with successive chunks; a multibyte sequence
/// cut by a chunk boundary is left unconsumed so the caller can prepend it to the next chunk.
const Meter = struct {
    result: Counts = .{},
    word: bool = false,
    column: u64 = 0,
    state: c.mbstate_t = std.mem.zeroes(c.mbstate_t),
    multibyte: bool,
    ascii_fast: bool,
    posix: bool,
    columns: bool, // the longest line is wanted

    fn init(columns: bool) Meter {
        const locale = std.mem.sliceTo(c.setlocale(c.LC_CTYPE, null), 0);
        const multibyte = !same(locale, "C") and !same(locale, "POSIX");
        return .{
            .columns = columns,
            .multibyte = multibyte,
            // ASCII bytes are single-column, single-char in C and UTF-8 locales: skip libc per byte
            .ascii_fast = !multibyte or same(std.mem.sliceTo(c.nl_langinfo(c.CODESET), 0), "UTF-8"),
            .posix = u.getEnv("POSIXLY_CORRECT") != null,
        };
    }

    fn feed(self: *Meter, data: []const u8, final: bool) usize {
        var pos: usize = 0;
        while (pos < data.len) {
            if (block_scan and self.ascii_fast and !self.columns) {
                while (pos + 16 <= data.len) : (pos += 16) {
                    const v: Block = data[pos..][0..16].*;
                    if (@reduce(.Or, v) >= 0x80) break;
                    const nl: u16 = @bitCast(v == @as(Block, @splat('\n')));
                    const blank: u16 = @bitCast(v == @as(Block, @splat(' ')));
                    const control: u16 = @bitCast(v -% @as(Block, @splat(9)) < @as(Block, @splat(5)));
                    const text = ~(blank | control);
                    // a word starts at every text byte that does not follow one
                    self.result.words += @popCount(text & ~(text << 1 | @intFromBool(self.word)));
                    self.word = text >> 15 != 0;
                    self.result.lines += @popCount(nl);
                    self.result.chars += 16;
                }
                if (pos == data.len) break;
            }
            const b = data[pos];
            if (self.ascii_fast and b > ' ' and b < 0x7f) {
                // a run of printable ASCII: part of one word, one column each
                const from = pos;
                const stop = if (self.columns) data.len else @min(data.len, pos + 16);
                while (pos < stop and data[pos] > ' ' and data[pos] < 0x7f) pos += 1;
                self.result.chars += pos - from;
                self.column += pos - from;
                self.result.words += @intFromBool(!self.word);
                self.word = true;
                continue;
            }
            if (self.ascii_fast and b < 0x80) {
                pos += 1;
                self.result.chars += 1;
                if (b == ' ' or (b >= 9 and b <= 13)) self.word = false else if (!self.word) {
                    self.word = true;
                    self.result.words += 1;
                }
                if (b == '\n') {
                    self.result.lines += 1;
                    self.result.longest = @max(self.result.longest, self.column);
                    self.column = 0;
                } else if (b == '\r' or b == 0x0c) {
                    self.result.longest = @max(self.result.longest, self.column);
                    self.column = 0;
                } else if (b == '\t') self.column += 8 - self.column % 8 else if (b >= 32 and b <= 126) self.column += 1;
                continue;
            }
            var wide: c.wchar_t = undefined;
            const size = if (self.multibyte) c.mbrtowc(&wide, data[pos..].ptr, data.len - pos, &self.state) else blk: {
                wide = data[pos];
                break :blk @as(usize, 1);
            };
            if (size == std.math.maxInt(usize) - 1 and !final) {
                self.state = std.mem.zeroes(c.mbstate_t);
                return pos; // incomplete sequence at the chunk end: retry with more input
            }
            const valid = size != std.math.maxInt(usize) and size != std.math.maxInt(usize) - 1;
            if (!valid) {
                self.state = std.mem.zeroes(c.mbstate_t);
                wide = 0;
                pos += 1;
            } else {
                self.result.chars += 1;
                pos += if (size == 0) @as(usize, 1) else size;
            }
            const extra_space = wide == 0xa0 or wide == 0x2007 or wide == 0x202f or wide == 0x2060;
            const space = valid and (c.iswspace(@intCast(wide)) != 0 or self.multibyte and extra_space and !self.posix);
            if (space) self.word = false else if (!self.word) {
                self.word = true;
                self.result.words += 1;
            }
            if (wide == '\n') {
                self.result.lines += 1;
                self.result.longest = @max(self.result.longest, self.column);
                self.column = 0;
            } else if (wide == '\r' or wide == '\x0c') {
                self.result.longest = @max(self.result.longest, self.column);
                self.column = 0;
            } else if (wide == '\t') self.column += 8 - self.column % 8 else if (valid) {
                const width = if (self.multibyte) c.wcwidth(wide) else if (wide >= 32 and wide <= 126) @as(c_int, 1) else @as(c_int, 0);
                if (width > 0) self.column += @intCast(width);
            }
        }
        return pos;
    }

    fn finish(self: *Meter) Counts {
        self.result.longest = @max(self.result.longest, self.column);
        return self.result;
    }
};
fn runInner(args: []const []const u8) u8 {
    var flags = Flags{};
    var names = u.Vec([]const u8).init(u.alloc);
    var options = true;
    var files0: ?[]const u8 = null;
    var total_mode: []const u8 = "auto";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--")) {
            if (same(arg, "--lines")) flags.lines = true else if (same(arg, "--words")) flags.words = true else if (same(arg, "--chars")) flags.chars = true else if (same(arg, "--bytes")) flags.bytes = true else if (same(arg, "--max-line-length")) flags.longest = true else if (std.mem.startsWith(u8, arg, "--total=")) total_mode = arg[8..] else if (std.mem.startsWith(u8, arg, "--files0-from=")) files0 = arg[14..] else if (same(arg, "--files0-from")) {
                i += 1;
                if (i == args.len) return bad();
                files0 = args[i];
            } else return bad();
        } else if (options and arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |flag| switch (flag) {
                'l' => flags.lines = true,
                'w' => flags.words = true,
                'm' => flags.chars = true,
                'c' => flags.bytes = true,
                'L' => flags.longest = true,
                else => return bad(),
            };
        } else names.push(arg);
    }
    if (!same(total_mode, "auto") and !same(total_mode, "always") and !same(total_mode, "only") and !same(total_mode, "never")) return bad();
    if (!flags.lines and !flags.words and !flags.chars and !flags.bytes and !flags.longest) {
        flags.lines = true;
        flags.words = true;
        flags.bytes = true;
    }
    const selected = @as(u8, @intFromBool(flags.lines)) + @as(u8, @intFromBool(flags.words)) + @as(u8, @intFromBool(flags.chars)) + @as(u8, @intFromBool(flags.bytes)) + @as(u8, @intFromBool(flags.longest));
    const implicit = names.items.len == 0 and files0 == null;
    if (files0) |name| {
        if (names.items.len != 0) return bad();
        const data = input.read(name, false) orelse return 1;
        var it = std.mem.splitScalar(u8, data, 0);
        while (it.next()) |entry| {
            if (entry.len == 0 and it.index == null) break;
            if (entry.len == 0 or same(entry, "-") and same(name, "-")) return bad();
            names.push(entry);
        }
    } else if (implicit) names.push("-");
    var width: usize = 1;
    var known = true;
    var estimate: u64 = 0;
    for (names.items) |name| {
        if (same(name, "-")) {
            known = false;
            continue;
        }
        if (u.stat(name, true)) |st| {
            if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFREG) estimate +|= st.size else known = false;
        }
    }
    if (selected > 1 or names.items.len > 1) {
        if (!known) width = 7 else {
            while (estimate >= 10) : (estimate /= 10) width += 1;
        }
    }
    var total = Counts{};
    var failed = false;
    const lines_only = !flags.words and !flags.chars and !flags.longest; // -l, -lc
    const bytes_only = flags.bytes and !flags.lines and !flags.words and !flags.chars and !flags.longest;
    for (names.items) |name| {
        // wc -c on a regular file: the size is in the inode, no need to read it
        if (bytes_only and !same(name, "-")) if (u.stat(name, true)) |st| if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFREG) {
            const value = Counts{ .bytes = st.size };
            total.bytes += value.bytes;
            if (!same(total_mode, "only")) print(value, flags, width, if (implicit) null else name);
            continue;
        };
        var rd = input.Reader.open(name, false, '\n') orelse {
            failed = true;
            continue;
        };
        defer rd.close();
        var meter = Meter.init(flags.longest);
        var consumed: u64 = 0;
        while (true) {
            const more = rd.fill();
            const chunk = rd.buf[rd.start..rd.end];
            const used = if (lines_only) chunk.len else meter.feed(chunk, !more);
            if (lines_only) meter.result.lines += mem.count(chunk, '\n');
            rd.start += used;
            consumed += used;
            if (!more) break;
        }
        if (rd.failed) {
            failed = true;
            continue;
        }
        var value = meter.finish();
        value.bytes = consumed;
        total.lines += value.lines;
        total.words += value.words;
        total.chars += value.chars;
        total.bytes += value.bytes;
        total.longest = @max(total.longest, value.longest);
        if (!same(total_mode, "only")) print(value, flags, width, if (implicit) null else name);
    }
    if (same(total_mode, "always") or same(total_mode, "only") or same(total_mode, "auto") and names.items.len > 1) print(total, flags, if (same(total_mode, "only")) 1 else width, if (same(total_mode, "only")) null else "total");
    return if (failed) 1 else 0;
}
fn print(value: Counts, flags: Flags, width: usize, name: ?[]const u8) void {
    var first = true;
    const values = [_]u64{ value.lines, value.words, value.chars, value.bytes, value.longest };
    const enabled = [_]bool{ flags.lines, flags.words, flags.chars, flags.bytes, flags.longest };
    for (values, enabled) |number, yes| if (yes) {
        if (!first) u.out(" ");
        first = false;
        var buffer: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch return;
        if (width > text.len) for (0..width - text.len) |_| u.out(" ");
        u.out(text);
    };
    if (name) |filename| u.outf(" {s}", .{filename});
    u.out("\n");
}
fn bad() u8 {
    u.errf("wc: invalid argument\n", .{});
    return 1;
}

pub fn run(args: []const []const u8) u8 {
    const g = @import("getopt.zig");
    const spec = g.Spec{
        .prog = "wc",
        .short = "clLmw",
        .long = &.{ "bytes", "chars", "files0-from", "lines", "max-line-length", "total", "words" },
        .long_arg = &.{ "files0-from", "total" },
        .help = "Usage: wc [OPTION]... [FILE]...\nPrint newline, word, and byte counts for each FILE.\n",
    };
    switch (g.normalize(spec, args)) {
        .exit => |code| return code,
        .args => |a| return runInner(a),
    }
}
