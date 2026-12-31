// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sort - GNU coreutils sort(1): keys, all ordering options, check, merge, unique, random, files0-from
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const g = @import("getopt.zig");
const input = @import("input.zig");
const mem = @import("memops.zig");
const bulk = @import("bulk.zig");
const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("strings.h");
});

const Flags = struct {
    numeric: bool = false,
    general: bool = false,
    human: bool = false,
    month: bool = false,
    random: bool = false,
    version: bool = false,
    reverse: bool = false,
    fold: bool = false,
    blank: bool = false,
    dictionary: bool = false,
    nonprinting: bool = false,

    fn any(self: Flags) bool {
        return self.numeric or self.general or self.human or self.month or self.random or self.version or self.reverse or self.fold or self.blank or self.dictionary or self.nonprinting;
    }
};

const Key = struct { first: usize, first_char: usize = 1, last: usize = std.math.maxInt(usize), last_char: usize = 0, flags: Flags = .{}, own_flags: bool = false };
const Context = struct { flags: Flags, keys: []const Key, delimiter: ?u8, stable: bool, unique: bool, salt: [16]u8 };

fn setFlag(flags: *Flags, byte: u8) bool {
    switch (byte) {
        'n' => flags.numeric = true,
        'g' => flags.general = true,
        'h' => flags.human = true,
        'M' => flags.month = true,
        'R' => flags.random = true,
        'r' => flags.reverse = true,
        'f' => flags.fold = true,
        'b' => flags.blank = true,
        'd' => flags.dictionary = true,
        'i' => flags.nonprinting = true,
        'V' => flags.version = true,
        else => return false,
    }
    return true;
}

fn parseKey(text: []const u8) ?Key {
    var key = Key{ .first = 1 };
    var endpoints = std.mem.splitScalar(u8, text, ',');
    const first = endpoints.next().?;
    const last = endpoints.next();
    if (endpoints.next() != null) return null;
    const parts = [_]?[]const u8{ first, last };
    for (parts, 0..) |part, end| if (part) |value| {
        var i: usize = 0;
        while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
        const field = std.fmt.parseInt(usize, value[0..i], 10) catch return null;
        if (field == 0) return null;
        if (end == 0) key.first = field else key.last = field;
        if (i < value.len and value[i] == '.') {
            i += 1;
            const start = i;
            while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
            const ch = std.fmt.parseInt(usize, value[start..i], 10) catch return null;
            if (end == 0) {
                if (ch == 0) return null;
                key.first_char = ch;
            } else key.last_char = ch;
        }
        for (value[i..]) |flag| {
            if (!setFlag(&key.flags, flag)) return null;
            key.own_flags = true;
        }
    };
    return key;
}

fn isBlank(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn fieldStart(line: []const u8, field: usize, delimiter: ?u8) usize {
    var current: usize = 1;
    var pos: usize = 0;
    while (current < field and pos < line.len) : (current += 1) {
        if (delimiter) |d| {
            while (pos < line.len and line[pos] != d) pos += 1;
            if (pos < line.len) pos += 1;
        } else {
            while (pos < line.len and isBlank(line[pos])) pos += 1;
            while (pos < line.len and !isBlank(line[pos])) pos += 1;
        }
    }
    return pos;
}

fn keyText(line: []const u8, key: Key, delimiter: ?u8, flags: Flags) []const u8 {
    var start = fieldStart(line, key.first, delimiter);
    if (flags.blank) while (start < line.len and isBlank(line[start])) {
        start += 1;
    };
    start = @min(line.len, start +| (key.first_char - 1));
    var end = line.len;
    if (key.last != std.math.maxInt(usize)) {
        end = fieldStart(line, key.last, delimiter);
        if (key.last_char > 0) {
            if (flags.blank) while (end < line.len and isBlank(line[end])) {
                end += 1;
            };
            end = @min(line.len, end +| key.last_char);
        } else if (delimiter) |d| {
            while (end < line.len and line[end] != d) end += 1;
        } else {
            while (end < line.len and isBlank(line[end])) end += 1;
            while (end < line.len and !isBlank(line[end])) end += 1;
        }
    }
    return line[start..@max(start, end)];
}

// ---------- numeric comparisons ----------
const Number = struct { negative: bool, integer: []const u8, fraction: []const u8, end: usize };

// reusable per-operand scratch (slot 0 = left, 1 = right): no allocation per comparison
var scratch: [2][]u8 = .{ &.{}, &.{} };
fn scratchFor(slot: usize, n: usize) []u8 {
    if (scratch[slot].len < n) {
        if (scratch[slot].len > 0) u.alloc.free(scratch[slot]);
        scratch[slot] = u.alloc.alloc(u8, @max(n, 256, scratch[slot].len *| 2)) catch @panic("oom");
    }
    return scratch[slot];
}
fn zscratch(slot: usize, text: []const u8) [*:0]const u8 {
    const b = scratchFor(slot, text.len + 1);
    @memcpy(b[0..text.len], text);
    b[text.len] = 0;
    return @ptrCast(b.ptr);
}

fn parseNumber(text: []const u8, thousands: bool, slot: usize) Number {
    var i: usize = 0;
    while (i < text.len and isBlank(text[i])) i += 1;
    var negative = false;
    if (i < text.len and text[i] == '-') {
        negative = true;
        i += 1;
    }
    const ds = i;
    var j0 = i;
    var commas: usize = 0;
    while (j0 < text.len and (std.ascii.isDigit(text[j0]) or (thousands and text[j0] == ',' and j0 > ds))) : (j0 += 1) {
        commas += @intFromBool(text[j0] == ',');
    }
    var digits: []const u8 = text[ds..j0];
    if (commas > 0) { // thousands separators present: copy digits without them
        const buf = scratchFor(slot, j0 - ds);
        var n: usize = 0;
        for (digits) |ch| if (ch != ',') {
            buf[n] = ch;
            n += 1;
        };
        digits = buf[0..n];
    }
    i = j0;
    var integer: []const u8 = digits;
    while (integer.len > 0 and integer[0] == '0') integer = integer[1..];
    var fraction: []const u8 = "";
    if (i < text.len and text[i] == '.') {
        const fs = i + 1;
        var j = fs;
        while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
        fraction = std.mem.trimEnd(u8, text[fs..j], "0");
        i = j;
    }
    if (integer.len == 0 and fraction.len == 0) negative = false;
    return .{ .negative = negative, .integer = integer, .fraction = fraction, .end = i };
}

fn cmpNumbers(x: Number, y: Number) std.math.Order {
    if (x.negative != y.negative) return if (x.negative) .lt else .gt;
    var order = std.math.order(x.integer.len, y.integer.len);
    if (order == .eq) order = std.mem.order(u8, x.integer, y.integer);
    if (order == .eq) {
        for (0..@max(x.fraction.len, y.fraction.len)) |i| {
            order = std.math.order(if (i < x.fraction.len) x.fraction[i] else @as(u8, '0'), if (i < y.fraction.len) y.fraction[i] else @as(u8, '0'));
            if (order != .eq) break;
        }
    }
    return if (x.negative) order.invert() else order;
}

fn numeric(a: []const u8, b: []const u8) std.math.Order {
    return cmpNumbers(parseNumber(a, false, 0), parseNumber(b, false, 1));
}

fn suffixRank(ch: u8) ?u8 {
    return switch (ch) {
        'K', 'k' => 1,
        'M' => 2,
        'G' => 3,
        'T' => 4,
        'P' => 5,
        'E' => 6,
        'Z' => 7,
        'Y' => 8,
        'R' => 9,
        'Q' => 10,
        else => null,
    };
}

fn human(a: []const u8, b: []const u8) std.math.Order {
    const x = parseNumber(a, true, 0);
    const y = parseNumber(b, true, 1);
    const xr: u8 = if (x.end < a.len) (suffixRank(a[x.end]) orelse 0) else 0;
    const yr: u8 = if (y.end < b.len) (suffixRank(b[y.end]) orelse 0) else 0;
    if (x.negative != y.negative) return if (x.negative) .lt else .gt;
    // compare by magnitude: suffix first, then the number
    var order = std.math.order(xr, yr);
    if (order == .eq) order = cmpNumbers(.{ .negative = false, .integer = x.integer, .fraction = x.fraction, .end = 0 }, .{ .negative = false, .integer = y.integer, .fraction = y.fraction, .end = 0 });
    return if (x.negative) order.invert() else order;
}

fn general(a: []const u8, b: []const u8) std.math.Order {
    var ea: [*c]u8 = undefined;
    var eb: [*c]u8 = undefined;
    const za = zscratch(0, std.mem.trimStart(u8, a, " \t"));
    const zb = zscratch(1, std.mem.trimStart(u8, b, " \t"));
    const x = c.strtod(za, &ea);
    const y = c.strtod(zb, &eb);
    const xv = ea != @as([*c]u8, @ptrCast(@constCast(za)));
    const yv = eb != @as([*c]u8, @ptrCast(@constCast(zb)));
    // non-numbers sort before numbers; NaN sorts before real numbers
    if (!xv or !yv) return if (!xv and !yv) .eq else if (!xv) .lt else .gt;
    const xn = std.math.isNan(x);
    const yn = std.math.isNan(y);
    if (xn or yn) return if (xn and yn) .eq else if (xn) .lt else .gt;
    return std.math.order(x, y);
}

fn monthVal(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and isBlank(s[i])) i += 1;
    const names = [_][]const u8{ "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" };
    if (s.len - i < 3) return 0;
    var up: [3]u8 = undefined;
    for (0..3) |k| up[k] = std.ascii.toUpper(s[i + k]);
    for (names, 0..) |nm, k| if (std.mem.eql(u8, nm, &up)) return @intCast(k + 1);
    return 0;
}

fn randomKey(ctx: Context, text: []const u8) [16]u8 {
    var h = std.crypto.hash.Md5.init(.{});
    h.update(&ctx.salt);
    h.update(text);
    var out: [16]u8 = undefined;
    h.final(&out);
    return out;
}

fn nextChar(text: []const u8, index: *usize, flags: Flags) ?u8 {
    while (index.* < text.len) {
        const byte = text[index.*];
        index.* += 1;
        if (flags.dictionary and !std.ascii.isAlphanumeric(byte) and !isBlank(byte)) continue;
        if (flags.nonprinting and (byte < 32 or byte > 126)) continue;
        return if (flags.fold) std.ascii.toUpper(byte) else byte;
    }
    return null;
}

fn compareText(ctx: Context, a: []const u8, b: []const u8, flags: Flags) std.math.Order {
    var order: std.math.Order = .eq;
    if (flags.numeric) {
        order = numeric(a, b);
    } else if (flags.general) {
        order = general(a, b);
    } else if (flags.human) {
        order = human(a, b);
    } else if (flags.month) {
        order = std.math.order(monthVal(a), monthVal(b));
    } else if (flags.version) {
        order = u.fileverCmp(a, b);
    } else if (flags.random) {
        if (std.mem.eql(u8, a, b)) {
            order = .eq;
        } else order = std.mem.order(u8, &randomKey(ctx, a), &randomKey(ctx, b));
    } else {
        var ai: usize = 0;
        var bi: usize = 0;
        const left = if (flags.blank) std.mem.trimStart(u8, a, " \t") else a;
        const right = if (flags.blank) std.mem.trimStart(u8, b, " \t") else b;
        if (!flags.dictionary and !flags.nonprinting and !flags.fold) {
            order = mem.order(left, right);
        } else while (true) {
            const x = nextChar(left, &ai, flags);
            const y = nextChar(right, &bi, flags);
            if (x == null or y == null) {
                order = if (x == null) (if (y == null) .eq else .lt) else .gt;
                break;
            }
            order = std.math.order(x.?, y.?);
            if (order != .eq) break;
        }
    }
    return if (flags.reverse) order.invert() else order;
}

fn keyFlags(ctx: Context, key: Key) Flags {
    return if (key.own_flags and key.flags.any()) key.flags else ctx.flags;
}

/// A line and the leading part of its first key as an integer: rank(a) < rank(b) implies that a
/// sorts before b, so most comparisons never touch the text. Equal ranks decide nothing.
const Line = struct {
    ptr: [*]const u8,
    rank: u32,
    // Without keys the length of the line. Otherwise where the first key is: its offset and,
    // in the upper half, its length. `far` if that does not fit.
    span: u32,

    const far = std.math.maxInt(u32);
    var delim: u8 = '\n';
    var keyed = false;
    /// No keys and no options but -r: the order is that of the bytes.
    var plain = false;

    fn init(line: []const u8, ctx: Context) Line {
        const flags = if (keyed) keyFlags(ctx, ctx.keys[0]) else ctx.flags;
        const key = if (keyed) keyText(line, ctx.keys[0], ctx.delimiter, flags) else line;
        const at = @intFromPtr(key.ptr) - @intFromPtr(line.ptr);
        return .{
            .ptr = line.ptr,
            .rank = rankOf(ctx, key, flags),
            .span = if (!keyed) @intCast(@min(line.len, far)) else if (at < 0xffff and key.len < 0xffff) @intCast(key.len << 16 | at) else far,
        };
    }
    /// Input without a final delimiter needs one behind it for this.
    fn text(self: Line) []const u8 {
        if (!keyed and self.span != far) return self.ptr[0..self.span];
        var n: usize = if (keyed) 0 else far;
        const V = @Vector(16, u8);
        while (true) : (n += 16) {
            // stay within the page: the input may end anywhere
            if (@intFromPtr(self.ptr + n) & 4095 > 4096 - 16) {
                for (self.ptr[n..][0..16], 0..) |ch, k| if (ch == delim) return self.ptr[0 .. n + k];
                continue;
            }
            const v: V = self.ptr[n..][0..16].*;
            const hit: u16 = @bitCast(v == @as(V, @splat(delim)));
            if (hit != 0) return self.ptr[0 .. n + @ctz(hit)];
        }
    }
    fn firstKey(self: Line, ctx: Context, flags: Flags) []const u8 {
        if (self.span == far) return keyText(self.text(), ctx.keys[0], ctx.delimiter, flags);
        return self.ptr[self.span & 0xffff ..][0 .. self.span >> 16];
    }
};

fn rankOf(ctx: Context, key0: []const u8, flags: Flags) u32 {
    var key = key0;
    var rank: u32 = 0;
    if (flags.numeric or flags.human and !flags.general) {
        // sign, unit (-h only), number of integer digits, first digits
        const human_ = !flags.numeric;
        const n = parseNumber(key, human_, 0);
        const long = n.integer.len >= 127;
        if (human_ and n.end < key.len) rank = suffixRank(key[n.end]) orelse 0;
        rank = rank << 7 | @as(u32, @intCast(@min(n.integer.len, 127)));
        for (0..@as(usize, if (human_) 5 else 6)) |i| {
            const digit = if (long) '0' else if (i < n.integer.len) n.integer[i] else if (i - n.integer.len < n.fraction.len) n.fraction[i - n.integer.len] else '0';
            rank = rank << 4 | (digit - '0');
        }
        rank = if (n.negative) 0x7fffffff - rank else 0x80000000 | rank;
    } else if (flags.general) {
        // rounding to f32 keeps the order; texts that are not numbers and NaN come first
        var end: [*c]u8 = undefined;
        const z = zscratch(0, std.mem.trimStart(u8, key, " \t"));
        const x = c.strtod(z, &end);
        if (end == @as([*c]u8, @ptrCast(@constCast(z)))) {
            rank = 0;
        } else if (std.math.isNan(x)) {
            rank = 1;
        } else {
            const bits: u32 = @bitCast(@as(f32, @floatCast(x)) + 0.0); // no -0
            rank = if (bits >> 31 != 0) ~bits else bits | 1 << 31;
        }
    } else if (flags.month) {
        rank = monthVal(key);
    } else if (flags.version) {
        return 0;
    } else if (flags.random) {
        rank = std.mem.readInt(u32, randomKey(ctx, key)[0..4], .big);
    } else if (flags.dictionary or flags.nonprinting or flags.fold) {
        if (flags.blank) key = std.mem.trimStart(u8, key, " \t");
        var at: usize = 0;
        for (0..4) |_| rank = rank << 8 | (nextChar(key, &at, flags) orelse 0);
    } else {
        if (flags.blank) key = std.mem.trimStart(u8, key, " \t");
        for (0..4) |i| rank = rank << 8 | (if (i < key.len) key[i] else 0);
    }
    return if (flags.reverse) ~rank else rank;
}

fn lessLine(ctx: Context, a: Line, b: Line) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    if (Line.plain) {
        const order = mem.order(a.text(), b.text());
        return if (ctx.flags.reverse) order == .gt else order == .lt;
    }
    if (Line.keyed) {
        const flags = keyFlags(ctx, ctx.keys[0]);
        const order = compareText(ctx, a.firstKey(ctx, flags), b.firstKey(ctx, flags), flags);
        if (order != .eq) return order == .lt;
        return compareFrom(ctx, 1, a.text(), b.text(), true) == .lt;
    }
    return compare(ctx, a.text(), b.text(), true) == .lt;
}

fn compare(ctx: Context, a: []const u8, b: []const u8, fallback: bool) std.math.Order {
    return compareFrom(ctx, 0, a, b, fallback);
}
/// Compare from key number `skip` on; the ones before are known to be equal.
fn compareFrom(ctx: Context, skip: usize, a: []const u8, b: []const u8, fallback: bool) std.math.Order {
    if (ctx.keys.len == 0) {
        const order = compareText(ctx, a, b, ctx.flags);
        if (order != .eq) return order;
    } else for (ctx.keys[skip..]) |key| {
        const flags = keyFlags(ctx, key);
        const order = compareText(ctx, keyText(a, key, ctx.delimiter, flags), keyText(b, key, ctx.delimiter, flags), flags);
        if (order != .eq) return order;
    }
    if (!fallback or ctx.stable or ctx.unique) return .eq;
    const order = mem.order(a, b);
    return if (ctx.flags.reverse) order.invert() else order;
}

// ---------- input that does not fit into memory: sorted runs in a temporary file, then merged ----------
/// Memory per line besides its text: a Line, and half of one while sorting.
const line_cost = 3 * @sizeOf(Line) / 2;

fn openInput(name: []const u8) i32 {
    if (u.same(name, "-")) return 0;
    const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0);
    if (!u.ok(rc)) bulk.fatal("cannot read: {s}: {s}", .{ name, u.strerr(u.errno(rc)) });
    return @intCast(rc);
}
fn failedRead(name: []const u8, e: linux.E) noreturn {
    bulk.fatal("read failed: {s}: {s}", .{ name, u.strerr(e) });
}

/// Where sorted lines go.
const Out = struct {
    fd: i32,
    name: ?[]const u8 = null, // for messages; null: temporary
    unique: bool,
    ctx: Context,
    buf: u.Vec(u8),
    total: u64 = 0,
    any: bool = false,
    previous: u.Vec(u8),

    fn init(fd: i32, name: ?[]const u8, ctx: Context) Out {
        var o = Out{ .fd = fd, .name = name, .unique = ctx.unique, .ctx = ctx, .buf = .init(u.alloc), .previous = .init(u.alloc) };
        o.buf.reserve(1 << 16);
        return o;
    }
    fn put(self: *Out, line: []const u8) void {
        if (self.unique) {
            if (self.any and compare(self.ctx, self.previous.items, line, false) == .eq) return;
            self.any = true;
            self.previous.items.len = 0;
            self.previous.pushSlice(line);
        }
        if (self.buf.items.len + line.len >= 1 << 16) {
            self.flush();
            if (line.len >= 1 << 16) self.write(line) else self.buf.pushSlice(line);
        } else self.buf.pushSlice(line);
        self.buf.push(Line.delim);
    }
    fn write(self: *Out, data: []const u8) void {
        var n: usize = 0;
        while (n < data.len) {
            const rc = linux.write(self.fd, data.ptr + n, data.len - n);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) bulk.fatal("write failed: {s}: {s}", .{ self.name orelse "temporary file", u.strerr(u.errno(rc)) });
            n += rc;
        }
        self.total += data.len;
    }
    fn flush(self: *Out) void {
        self.write(self.buf.items);
        self.buf.items.len = 0;
    }
};

const Run = struct { at: u64, end: u64 };
/// Temporary storage for runs; the file appears with the first one.
const Runs = struct {
    dir: ?[]const u8,
    ctx: Context,
    limit: usize,
    fan: usize, // how many are merged at a time
    out: ?Out = null,
    list: u.Vec(Run),

    fn begin(self: *Runs) *Out {
        if (self.out == null) self.out = .init(bulk.tempFile(self.dir), null, self.ctx);
        self.list.push(.{ .at = self.out.?.total, .end = 0 });
        self.out.?.any = false;
        return &self.out.?;
    }
    fn end(self: *Runs) void {
        self.out.?.flush();
        self.list.items[self.list.items.len - 1].end = self.out.?.total;
    }
    fn merge(self: *Runs, dest: *Out) void {
        var from: usize = 0;
        while (self.list.items.len - from > self.fan) {
            // one round, in groups of neighbours: equal lines stay in order
            const n = self.list.items.len;
            while (from < n) {
                const k = @min(self.fan, n - from);
                const to = self.begin();
                self.mergeSome(self.list.items[from..][0..k], to);
                self.end();
                from += k;
            }
        }
        self.mergeSome(self.list.items[from..], dest);
    }
    fn mergeSome(self: *Runs, runs: []const Run, dest: *Out) void {
        const streams = u.alloc.alloc(Stream, runs.len) catch bulk.exhausted();
        defer u.alloc.free(streams);
        for (streams, runs) |*st, x| st.* = .{ .fd = self.out.?.fd, .name = "temporary file", .at = x.at, .left = x.end - x.at };
        mergeStreams(self.ctx, streams, dest, self.limit);
    }
};

/// The lines of one sorted input.
const Stream = struct {
    fd: i32,
    name: []const u8,
    at: u64 = 0,
    left: ?u64 = null, // of a run in the temporary file; null: a file of its own, to be closed
    buf: []u8 = &.{},
    lo: usize = 0,
    hi: usize = 0,
    eof: bool = false,
    line: []const u8 = "",
    head: Line = undefined,

    /// `line` and `head` are valid until the next call.
    fn next(self: *Stream, ctx: Context) bool {
        var from = self.lo;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, self.buf[0..self.hi], from, Line.delim)) |k| {
                self.line = self.buf[self.lo..k];
                self.head = .init(self.line, ctx);
                self.lo = k + 1;
                return true;
            }
            if (self.eof) {
                u.alloc.free(self.buf);
                self.buf = &.{};
                return false;
            }
            const have = self.hi - self.lo;
            u.move(u8, self.buf, self.buf[self.lo..self.hi]);
            self.lo = 0;
            self.hi = have;
            from = have;
            if (have + 1 >= self.buf.len) self.buf = u.alloc.realloc(self.buf, self.buf.len *| 2) catch bulk.exhausted();
            var room = self.buf[have .. self.buf.len - 1];
            if (self.left) |x| room = room[0..@intCast(@min(room.len, x))];
            const rc = if (self.left == null) linux.read(self.fd, room.ptr, room.len) else linux.pread(self.fd, room.ptr, room.len, @intCast(self.at));
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) failedRead(self.name, u.errno(rc));
            self.at += rc;
            self.hi += rc;
            if (self.left) |*x| x.* -= rc;
            if (rc == 0) {
                self.eof = true;
                if (self.left == null and self.fd != 0) _ = linux.close(self.fd);
                if (have > 0) { // the last line without an end
                    self.buf[have] = Line.delim;
                    self.hi += 1;
                }
            }
        }
    }
};

/// Of equal lines the one of the earlier stream comes first.
fn mergeStreams(ctx: Context, streams: []Stream, dest: *Out, limit: usize) void {
    const Heap = struct {
        s: []Stream,
        h: []u32,
        n: usize = 0,
        ctx: Context,
        fn before(self: *@This(), a: u32, b: u32) bool {
            return if (a < b) !lessLine(self.ctx, self.s[b].head, self.s[a].head) else lessLine(self.ctx, self.s[a].head, self.s[b].head);
        }
        fn sink(self: *@This(), from: usize) void {
            var i = from;
            const x = self.h[i];
            while (true) {
                var k = 2 * i + 1;
                if (k >= self.n) break;
                if (k + 1 < self.n and self.before(self.h[k + 1], self.h[k])) k += 1;
                if (self.before(x, self.h[k])) break;
                self.h[i] = self.h[k];
                i = k;
            }
            self.h[i] = x;
        }
    };
    var heap = Heap{ .s = streams, .h = u.alloc.alloc(u32, streams.len) catch bulk.exhausted(), .ctx = ctx };
    defer u.alloc.free(heap.h);
    const each = std.math.clamp(limit / (streams.len + 1), 16 << 10, 1 << 20);
    for (streams, 0..) |*s, i| {
        s.buf = u.alloc.alloc(u8, each) catch bulk.exhausted();
        if (s.next(ctx)) {
            heap.h[heap.n] = @intCast(i);
            heap.n += 1;
        }
    }
    var i = heap.n / 2;
    while (i > 0) {
        i -= 1;
        heap.sink(i);
    }
    while (heap.n > 0) {
        const s = &streams[heap.h[0]];
        dest.put(s.line);
        if (!s.next(ctx)) {
            heap.n -= 1;
            heap.h[0] = heap.h[heap.n];
        }
        if (heap.n > 1) heap.sink(0);
    }
}

/// Reads the files one after the other into a buffer of limited size.
const Loader = struct {
    files: []const []const u8,
    limit: usize,
    fd: ?i32 = null,
    buf: []u8 = &.{},
    len: usize = 0,
    lines: usize = 0, // complete ones in the buffer

    /// False: there is more, and it does not fit.
    fn load(self: *Loader) bool {
        while (true) {
            if (self.lines > 0 and self.len +| self.lines *| line_cost >= self.limit) return false;
            const fd = self.fd orelse f: {
                if (self.files.len == 0) return true;
                const fd = openInput(self.files[0]);
                self.fd = fd;
                if (u.statFd(fd)) |st| if (st.mode & linux.S.IFMT == linux.S.IFREG and st.size > 0) {
                    const want: usize = @intCast(@min(st.size +| self.len +| 2, self.limit));
                    if (want > self.buf.len) _ = self.grow(want);
                };
                break :f fd;
            };
            if (self.buf.len - self.len < 2) { // one for a missing line end
                const twice = @max(self.buf.len *| 2, 1 << 16);
                if (!(self.buf.len < self.limit and self.grow(bulk.larger(self.buf.len, self.limit))) and !self.grow(twice)) {
                    if (self.lines > 0) return false;
                    bulk.exhausted();
                }
            }
            const rc = linux.read(fd, self.buf.ptr + self.len, @min(self.buf.len - self.len - 1, 256 << 10));
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) failedRead(self.files[0], u.errno(rc));
            self.lines += mem.count(self.buf[self.len..][0..rc], Line.delim);
            self.len += rc;
            if (rc > 0) continue;
            if (self.len > 0 and self.buf[self.len - 1] != Line.delim) {
                self.buf[self.len] = Line.delim;
                self.len += 1;
                self.lines += 1;
            }
            if (fd != 0) _ = linux.close(fd);
            self.fd = null;
            self.files = self.files[1..];
        }
    }
    fn grow(self: *Loader, size: usize) bool {
        self.buf = u.alloc.realloc(self.buf, size) catch return false;
        return true;
    }
    /// The complete lines, sorted.
    fn sorted(self: *Loader, lines: *u.Vec(Line), ctx: Context) []Line {
        lines.items.len = 0;
        if (lines.cap < self.lines) { // growing would keep the old block
            lines.deinit();
            lines.* = .init(u.alloc);
            lines.reserveExact(self.lines + self.lines / 8);
        }
        var start: usize = 0;
        for (0..self.lines) |_| {
            const at = std.mem.indexOfScalarPos(u8, self.buf[0..self.len], start, Line.delim).?;
            lines.push(.init(self.buf[start..at], ctx));
            start = at + 1;
        }
        mergeSort(Line, lines.items, ctx, lessLine);
        return lines.items;
    }
    /// Forget the complete lines.
    fn drop(self: *Loader) void {
        const rest = if (std.mem.lastIndexOfScalar(u8, self.buf[0..self.len], Line.delim)) |k| self.buf[k + 1 .. self.len] else return;
        u.move(u8, self.buf, rest);
        self.len = rest.len;
        self.lines = 0;
    }
};

fn openOutput(name: ?[]const u8, ctx: Context) Out {
    const n = name orelse return .init(1, "standard output", ctx);
    const rc = u.open(u.zstr(n), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666);
    if (!u.ok(rc)) bulk.fatal("open failed: {s}: {s}", .{ n, u.strerr(u.errno(rc)) });
    return .init(@intCast(rc), n, ctx);
}

/// SIZE of -S: KiB unless there is a unit; % is of the physical memory.
fn parseSize(text: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    const n = std.fmt.parseInt(u64, text[0..i], 10) catch return null;
    const unit: u8 = if (i == text.len) 'K' else if (i + 1 == text.len) text[i] else return null;
    const bytes = switch (unit) {
        'b' => n,
        '%' => p: {
            var si: linux.Sysinfo = undefined;
            _ = linux.sysinfo(&si);
            break :p @as(u64, si.totalram) * si.mem_unit / 100 *| n;
        },
        else => if (std.mem.indexOfScalar(u8, "KMGTPE", if (unit == 'k') 'K' else unit)) |p| n *| (@as(u64, 1024) << @intCast(10 * p)) else return null,
    };
    return @intCast(std.math.clamp(bytes, 64 << 10, if (@sizeOf(usize) == 4) 1 << 30 else 1 << 50));
}

pub fn run(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "ignore-leading-blanks", .key = 'b' },
        .{ .name = "dictionary-order", .key = 'd' },
        .{ .name = "ignore-case", .key = 'f' },
        .{ .name = "general-numeric-sort", .key = 'g' },
        .{ .name = "human-numeric-sort", .key = 'h' },
        .{ .name = "ignore-nonprinting", .key = 'i' },
        .{ .name = "month-sort", .key = 'M' },
        .{ .name = "numeric-sort", .key = 'n' },
        .{ .name = "random-sort", .key = 'R' },
        .{ .name = "reverse", .key = 'r' },
        .{ .name = "version-sort", .key = 'V' },
        .{ .name = "sort", .key = 130, .arg = .req },
        .{ .name = "check", .key = 137, .arg = .opt },
        .{ .key = 'c' },
        .{ .key = 'C' },
        .{ .name = "merge", .key = 'm' },
        .{ .name = "output", .key = 'o', .arg = .req },
        .{ .name = "stable", .key = 's' },
        .{ .name = "buffer-size", .key = 'S', .arg = .req },
        .{ .name = "field-separator", .key = 't', .arg = .req },
        .{ .name = "temporary-directory", .key = 'T', .arg = .req },
        .{ .name = "unique", .key = 'u' },
        .{ .name = "zero-terminated", .key = 'z' },
        .{ .name = "key", .key = 'k', .arg = .req },
        .{ .name = "parallel", .key = 131, .arg = .req },
        .{ .name = "batch-size", .key = 132, .arg = .req },
        .{ .name = "compress-program", .key = 133, .arg = .req },
        .{ .name = "debug", .key = 134 },
        .{ .name = "files0-from", .key = 135, .arg = .req },
        .{ .name = "random-source", .key = 136, .arg = .req },
        .{ .name = "help", .key = 200 },
        .{ .name = "version", .key = 201 },
    };
    var ctx = Context{ .flags = .{}, .keys = &.{}, .delimiter = null, .stable = false, .unique = false, .salt = [_]u8{0} ** 16 };
    var keys = u.Vec(Key).init(u.alloc);
    var output: ?[]const u8 = null;
    var rec_delim: u8 = '\n';
    var check: u8 = 0;
    var merge = false; // 'c' diagnose, 'C' quiet
    var size: ?usize = null;
    var temp_dir: ?[]const u8 = null;
    var batch: usize = 512;
    bulk.trouble = 2;
    var files0: ?[]const u8 = null;
    var random_source: ?[]const u8 = null;
    var p = g.Parser.init("sort", args, &opts);
    while (p.next() catch return 2) |it| {
        switch (it.key) {
            'b', 'd', 'f', 'g', 'h', 'i', 'M', 'n', 'R', 'r', 'V' => _ = setFlag(&ctx.flags, it.key),
            130 => {
                const v = it.val.?;
                const m = [_]struct { n: []const u8, f: u8 }{ .{ .n = "general-numeric", .f = 'g' }, .{ .n = "human-numeric", .f = 'h' }, .{ .n = "month", .f = 'M' }, .{ .n = "numeric", .f = 'n' }, .{ .n = "random", .f = 'R' }, .{ .n = "version", .f = 'V' } };
                var ok = false;
                for (m) |e| if (std.mem.eql(u8, e.n, v)) {
                    _ = setFlag(&ctx.flags, e.f);
                    ok = true;
                };
                if (!ok) {
                    u.errf("sort: invalid argument '{s}' for '--sort'\nValid arguments are:\n  - 'general-numeric', 'g'\n  - 'human-numeric', 'h'\n  - 'month', 'M'\n  - 'numeric', 'n'\n  - 'random', 'R'\n  - 'version', 'V'\nTry 'sort --help' for more information.\n", .{v});
                    return 2;
                }
            },
            'c', 137 => {
                if (it.val) |v| {
                    if (std.mem.eql(u8, v, "quiet") or std.mem.eql(u8, v, "silent")) check = 'C' else if (std.mem.eql(u8, v, "diagnose-first")) check = 'c' else {
                        u.errf("sort: invalid argument '{s}' for '--check'\n", .{v});
                        return 2;
                    }
                } else check = 'c';
            },
            'C' => check = 'C',
            'm' => merge = true,
            'S' => size = parseSize(it.val.?) orelse {
                u.errf("sort: invalid -S argument '{s}'\n", .{it.val.?});
                return 2;
            },
            'T' => temp_dir = temp_dir orelse it.val.?,
            132 => {
                batch = std.fmt.parseInt(usize, it.val.?, 10) catch 0;
                if (batch < 2) {
                    u.errf("sort: invalid --batch-size argument '{s}'\nsort: minimum --batch-size argument is '2'\n", .{it.val.?});
                    return 2;
                }
            },
            131, 133, 134 => {},
            'o' => output = it.val,
            's' => ctx.stable = true,
            't' => {
                const v = it.val.?;
                if (v.len == 2 and v[0] == '\\' and v[1] == '0') {
                    ctx.delimiter = 0;
                } else if (v.len != 1) {
                    u.errf("sort: multi-character tab '{s}'\n", .{v});
                    return 2;
                } else ctx.delimiter = v[0];
            },
            'u' => ctx.unique = true,
            'z' => rec_delim = 0,
            'k' => keys.push(parseKey(it.val.?) orelse {
                u.errf("sort: invalid number at field start: invalid count at start of '{s}'\n", .{it.val.?});
                return 2;
            }),
            135 => files0 = it.val,
            136 => random_source = it.val,
            200 => {
                u.out("Usage: sort [OPTION]... [FILE]...\nWrite sorted concatenation of all FILE(s) to standard output.\n\n  -S, --buffer-size=SIZE         memory to use (a quarter of what is available)\n  -T, --temporary-directory=DIR  for what does not fit into it ($TMPDIR or /tmp)\n");
                return 0;
            },
            201 => {
                u.out("sort (cmdbox)\n");
                return 0;
            },
            else => {},
        }
    }
    ctx.keys = keys.items;
    if (ctx.flags.random) {
        if (random_source) |rs| {
            const d = input.read(rs, false) orelse return 2;
            for (d[0..@min(16, d.len)], 0..) |b, i| ctx.salt[i] = b;
        } else _ = linux.getrandom(&ctx.salt, ctx.salt.len, 0);
    }
    var files = p.operands;
    if (files0) |f0| {
        if (files.items.len > 0) {
            u.errf("sort: extra operand '{s}' not allowed with --files0-from\n", .{files.items[0]});
            return 2;
        }
        const d = (if (std.mem.eql(u8, f0, "-")) input.readFd(0) else input.read(f0, false)) orelse return 2;
        var it = std.mem.splitScalar(u8, d, 0);
        while (it.next()) |nm| if (nm.len > 0) files.push(nm);
    }
    if (files.items.len == 0) files.push("-");
    Line.delim = rec_delim;
    Line.keyed = keys.items.len > 0;
    var bare = ctx.flags;
    bare.reverse = false;
    Line.plain = !Line.keyed and !bare.any();
    if (check != 0) {
        if (files.items.len > 1) {
            u.errf("sort: extra operand '{s}' not allowed with -{c}\n", .{ files.items[1], check });
            return 2;
        }
        const name = files.items[0];
        var in = Stream{ .fd = openInput(name), .name = name, .buf = u.alloc.alloc(u8, 1 << 17) catch bulk.exhausted() };
        var previous = u.Vec(u8).init(u.alloc);
        var n: u64 = 0;
        while (in.next(ctx)) {
            n += 1;
            if (n > 1) {
                const order = compare(ctx, previous.items, in.line, true);
                if (order == .gt or (ctx.unique and order == .eq)) {
                    if (check == 'c') u.errf("sort: {s}:{d}: disorder: {s}\n", .{ name, n, in.line });
                    return 1;
                }
            }
            previous.items.len = 0;
            previous.pushSlice(in.line);
        }
        return 0;
    }
    const limit = size orelse bulk.budget();
    var runs = Runs{ .dir = temp_dir, .ctx = ctx, .limit = limit, .fan = @min(batch, std.math.clamp(limit / (16 << 10), 16, 512)), .list = .init(u.alloc) };
    var dest: Out = undefined;
    if (merge) {
        // the inputs are sorted already
        const target = if (output) |o| u.stat(o, true) else null;
        var direct = files.items.len <= runs.fan;
        if (target) |t| for (files.items) |name| {
            const st = (if (u.same(name, "-")) u.statFd(0) else u.stat(name, true)) orelse continue;
            if (st.ino == t.ino and st.dev == t.dev) direct = false; // it would be overwritten while it is read
        };
        const streams = u.alloc.alloc(Stream, @min(runs.fan, files.items.len)) catch bulk.exhausted();
        var from: usize = 0;
        while (from < files.items.len) {
            const some = files.items[from..][0..@min(streams.len, files.items.len - from)];
            for (some, streams[0..some.len]) |name, *st| st.* = .{ .fd = openInput(name), .name = name };
            if (direct) dest = openOutput(output, ctx);
            mergeStreams(ctx, streams[0..some.len], if (direct) &dest else runs.begin(), limit);
            if (!direct) runs.end();
            from += some.len;
        }
        if (!direct) {
            dest = openOutput(output, ctx);
            runs.merge(&dest);
        }
    } else {
        var in = Loader{ .files = files.items, .limit = limit };
        var lines = u.Vec(Line).init(u.alloc);
        while (true) {
            const all = in.load();
            const part = in.sorted(&lines, ctx);
            const direct = all and runs.out == null;
            if (direct) dest = openOutput(output, ctx);
            const to = if (direct) &dest else runs.begin();
            for (part) |line| to.put(line.text());
            if (direct) break;
            runs.end();
            in.drop();
            if (!all) continue;
            lines.deinit();
            u.alloc.free(in.buf);
            dest = openOutput(output, ctx);
            runs.merge(&dest);
            break;
        }
    }
    dest.flush();
    if (dest.fd != 1) _ = linux.close(dest.fd);
    return 0;
}

/// u.sort() with code of its own for the type, which is a quarter faster here.
fn mergeSort(comptime T: type, items: []T, ctx: anytype, comptime less: fn (@TypeOf(ctx), T, T) bool) void {
    const S = struct {
        fn go(a: []T, tmp: []T, cx: @TypeOf(ctx)) void {
            if (a.len < 2) return;
            if (a.len <= 8) {
                for (1..a.len) |i| {
                    const x = a[i];
                    var j = i;
                    while (j > 0 and less(cx, x, a[j - 1])) : (j -= 1) a[j] = a[j - 1];
                    a[j] = x;
                }
                return;
            }
            const mid = a.len / 2;
            go(a[0..mid], tmp, cx);
            go(a[mid..], tmp, cx);
            if (!less(cx, a[mid], a[mid - 1])) return;
            @memcpy(tmp[0..mid], a[0..mid]);
            var i: usize = 0;
            var j = mid;
            var k: usize = 0;
            while (i < mid) : (k += 1) {
                if (j < a.len and less(cx, a[j], tmp[i])) {
                    a[k] = a[j];
                    j += 1;
                } else {
                    a[k] = tmp[i];
                    i += 1;
                }
            }
        }
    };
    if (items.len < 2) return;
    const tmp = u.alloc.alloc(T, items.len / 2) catch @panic("oom");
    defer u.alloc.free(tmp);
    S.go(items, tmp, ctx);
}
