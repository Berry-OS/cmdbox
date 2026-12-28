// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Zstandard (RFC 8878): decoder and encoder. No dictionaries.
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const Xxh = std.hash.XxHash64;
const tables = std.compress.zstd; // code tables and default distributions of the RFC

pub const Error = error{ Corrupt, Truncated, Checksum, Unsupported, WindowTooBig, Io, NotZstd, WrongDict };
pub const Sink = struct {
    ctx: *anyopaque,
    put: *const fn (*anyopaque, []const u8) Error!void,
};
const block_max = 1 << 17;
const magic = 0xFD2FB528;

fn load(comptime T: type, p: [*]const u8) T {
    return std.mem.readInt(T, p[0..@sizeOf(T)], .little);
}
fn highBit(v: anytype) u5 {
    return @intCast(31 - @clz(@as(u32, @intCast(v))));
}

// ---------------------------------------------------------------- input
pub const Source = struct {
    fd: i32 = -1, // -1: all of it is in `buf`
    buf: []u8,
    pos: usize = 0,
    end: usize = 0,
    total: u64 = 0, // bytes taken

    pub fn file(fd: i32) Source {
        return .{ .fd = fd, .buf = u.alloc.alloc(u8, 2 * block_max + 64) catch @panic("oom") };
    }
    /// `data` needs 8 more readable bytes behind it only if they exist: a copy is made at the end.
    pub fn memory(data: []const u8) Source {
        return .{ .buf = @constCast(data), .end = data.len };
    }
    pub fn deinit(self: *Source) void {
        if (self.fd >= 0) u.alloc.free(self.buf);
    }
    /// The next bytes without taking them; fewer than `n` at the end.
    pub fn peek(self: *Source, n: usize) Error![]const u8 {
        if (self.end - self.pos < n and self.fd >= 0) {
            if (self.pos + n > self.buf.len - 64) {
                u.move(u8, self.buf[0 .. self.end - self.pos], self.buf[self.pos..self.end]);
                self.end -= self.pos;
                self.pos = 0;
            }
            while (self.end - self.pos < n) {
                const rc = linux.read(self.fd, self.buf.ptr + self.end, self.buf.len - 64 - self.end);
                if (u.errno(rc) == .INTR) continue;
                if (!u.ok(rc)) return error.Io;
                if (rc == 0) break;
                self.end += rc;
            }
        }
        return self.buf[self.pos..@min(self.end, self.pos + n)];
    }
    fn take(self: *Source, n: usize) Error![]const u8 {
        const s = try self.peek(n);
        if (s.len < n) return error.Truncated;
        self.pos += n;
        self.total += n;
        return s;
    }
};

// ---------------------------------------------------------------- bits, read from the end
const Back = struct {
    d: []const u8,
    left: isize, // bits not read yet; below zero after reading too many

    fn init(d: []const u8) Error!Back {
        if (d.len == 0 or d[d.len - 1] == 0) return error.Corrupt;
        return .{ .d = d, .left = @intCast(d.len * 8 - 8 + highBit(d[d.len - 1])) };
    }
    inline fn word(self: *const Back, byte: usize) u64 {
        if (byte + 8 <= self.d.len) return load(u64, self.d.ptr + byte);
        var v: u64 = 0;
        for (self.d[@min(byte, self.d.len)..], 0..) |b, i| v |= @as(u64, b) << @intCast(8 * i);
        return v;
    }
    /// Up to 32 bits; missing ones are zero.
    inline fn peek(self: *const Back, n: u6) u32 {
        const at = self.left - n;
        const mask = (@as(u64, 1) << n) - 1;
        if (at >= 0) {
            const p: usize = @intCast(at);
            return @intCast(self.word(p >> 3) >> @intCast(p & 7) & mask);
        }
        if (self.left <= 0) return 0;
        const have = self.word(0) & (@as(u64, 1) << @intCast(self.left)) - 1;
        return @truncate(have << @intCast(-at) & mask);
    }
    inline fn read(self: *Back, n: u6) u32 {
        const v = self.peek(n);
        self.left -= n;
        return v;
    }
};

/// The next bits of a `Back` at the top of a word: at least 57 of them as long as `ok`.
const Top = struct {
    x: u64,
    inline fn ok(left: isize) bool {
        return left >= 64;
    }
    inline fn load64(d: [*]const u8, left: isize) Top {
        const last: usize = @intCast(left - 1);
        return .{ .x = load(u64, d + (last >> 3) - 7) << @intCast(7 - (last & 7)) };
    }
    inline fn take(self: *Top, n: u6) u32 {
        const v: u32 = @truncate(self.x >> 1 >> (63 - n));
        self.x <<= n;
        return v;
    }
};
const V16 = @Vector(16, u8);
/// Copies 16 bytes at a time: up to 15 more than `n` are read and written.
inline fn wild(to: [*]u8, from: [*]const u8, n: usize) void {
    var i: usize = 0;
    while (true) {
        to[i..][0..16].* = @as(V16, from[i..][0..16].*);
        i += 16;
        if (i >= n) break;
    }
}
const slack = 32; // room behind the buffers for that

// ---------------------------------------------------------------- FSE decoding
const Fse = struct {
    const Entry = struct { sym: u8, bits: u8, base: u16 };
    t: [512]Entry = undefined,
    log: u6 = 0,
    ready: bool = false,

    fn build(self: *Fse, norm: []const i16, log: u6) Error!void {
        const size = @as(usize, 1) << @intCast(log);
        var next: [256]u16 = undefined;
        var high = size - 1;
        for (norm, 0..) |n, s| {
            if (n == -1) {
                self.t[high].sym = @intCast(s);
                high -%= 1;
                next[s] = 1;
            } else next[s] = @intCast(@max(n, 0));
        }
        const stride = (size >> 1) + (size >> 3) + 3;
        var pos: usize = 0;
        for (norm, 0..) |n, s| {
            var k: i32 = 0;
            while (k < n) : (k += 1) {
                self.t[pos].sym = @intCast(s);
                pos = (pos + stride) & (size - 1);
                while (high < size and pos > high) pos = (pos + stride) & (size - 1);
            }
        }
        if (pos != 0) return error.Corrupt;
        for (self.t[0..size]) |*e| {
            const x = next[e.sym];
            next[e.sym] += 1;
            e.bits = @intCast(log - highBit(x));
            e.base = @intCast((@as(u32, x) << @intCast(e.bits)) - size);
        }
        self.log = log;
        self.ready = true;
    }
    fn single(self: *Fse, sym: u8) void {
        self.t[0] = .{ .sym = sym, .bits = 0, .base = 0 };
        self.log = 0;
        self.ready = true;
    }
    /// The description of a distribution; returns its size.
    fn read(self: *Fse, d: []const u8, max_sym: usize, max_log: u6) Error!usize {
        var norm: [256]i16 = @splat(0);
        var bit: usize = 0;
        const get = struct {
            fn f(data: []const u8, at: usize) u32 {
                var v: u64 = 0;
                const p = at >> 3;
                for (0..5) |i| if (p + i < data.len) {
                    v |= @as(u64, data[p + i]) << @intCast(8 * i);
                };
                return @truncate(v >> @intCast(at & 7));
            }
        }.f;
        const log: u6 = @intCast((get(d, 0) & 15) + 5);
        bit = 4;
        if (log > max_log) return error.Corrupt;
        var remaining: i32 = (@as(i32, 1) << @intCast(log)) + 1;
        var threshold: i32 = @as(i32, 1) << @intCast(log);
        var nb: usize = log + 1;
        var sym: usize = 0;
        var zero = false;
        while (remaining > 1 and sym <= max_sym) {
            if (zero) {
                while (true) {
                    const r = get(d, bit) & 3;
                    bit += 2;
                    sym += r;
                    if (r != 3) break;
                    if (sym > max_sym) return error.Corrupt;
                }
                if (sym > max_sym) return error.Corrupt;
            }
            const max = 2 * threshold - 1 - remaining;
            const v = get(d, bit);
            var n: i32 = @intCast(v & @as(u32, @intCast(threshold - 1)));
            if (n < max) bit += nb - 1 else {
                n = @intCast(v & @as(u32, @intCast(2 * threshold - 1)));
                if (n >= threshold) n -= max;
                bit += nb;
            }
            n -= 1;
            remaining -= @intCast(@abs(n));
            if (remaining < 1) return error.Corrupt;
            norm[sym] = @intCast(n);
            sym += 1;
            zero = n == 0;
            while (remaining < threshold) {
                nb -= 1;
                threshold >>= 1;
            }
        }
        const used = (bit + 7) >> 3;
        if (remaining != 1 or used > d.len) return error.Corrupt;
        try self.build(norm[0..sym], log);
        return used;
    }
};

/// A decoding table with what the codes stand for next to it.
const SeqTable = struct {
    const Entry = struct { value: u32, base: u16, bits: u8, extra: u8 };
    t: [512]Entry = undefined,
    log: u6 = 0,
    ready: bool = false,

    fn set(self: *SeqTable, f: *const Fse, kind: usize) void {
        for (self.t[0 .. @as(usize, 1) << @intCast(f.log)], f.t[0 .. @as(usize, 1) << @intCast(f.log)]) |*to, e| {
            const c = switch (kind) {
                0 => tables.literals_length_code_table[e.sym],
                1 => .{ @as(u32, 1) << @intCast(e.sym), @as(u6, @intCast(e.sym)) },
                else => tables.match_length_code_table[e.sym],
            };
            to.* = .{ .value = c[0], .base = e.base, .bits = e.bits, .extra = c[1] };
        }
        self.log = f.log;
        self.ready = true;
    }
};

// ---------------------------------------------------------------- decoder
const Huff = struct {
    const Entry = struct { sym: u8, bits: u8 };
    t: [2048]Entry = undefined,
    log: u6 = 0,
    ready: bool = false,

    fn read(self: *Huff, d: []const u8) Error!usize {
        if (d.len == 0) return error.Truncated;
        var weights: [256]u8 = @splat(0);
        var n: usize = 0;
        var used: usize = 1;
        if (d[0] >= 128) {
            n = d[0] - 127;
            used += (n + 1) / 2;
            if (used > d.len) return error.Corrupt;
            for (0..n) |i| weights[i] = if (i & 1 == 0) d[1 + i / 2] >> 4 else d[1 + i / 2] & 15;
        } else {
            used += d[0];
            if (used > d.len) return error.Corrupt;
            var f = Fse{};
            const head = try f.read(d[1..used], 255, 6);
            var b = try Back.init(d[1 + head .. used]);
            var s = [2]u32{ b.read(f.log), b.read(f.log) };
            // two states take turns until the bits are gone
            var k: usize = 0;
            while (true) : (k ^= 1) {
                if (n >= 254) return error.Corrupt;
                const e = f.t[s[k]];
                weights[n] = e.sym;
                n += 1;
                if (b.left < e.bits) {
                    weights[n] = f.t[s[k ^ 1]].sym;
                    n += 1;
                    break;
                }
                s[k] = e.base + b.read(@intCast(e.bits));
            }
        }
        var sum: u32 = 0;
        for (weights[0..n]) |w| {
            if (w > 11) return error.Corrupt;
            if (w > 0) sum += @as(u32, 1) << @intCast(w - 1);
        }
        if (sum == 0) return error.Corrupt;
        const log: u6 = @as(u6, highBit(sum)) + 1;
        if (log > 11) return error.Corrupt;
        const rest = (@as(u32, 1) << @intCast(log)) - sum;
        if (!std.math.isPowerOfTwo(rest)) return error.Corrupt;
        weights[n] = @as(u8, highBit(rest)) + 1;
        n += 1;
        var at: usize = 0;
        for (1..@as(usize, log) + 1) |w| for (weights[0..n], 0..) |x, s| if (x == w) {
            const len = @as(usize, 1) << @intCast(w - 1);
            @memset(self.t[at..][0..len], .{ .sym = @intCast(s), .bits = @intCast(log + 1 - w) });
            at += len;
        };
        self.log = log;
        self.ready = true;
        return used;
    }
    fn stream(self: *const Huff, d: []const u8, out: []u8) Error!void {
        var b = try Back.init(d);
        const log = self.log;
        var i: usize = 0;
        while (i + 5 <= out.len and Top.ok(b.left)) : (i += 5) {
            var top = Top.load64(d.ptr, b.left);
            var used: u32 = 0;
            inline for (0..5) |k| {
                const e = self.t[@intCast(top.x >> @intCast(64 - @as(u7, log)))];
                out[i + k] = e.sym;
                top.x <<= @intCast(e.bits);
                used += e.bits;
            }
            b.left -= @intCast(used);
        }
        for (out[i..]) |*o| {
            const e = self.t[b.peek(log)];
            o.* = e.sym;
            b.left -= e.bits;
        }
        if (b.left != 0) return error.Corrupt;
    }
};
pub const max_window = 1 << 27; // what zstd accepts without --long

pub const Dict = struct {
    id: u32 = 0,
    content: []const u8,
    entropy: bool = false, // the rest is there too
    huff: Huff = .{},
    fse: [3]Fse = undefined, // as in a decoder: literal lengths, offsets, match lengths
    reps: [3]u32 = .{ 1, 4, 8 },

    pub fn raw(d: []const u8) *Dict {
        const self = u.alloc.create(Dict) catch @panic("oom");
        self.* = .{ .content = d };
        return self;
    }
    /// What `zstd --train` writes, or any other file as it is. `d` has to stay.
    pub fn create(d: []const u8) Error!*Dict {
        const self = raw(d);
        if (d.len < 8 or load(u32, d.ptr) != 0xEC30A437) return self;
        self.id = load(u32, d.ptr + 4);
        var at: usize = 8;
        at += try self.huff.read(d[at..]);
        for ([3]usize{ 1, 2, 0 }) |k| at += try self.fse[k].read(d[at..], ([3]usize{ 35, 31, 52 })[k], if (k == 1) 8 else 9);
        if (at + 12 > d.len) return error.Corrupt;
        self.content = d[at + 12 ..];
        for (&self.reps, 0..) |*r, i| {
            r.* = load(u32, d.ptr + at + 4 * i);
            if (r.* == 0 or r.* > self.content.len) return error.Corrupt;
        }
        self.entropy = true;
        return self;
    }
};

pub const Decoder = struct {
    src: *Source,
    sink: Sink,
    limit: u64 = max_window,
    check: bool = true,
    dict: ?*const Dict = null,
    huff: Huff = .{},
    fse: [3]SeqTable = .{ .{}, .{}, .{} }, // literal lengths, offsets, match lengths
    reps: [3]usize = undefined,
    lits: [block_max + slack]u8 = undefined,
    hist: []u8 = &.{},
    end: usize = 0, // of what is in `hist`
    window: usize = 0,

    pub fn create(src: *Source, sink: Sink) *Decoder {
        const d = u.alloc.create(Decoder) catch @panic("oom");
        d.* = .{ .src = src, .sink = sink };
        return d;
    }
    pub fn destroy(self: *Decoder) void {
        if (self.hist.len > 0) u.alloc.free(self.hist.ptr[0 .. self.hist.len + slack]);
        u.alloc.destroy(self);
    }
    /// All frames up to the end of the input. NotZstd: the input does not begin with a frame.
    pub fn run(self: *Decoder) Error!void {
        var frames: usize = 0;
        while (true) : (frames += 1) {
            const m = try self.src.peek(4);
            if (m.len == 0 and frames > 0) return;
            if (m.len < 4) return if (frames > 0 or m.len == 0) error.Truncated else error.NotZstd;
            const v = load(u32, m.ptr);
            if (v & 0xFFFFFFF0 == 0x184D2A50) {
                _ = try self.src.take(4);
                var n = load(u32, (try self.src.take(4)).ptr);
                while (n > 0) {
                    const k = @min(n, block_max);
                    _ = try self.src.take(k);
                    n -= k;
                }
                continue;
            }
            if (v != magic) return if (frames == 0) error.NotZstd else error.Corrupt;
            _ = try self.src.take(4);
            try self.frame();
        }
    }
    fn frame(self: *Decoder) Error!void {
        const desc = (try self.src.take(1))[0];
        if (desc & 8 != 0) return error.Unsupported;
        const single = desc & 32 != 0;
        var window: u64 = 0;
        if (!single) {
            const w = (try self.src.take(1))[0];
            const base = @as(u64, 1) << @intCast(10 + (w >> 3));
            window = base + (base >> 3) * (w & 7);
        }
        var id: u32 = 0;
        for (try self.src.take(([_]usize{ 0, 1, 2, 4 })[desc & 3]), 0..) |b, i| id |= @as(u32, b) << @intCast(8 * i);
        if (id != 0 and (self.dict == null or self.dict.?.id != id)) return error.WrongDict;
        var size: ?u64 = null;
        const fcs = try self.src.take(([_]usize{ @intFromBool(single), 2, 4, 8 })[desc >> 6]);
        switch (fcs.len) {
            1 => size = fcs[0],
            2 => size = @as(u64, load(u16, fcs.ptr)) + 256,
            4 => size = load(u32, fcs.ptr),
            8 => size = load(u64, fcs.ptr),
            else => {},
        }
        if (single) window = size.?;
        if (window > self.limit) return error.WindowTooBig;
        self.window = @intCast(window);
        const before: []const u8 = if (self.dict) |x| x.content else &.{};
        const need: usize = @intCast(@max(window, 1024) + 4 * block_max + before.len);
        if (self.hist.len < need) {
            if (self.hist.len > 0) u.alloc.free(self.hist.ptr[0 .. self.hist.len + slack]);
            self.hist = &.{};
            self.hist = (u.alloc.alloc(u8, need + slack) catch return error.WindowTooBig)[0..need];
        }
        @memcpy(self.hist[0..before.len], before);
        self.end = before.len;
        self.huff.ready = false;
        for (&self.fse) |*f| f.ready = false;
        self.reps = .{ 1, 4, 8 };
        if (self.dict) |x| if (x.entropy) {
            self.huff = x.huff;
            for (&self.fse, &x.fse, 0..) |*to, *f, i| to.set(f, i);
            for (&self.reps, x.reps) |*to, r| to.* = r;
        };
        const biggest = @min(@max(window, 1), block_max);
        var hash = Xxh.init(0);
        var total: u64 = 0;
        while (true) {
            const h3 = try self.src.take(3);
            const h = @as(u32, h3[0]) | @as(u32, h3[1]) << 8 | @as(u32, h3[2]) << 16;
            const n = h >> 3;
            if (self.end + block_max > self.hist.len) {
                const keep = @min(self.window, self.end);
                u.move(u8, self.hist[0..keep], self.hist[self.end - keep .. self.end]);
                self.end = keep;
            }
            const start = self.end;
            if (n > block_max) return error.Corrupt;
            switch (h >> 1 & 3) {
                0 => {
                    @memcpy(self.hist[start..][0..n], try self.src.take(n));
                    self.end += n;
                },
                1 => {
                    @memset(self.hist[start..][0..n], (try self.src.take(1))[0]);
                    self.end += n;
                },
                2 => {
                    if (n > biggest) return error.Corrupt;
                    try self.block(try self.src.take(n));
                },
                else => return error.Corrupt,
            }
            const out = self.hist[start..self.end];
            total += out.len;
            if (size) |s| if (total > s) return error.Corrupt;
            if (self.check and desc & 4 != 0) hash.update(out);
            try self.sink.put(self.sink.ctx, out);
            if (h & 1 != 0) break;
        }
        if (size) |s| if (total != s) return error.Corrupt;
        if (desc & 4 != 0) {
            const sum = load(u32, (try self.src.take(4)).ptr);
            if (self.check and sum != @as(u32, @truncate(hash.final()))) return error.Checksum;
        }
    }
    fn block(self: *Decoder, d: []const u8) Error!void {
        if (d.len < 2) return error.Corrupt;
        // ---- literals
        const kind = d[0] & 3;
        const format = d[0] >> 2 & 3;
        var lits: []const u8 = undefined;
        var p: usize = undefined;
        if (kind < 2) {
            var n: usize = undefined;
            switch (format) {
                0, 2 => {
                    n = d[0] >> 3;
                    p = 1;
                },
                1 => {
                    n = load(u16, d.ptr) >> 4;
                    p = 2;
                },
                else => {
                    if (d.len < 3) return error.Corrupt;
                    n = (@as(usize, d[0]) | @as(usize, d[1]) << 8 | @as(usize, d[2]) << 16) >> 4;
                    p = 3;
                },
            }
            if (n > block_max) return error.Corrupt;
            const src = if (kind == 0) n else 1;
            if (p + src > d.len) return error.Corrupt;
            if (kind == 0) lits = d[p..][0..n] else {
                @memset(self.lits[0..n], d[p]);
                lits = self.lits[0..n];
            }
            p += src;
        } else {
            p = if (format < 2) 3 else format + 2;
            if (d.len < p) return error.Corrupt;
            var v: u64 = 0;
            for (d[0..p], 0..) |b, i| v |= @as(u64, b) << @intCast(8 * i);
            const bits: u6 = if (format < 2) 10 else if (format == 2) 14 else 18;
            const mask = (@as(u64, 1) << bits) - 1;
            const n: usize = @intCast(v >> 4 & mask);
            const c: usize = @intCast(v >> (4 + bits) & mask);
            if (n > block_max or p + c > d.len) return error.Corrupt;
            var s = d[p..][0..c];
            p += c;
            if (kind == 2) s = s[try self.huff.read(s)..] else if (!self.huff.ready) return error.Corrupt;
            const out = self.lits[0..n];
            if (format == 0) try self.huff.stream(s, out) else {
                if (s.len < 6 or n < 6) return error.Corrupt;
                const each = (n + 3) / 4;
                var at: usize = 6;
                for (0..4) |i| {
                    const len = if (i < 3) load(u16, s.ptr + 2 * i) else s.len - at;
                    if (at + len > s.len) return error.Corrupt;
                    const from = @min(n, each * i);
                    try self.huff.stream(s[at..][0..len], out[from..if (i < 3) @min(n, from + each) else n]);
                    at += len;
                }
            }
            lits = out;
        }
        // ---- sequences
        if (p >= d.len) return error.Corrupt;
        var count: usize = d[p];
        p += 1;
        if (count >= 128) {
            const more: usize = if (count == 255) 2 else 1;
            if (p + more > d.len) return error.Corrupt;
            count = if (count == 255) @as(usize, load(u16, d.ptr + p)) + 0x7F00 else (count - 128) << 8 | d[p];
            p += more;
        }
        if (self.end + block_max > self.hist.len) return error.Corrupt;
        const limit = self.end + block_max;
        if (count == 0) {
            if (p != d.len) return error.Corrupt;
            @memcpy(self.hist[self.end..][0..lits.len], lits);
            self.end += lits.len;
            return;
        }
        if (p >= d.len) return error.Corrupt;
        const modes = d[p];
        p += 1;
        if (modes & 3 != 0) return error.Corrupt;
        const defaults = [3][]const i16{ &tables.literals_length_default_distribution, &tables.offset_codes_default_distribution, &tables.match_lengths_default_distribution };
        for (0..3) |i| {
            const to = &self.fse[i];
            const top = ([3]usize{ 35, 31, 52 })[i];
            var f: Fse = undefined;
            switch (modes >> @intCast(6 - 2 * i) & 3) {
                0 => try f.build(defaults[i], if (i == 1) 5 else 6),
                1 => {
                    if (p >= d.len or d[p] > top) return error.Corrupt;
                    f.single(d[p]);
                    p += 1;
                },
                2 => p += try f.read(d[p..], top, if (i == 1) 8 else 9),
                else => {
                    if (!to.ready) return error.Corrupt;
                    continue;
                },
            }
            to.set(&f, i);
        }
        try self.sequences(d[p..], lits, count, limit);
    }
    fn sequences(self: *Decoder, d: []const u8, lits: []const u8, sequence_count: usize, limit: usize) Error!void {
        var count = sequence_count;
        var b = try Back.init(d);
        const ll = &self.fse[0];
        const of = &self.fse[1];
        const ml = &self.fse[2];
        var sl = b.read(ll.log);
        var so = b.read(of.log);
        var sm = b.read(ml.log);
        const hist = self.hist.ptr;
        var end = self.end;
        var from = lits.ptr;
        var rest = lits.len;
        var reps = self.reps;
        // a run of literals may be read beyond its end only within our own buffer
        const own = @intFromPtr(lits.ptr) == @intFromPtr(&self.lits);
        while (true) {
            const eo = of.t[so];
            const em = ml.t[sm];
            const el = ll.t[sl];
            var raw = @as(usize, eo.value);
            var match = @as(usize, em.value);
            var lit = @as(usize, el.value);
            const extra = @as(u32, eo.extra) + em.extra + el.extra;
            count -= 1;
            // one word usually has everything; the first state is not read after the last sequence
            if (extra <= 57 - 26 and Top.ok(b.left) and count > 0) {
                var w = Top.load64(d.ptr, b.left);
                raw += w.take(@intCast(eo.extra));
                match += w.take(@intCast(em.extra));
                lit += w.take(@intCast(el.extra));
                sl = el.base + w.take(@intCast(el.bits));
                sm = em.base + w.take(@intCast(em.bits));
                so = eo.base + w.take(@intCast(eo.bits));
                b.left -= @intCast(extra + el.bits + em.bits + eo.bits);
            } else {
                raw += b.read(@intCast(eo.extra));
                match += b.read(@intCast(em.extra));
                lit += b.read(@intCast(el.extra));
                if (count > 0) {
                    sl = el.base + b.read(@intCast(el.bits));
                    sm = em.base + b.read(@intCast(em.bits));
                    so = eo.base + b.read(@intCast(eo.bits));
                }
                if (b.left < 0) return error.Corrupt;
            }
            var off: usize = undefined;
            if (raw > 3) {
                off = raw - 3;
                reps[2] = reps[1];
                reps[1] = reps[0];
                reps[0] = off;
            } else {
                const k = raw - 1 + @intFromBool(lit == 0);
                off = if (k < 3) reps[k] else reps[0] -% 1;
                if (k > 0) {
                    if (k > 1) reps[2] = reps[1];
                    reps[1] = reps[0];
                    reps[0] = off;
                }
            }
            if (lit > rest or end + lit + match > limit) return error.Corrupt;
            if (own or lit + 16 <= rest) wild(hist + end, from, lit) else @memcpy(hist[end..][0..lit], from[0..lit]);
            from += lit;
            rest -= lit;
            end += lit;
            if (off == 0 or off > end or off > self.window + block_max and self.dict == null) return error.Corrupt;
            const to = hist + end;
            if (off >= 16) wild(to, to - off, match) else if (off >= 8) {
                var i: usize = 0;
                while (i < match) : (i += 8) to[i..][0..8].* = (to - off)[i..][0..8].*;
            } else for (0..match) |i| {
                to[i] = (to - off)[i];
            }
            end += match;
            if (count == 0) break;
        }
        if (b.left != 0 or end + rest > limit) return error.Corrupt;
        @memcpy(hist[end..][0..rest], from[0..rest]);
        self.reps = reps;
        self.end = end + rest;
    }
};

// ---------------------------------------------------------------- bits, written forward
const Bits = struct {
    out: *u.Vec(u8),
    acc: u64 = 0,
    n: u7 = 0,

    inline fn add(self: *Bits, v: u64, n: u6) void {
        if (self.n + @as(u7, n) > 63) self.flush();
        self.acc |= (v & (@as(u64, 1) << n) - 1) << @intCast(self.n);
        self.n += n;
    }
    fn flush(self: *Bits) void {
        const o = self.out;
        o.reserve(8);
        std.mem.writeInt(u64, o.items.ptr[o.items.len..][0..8], self.acc, .little);
        o.items.len += self.n >> 3;
        self.acc = if (self.n >= 64) 0 else self.acc >> @intCast(self.n & 0x38);
        self.n &= 7;
    }
    /// The mark that tells a backwards reader where to start.
    fn close(self: *Bits) void {
        self.add(1, 1);
        self.align8();
    }
    fn align8(self: *Bits) void {
        self.flush();
        if (self.n > 0) self.out.push(@truncate(self.acc));
        self.acc = 0;
        self.n = 0;
    }
};

// ---------------------------------------------------------------- FSE encoding
const FseEnc = struct {
    next: [512]u16 = undefined,
    bits: [256]u32 = undefined,
    find: [256]i32 = undefined,
    norm: [256]i16 = undefined,
    ready: bool = false, // the decoder has this table too
    log: u6 = 0,

    fn build(self: *FseEnc, norm: []const i16, log: u6) void {
        self.log = log;
        if (log == 0) return;
        const size = @as(usize, 1) << @intCast(log);
        var spread: [512]u8 = undefined;
        var high = size - 1;
        for (norm, 0..) |n, s| {
            if (n == -1) {
                spread[high] = @intCast(s);
                high -= 1;
            }
        }
        const stride = (size >> 1) + (size >> 3) + 3;
        var pos: usize = 0;
        for (norm, 0..) |n, s| {
            var k: i32 = 0;
            while (k < n) : (k += 1) {
                spread[pos] = @intCast(s);
                pos = (pos + stride) & (size - 1);
                while (pos > high) pos = (pos + stride) & (size - 1);
            }
        }
        self.fill(spread[0..size]);
    }
    /// The table in which the states stand for these symbols.
    fn fill(self: *FseEnc, spread: []const u8) void {
        const size = spread.len;
        const log = self.log;
        @memset(&self.norm, 0);
        for (spread) |s| self.norm[s] += 1;
        var cumul: [256]u16 = undefined;
        var sum: u16 = 0;
        for (&cumul, self.norm) |*c, n| {
            c.* = sum;
            sum += @intCast(n);
        }
        for (spread, 0..) |s, i| {
            self.next[cumul[s]] = @intCast(size + i);
            cumul[s] += 1;
        }
        var total: i32 = 0;
        for (self.norm, 0..) |n, s| switch (n) {
            0 => {},
            1 => {
                self.bits[s] = (@as(u32, log) << 16) - @as(u32, @intCast(size));
                self.find[s] = total - 1;
                total += 1;
            },
            else => {
                const c: u32 = @intCast(n);
                const out = @as(u32, log) - highBit(c - 1);
                self.bits[s] = (out << 16) -% (c << @intCast(out));
                self.find[s] = total - n;
                total += n;
            },
        };
    }
    fn start(self: *const FseEnc, s: u8) u32 {
        if (self.log == 0) return 0;
        const nb = (self.bits[s] +% (1 << 15)) >> 16;
        const v = (nb << 16) -% self.bits[s];
        return self.next[@intCast(@as(i32, @intCast(v >> @intCast(nb))) + self.find[s])];
    }
    inline fn step(self: *const FseEnc, b: *Bits, state: *u32, s: u8) void {
        if (self.log == 0) return;
        const nb = (state.* +% self.bits[s]) >> 16;
        b.add(state.*, @intCast(nb));
        state.* = self.next[@intCast(@as(i32, @intCast(state.* >> @intCast(nb))) + self.find[s])];
    }
    fn last(self: *const FseEnc, b: *Bits, state: u32) void {
        b.add(state, self.log);
    }
    /// Shares of 1 << log in proportion to `counts`; every symbol that occurs gets one.
    fn normalize(counts: []const u32, total: u32, log: u6, norm: []i16) void {
        const size = @as(u32, 1) << @intCast(log);
        var left: i32 = @intCast(size);
        for (counts, 0..) |c, s| {
            const share: u32 = if (c == 0) 0 else @intCast(@max(1, (@as(u64, c) * size + total / 2) / total));
            norm[s] = @intCast(share);
            left -= @intCast(share);
        }
        while (left != 0) {
            // to or from the symbol where it matters least
            var best: usize = 0;
            var cost: f32 = std.math.inf(f32);
            for (counts, 0..) |c, s| if (c > 0 and (left > 0 or norm[s] > 1)) {
                const n: f32 = @floatFromInt(norm[s]);
                const x = @as(f32, @floatFromInt(c)) * if (left > 0) -1 / n else 1 / (n - 1);
                if (x < cost) {
                    cost = x;
                    best = s;
                }
            };
            const d: i16 = if (left > 0) 1 else -1;
            norm[best] += d;
            left -= d;
        }
    }
    fn describe(norm: []const i16, log: u6, out: *u.Vec(u8)) void {
        var b = Bits{ .out = out };
        b.add(log - 5, 4);
        var remaining: i32 = (@as(i32, 1) << @intCast(log)) + 1;
        var threshold: i32 = @as(i32, 1) << @intCast(log);
        var nb: u6 = log + 1;
        var s: usize = 0;
        var zero = false;
        while (s < norm.len and remaining > 1) {
            if (zero) {
                var run: usize = 0;
                while (s < norm.len and norm[s] == 0) {
                    s += 1;
                    run += 1;
                }
                if (s == norm.len) break;
                while (run >= 3) : (run -= 3) b.add(3, 2);
                b.add(run, 2);
            }
            var n: i32 = norm[s];
            s += 1;
            const max = 2 * threshold - 1 - remaining;
            remaining -= @intCast(@abs(n));
            n += 1;
            zero = n == 1;
            if (n >= threshold) n += max;
            b.add(@intCast(n), if (n < max) nb - 1 else nb);
            while (remaining < threshold) {
                nb -= 1;
                threshold >>= 1;
            }
        }
        b.align8();
    }
};

// ---------------------------------------------------------------- Huffman encoding
const HuffEnc = struct {
    code: [256]u16 = undefined,
    bits: [256]u8 = undefined,
    ready: bool = false, // the decoder has this table too

    fn size(self: *const HuffEnc, counts: *const [256]u32) usize {
        var n: usize = 0;
        for (counts, self.bits) |c, b| if (c > 0) {
            if (b == 0) return std.math.maxInt(usize);
            n += c * b;
        };
        return n / 8;
    }
    /// False if the literals are not worth it or cannot be described.
    fn build(self: *HuffEnc, counts: *const [256]u32, head: *u.Vec(u8)) bool {
        var order: [256]u8 = undefined;
        var n: usize = 0;
        for (counts, 0..) |c, s| if (c > 0) {
            var i = n;
            while (i > 0 and counts[order[i - 1]] > c) : (i -= 1) order[i] = order[i - 1];
            order[i] = @intCast(s);
            n += 1;
        };
        if (n < 2) return false;
        // two queues: the leaves in order, and the inner nodes as they are made
        var weight: [512]u32 = undefined;
        var parent: [512]u16 = undefined;
        for (order[0..n], 0..) |s, i| weight[i] = counts[s];
        var leaf: usize = 0;
        var inner = n;
        var made = n;
        while (made < 2 * n - 1) : (made += 1) {
            var pick: [2]usize = undefined;
            for (&pick) |*x| {
                if (leaf < n and (inner >= made or weight[leaf] <= weight[inner])) {
                    x.* = leaf;
                    leaf += 1;
                } else {
                    x.* = inner;
                    inner += 1;
                }
                parent[x.*] = @intCast(made);
            }
            weight[made] = weight[pick[0]] + weight[pick[1]];
        }
        var depth: [512]u8 = undefined;
        depth[made - 1] = 0;
        var i = made - 1;
        while (i > 0) {
            i -= 1;
            depth[i] = depth[parent[i]] + 1;
        }
        // no code longer than 11 bits: shorten those, then lengthen others until it fits again
        const top = 11;
        var space: i64 = 1 << top;
        for (depth[0..n]) |*d| {
            d.* = @min(d.*, top);
            space -= @as(i64, 1) << @intCast(top - d.*);
        }
        while (space < 0) {
            // the rarest symbol among those of the longest length below the limit
            var best: usize = n;
            for (depth[0..n], 0..) |d, k| if (d < top and (best == n or d > depth[best])) {
                best = k;
            };
            space += @as(i64, 1) << @intCast(top - 1 - depth[best]);
            depth[best] += 1;
        }
        while (space > 0) {
            // give what is left to the most frequent symbol that can take it
            var k = n;
            while (k > 0) {
                k -= 1;
                if (depth[k] > 1 and @as(i64, 1) << @intCast(top - depth[k]) <= space) break;
            }
            space -= @as(i64, 1) << @intCast(top - depth[k]);
            depth[k] -= 1;
        }
        var max: u8 = 0;
        @memset(&self.bits, 0);
        for (order[0..n], 0..) |s, k| {
            self.bits[s] = depth[k];
            max = @max(max, depth[k]);
        }
        var per: [13]u16 = @splat(0);
        for (self.bits) |b| per[b] += 1;
        var value: [13]u16 = @splat(0);
        var min: u16 = 0;
        var b: usize = max;
        while (b > 0) : (b -= 1) {
            value[b] = min;
            min = (min + per[b]) >> 1;
        }
        var weights: [256]u8 = undefined;
        var last: usize = 0;
        for (0..256) |s| {
            const nb = self.bits[s];
            weights[s] = if (nb > 0) max + 1 - nb else 0;
            if (nb > 0) {
                self.code[s] = value[nb];
                value[nb] += 1;
                last = s;
            }
        }
        return describe(weights[0..last], head);
    }
    fn describe(weights: []const u8, head: *u.Vec(u8)) bool {
        const at = head.items.len;
        head.push(0);
        if (compact(weights, head)) {
            const len = head.items.len - at - 1;
            if (len < 128 and (weights.len > 128 or len < (weights.len + 1) / 2)) {
                head.items[at] = @intCast(len);
                return true;
            }
        }
        head.items.len = at + 1;
        if (weights.len > 128) return false;
        head.items[at] = @intCast(127 + weights.len);
        var i: usize = 0;
        while (i < weights.len) : (i += 2) head.push(weights[i] << 4 | if (i + 1 < weights.len) weights[i + 1] else 0);
        return true;
    }
    fn compact(weights: []const u8, head: *u.Vec(u8)) bool {
        if (weights.len < 3) return false;
        var counts: [13]u32 = @splat(0);
        for (weights) |w| counts[w] += 1;
        var top: usize = 12;
        while (counts[top] == 0) top -= 1;
        if (std.mem.max(u32, &counts) == weights.len) return false;
        const log: u6 = if (weights.len > 64) 6 else 5;
        var norm: [13]i16 = undefined;
        FseEnc.normalize(counts[0 .. top + 1], @intCast(weights.len), log, norm[0 .. top + 1]);
        FseEnc.describe(norm[0 .. top + 1], log, head);
        var f = FseEnc{};
        f.build(norm[0 .. top + 1], log);
        var b = Bits{ .out = head };
        var i = weights.len;
        // the last two symbols are the first states; states take turns
        var s: [2]u32 = undefined;
        for (0..2) |_| {
            i -= 1;
            s[i & 1] = f.start(weights[i]);
        }
        while (i > 0) {
            i -= 1;
            f.step(&b, &s[i & 1], weights[i]);
        }
        f.last(&b, s[1]);
        f.last(&b, s[0]);
        b.close();
        return true;
    }
    fn stream(self: *const HuffEnc, lits: []const u8, out: *u.Vec(u8)) void {
        var b = Bits{ .out = out };
        var i = lits.len;
        while (i > 0) {
            i -= 1;
            b.add(self.code[lits[i]], @intCast(self.bits[lits[i]]));
        }
        b.close();
    }
};

// ---------------------------------------------------------------- encoder
const Seq = struct { lit: u32, match: u32, off: u32 }; // off: 1-3 a repeated one, else offset + 3
const Way = enum { fast, chain, optimal };
const Params = struct { way: Way = .chain, window: u5, hash: u5, tries: u32, lazy: u2 = 0, enough: u32 = 0 };
fn params(level: i32) Params {
    return switch (std.math.clamp(level, 1, 22)) {
        1 => .{ .way = .fast, .window = 19, .hash = 15, .tries = 1 },
        2 => .{ .way = .fast, .window = 20, .hash = 16, .tries = 1 },
        3 => .{ .way = .fast, .window = 21, .hash = 17, .tries = 1 },
        4 => .{ .window = 21, .hash = 17, .tries = 2, .lazy = 1, .enough = 24 },
        5 => .{ .window = 21, .hash = 17, .tries = 4, .lazy = 1, .enough = 32 },
        6 => .{ .window = 21, .hash = 18, .tries = 6, .lazy = 2, .enough = 32 },
        7 => .{ .window = 21, .hash = 18, .tries = 10, .lazy = 2, .enough = 48 },
        8, 9 => .{ .window = 22, .hash = 19, .tries = 18, .lazy = 2, .enough = 64 },
        10...12 => .{ .window = 22, .hash = 20, .tries = 48, .lazy = 2, .enough = 128 },
        13...15 => .{ .way = .optimal, .window = 22, .hash = 19, .tries = 16, .enough = 64 },
        16, 17 => .{ .way = .optimal, .window = 22, .hash = 20, .tries = 32, .enough = 96 },
        18, 19 => .{ .way = .optimal, .window = 23, .hash = 20, .tries = 128, .enough = 256 },
        else => .{ .way = .optimal, .window = 26, .hash = 22, .tries = 512, .enough = 999 },
    };
}
/// What the codes cost, in 1/256 bit, judged by what came before.
const Prices = struct {
    lits: [256]u32,
    codes: [3][64]u32, // literal lengths, offsets, match lengths
    seen_lits: [256]u32 = @splat(0),
    seen: [3][64]u32 = @splat(@splat(0)),

    fn table(counts: []const u32, to: []u32) void {
        var total: u32 = 0;
        for (counts) |n| total += n + 1;
        const whole = @log2(@as(f32, @floatFromInt(total)));
        for (counts, to) |n, *x| x.* = @intFromFloat(256 * (whole - @log2(@as(f32, @floatFromInt(n + 1)))));
    }
    fn update(self: *Prices) void {
        table(&self.seen_lits, &self.lits);
        for (&self.seen, &self.codes) |*c, *to| table(c, to);
    }
    /// Take in what a block came to; older ones count less and less.
    fn learn(self: *Prices, seqs: []const Seq, lits: []const u8, fresh: bool) void {
        const keep: u5 = if (fresh) 31 else 1;
        for (&self.seen_lits) |*n| n.* >>= keep;
        for (&self.seen) |*c| for (c) |*n| {
            n.* >>= keep;
        };
        for (lits) |b| self.seen_lits[b] += 1;
        for (seqs) |q| {
            self.seen[0][Encoder.litCode(q.lit)] += 1;
            self.seen[1][highBit(q.off)] += 1;
            self.seen[2][Encoder.matchCode(q.match)] += 1;
        }
        self.update();
    }
    inline fn literals(self: *const Prices, n: u32) u32 {
        const c = Encoder.litCode(n);
        return self.codes[0][c] + @as(u32, tables.literals_length_code_table[c][1]) * 256;
    }
    inline fn match(self: *const Prices, n: u32) u32 {
        const c = Encoder.matchCode(n);
        return self.codes[2][c] + @as(u32, tables.match_length_code_table[c][1]) * 256;
    }
    inline fn offset(self: *const Prices, value: u32) u32 {
        const c = highBit(value);
        return self.codes[1][c] + @as(u32, c) * 256;
    }
};
/// The cheapest way found to a position: the last match, then `lits` literals.
const Node = struct { price: u32, match: u32, off: u32, lits: u32, reps: [3]u32 };
const span = 4096; // positions weighed against each other at a time

pub const Encoder = struct {
    sink: Sink,
    p: Params,
    checksum: bool,
    hash: Xxh = Xxh.init(0),
    size: ?u64,
    total: u64 = 0,
    window: usize,
    buf: []u8,
    end: usize = 0,
    done: usize = 0, // compressed up to here
    head: []u32, // position + 1 of the last occurrence of a hash
    prev: []u32,
    reps: [3]u32 = .{ 1, 4, 8 },
    seqs: u.Vec(Seq),
    lits: u.Vec(u8),
    out: u.Vec(u8),
    started: bool = false,
    price: usize = 32, // of a literal, in quarters of a bit
    prices: ?*Prices = null,
    nodes: []Node = &.{},
    huff: HuffEnc = .{},
    enc: [3]FseEnc = .{ .{}, .{}, .{} },
    dict: u32 = 0,

    pub fn create(sink: Sink, level: i32, size: ?u64, checksum: bool, long: ?u5, dict: ?*const Dict) *Encoder {
        var p = params(level);
        const before = if (dict) |x| x.content.len else 0;
        if (long) |w| p.window = w;
        if (size) |s| while (p.window > 10 and @as(u64, 1) << (p.window - 1) >= s + before) {
            p.window -= 1;
        };
        p.hash = @min(p.hash, @max(p.window, 10));
        if (p.way == .optimal and size != null and size.? < 4096) p.tries = @max(p.tries, 64);
        const window = @as(usize, 1) << p.window;
        const a = u.alloc;
        const e = a.create(Encoder) catch @panic("oom");
        const room = if (size) |s| @min(s + before + 16, 2 * window + block_max) else 2 * window + block_max;
        e.* = .{
            .sink = sink,
            .p = p,
            .checksum = checksum,
            .size = size,
            .window = window,
            .buf = a.alloc(u8, @intCast(room)) catch @panic("oom"),
            .head = a.alloc(u32, @as(usize, 1) << p.hash) catch @panic("oom"),
            .prev = a.alloc(u32, switch (p.way) {
                .fast => @as(usize, 1) << p.hash,
                .chain => window,
                .optimal => 2 * window,
            }) catch @panic("oom"),
            .seqs = .init(a),
            .lits = .init(a),
            .out = .init(a),
        };
        @memset(e.head, 0);
        if (p.way == .fast) @memset(e.prev, 0);
        if (p.way == .optimal) e.nodes = a.alloc(Node, span + 1) catch @panic("oom");
        if (dict) |x| e.know(x);
        return e;
    }
    /// Begin as if the dictionary had just been compressed.
    fn know(self: *Encoder, d: *const Dict) void {
        self.dict = d.id;
        const n = @min(d.content.len, self.window);
        @memcpy(self.buf[0..n], d.content[d.content.len - n ..]);
        self.end = n;
        self.done = n;
        for (0..n -| 9) |i| switch (self.p.way) {
            .fast => self.note(i),
            .chain => _ = self.insert(i),
            .optimal => _ = self.climb(i, n, null),
        };
        if (!d.entropy) return;
        self.reps = d.reps;
        const log = d.huff.log;
        @memset(&self.huff.bits, 0);
        for (d.huff.t[0 .. @as(usize, 1) << @intCast(log)], 0..) |e, i| {
            self.huff.bits[e.sym] = e.bits;
            self.huff.code[e.sym] = @intCast(i >> @intCast(log - e.bits));
        }
        self.huff.ready = true;
        for (&self.enc, &d.fse) |*to, *f| {
            var spread: [512]u8 = undefined;
            const states = f.t[0 .. @as(usize, 1) << @intCast(f.log)];
            for (states, spread[0..states.len]) |e, *x| x.* = @intCast(e.sym);
            to.log = f.log;
            to.fill(spread[0..states.len]);
            to.ready = true;
        }
    }
    pub fn destroy(self: *Encoder) void {
        const a = u.alloc;
        a.free(self.buf);
        a.free(self.head);
        a.free(self.prev);
        if (self.nodes.len > 0) a.free(self.nodes);
        if (self.prices) |x| a.destroy(x);
        self.seqs.deinit();
        self.lits.deinit();
        self.out.deinit();
        a.destroy(self);
    }
    /// Error: also if there is more input than announced.
    pub fn write(self: *Encoder, data: []const u8) Error!void {
        if (self.checksum) self.hash.update(data);
        self.total += data.len;
        if (self.size) |s| if (self.total > s) return error.Io;
        var rest = data;
        while (rest.len > 0) {
            if (self.end - self.done >= block_max) try self.block(false);
            if (self.end == self.buf.len) self.slide();
            const n = @min(rest.len, self.buf.len - self.end, block_max - (self.end - self.done));
            @memcpy(self.buf[self.end..][0..n], rest[0..n]);
            self.end += n;
            rest = rest[n..];
        }
    }
    pub fn finish(self: *Encoder) Error!void {
        if (self.size) |s| if (self.total != s) return error.Io;
        try self.block(true);
        if (self.checksum) {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, @truncate(self.hash.final()), .little);
            try self.sink.put(self.sink.ctx, &b);
        }
    }
    fn slide(self: *Encoder) void {
        const cut = self.done - @min(self.done, self.window);
        const by = cut & ~(self.window - 1); // `prev` is indexed by position modulo window
        if (by == 0) return;
        u.move(u8, self.buf[0 .. self.end - by], self.buf[by..self.end]);
        self.end -= by;
        self.done -= by;
        for (self.head) |*h| h.* -|= @intCast(by);
        for (self.prev) |*h| h.* -|= @intCast(by);
    }
    fn header(self: *Encoder) void {
        const o = &self.out;
        var b8: [8]u8 = undefined;
        std.mem.writeInt(u32, b8[0..4], magic, .little);
        o.pushSlice(b8[0..4]);
        const single = if (self.size) |s| s <= self.window else false;
        var code: u8 = 0;
        if (self.size) |s| {
            if (s >= 256 or !single) code = if (s < 256) 0 else if (s < 65536 + 256) 1 else if (s <= 0xFFFFFFFF) 2 else 3;
        }
        const id: usize = if (self.dict == 0) 0 else if (self.dict < 256) 1 else if (self.dict < 65536) 2 else 3;
        o.push(@as(u8, @intCast(id)) | code << 6 | @as(u8, if (single) 32 else 0) | @as(u8, if (self.checksum) 4 else 0));
        if (!single) o.push(@as(u8, self.p.window - 10) << 3);
        std.mem.writeInt(u32, b8[0..4], self.dict, .little);
        o.pushSlice(b8[0 .. (@as(usize, 1) << @intCast(id)) >> 1]);
        if (self.size) |s| {
            std.mem.writeInt(u64, &b8, if (code == 1) s - 256 else s, .little);
            const n: usize = if (code == 0) @intFromBool(single) else @as(usize, 1) << @intCast(code);
            o.pushSlice(b8[0..n]);
        }
    }
    fn block(self: *Encoder, last: bool) Error!void {
        self.out.items.len = 0;
        if (!self.started) self.header();
        self.started = true;
        const src = self.buf[self.done..self.end];
        const at = self.out.items.len;
        self.out.pushN(0, 3);
        var kind: u32 = 2;
        const reps = self.reps;
        if (src.len > 0 and std.mem.allEqual(u8, src, src[0])) {
            kind = 1;
            self.out.push(src[0]);
        } else {
            if (src.len >= 32) {
                switch (self.p.way) {
                    .fast => self.parseFast(),
                    .chain => self.parse(),
                    .optimal => self.parseOptimal(),
                }
                self.encode();
            }
            const len = self.out.items.len - at - 3;
            if (len == 0 or len + 2 >= src.len) {
                kind = 0;
                self.reps = reps;
                self.huff.ready = false;
                for (&self.enc) |*e| e.ready = false;
                self.out.items.len = at + 3;
                self.out.pushSlice(src);
            }
        }
        const n: u32 = @intCast(if (kind == 1) src.len else self.out.items.len - at - 3);
        const h = @as(u32, @intFromBool(last)) | kind << 1 | n << 3;
        for (0..3) |i| self.out.items[at + i] = @truncate(h >> @intCast(8 * i));
        self.done = self.end;
        try self.sink.put(self.sink.ctx, self.out.items);
    }

    // ---- matches
    inline fn slot(self: *const Encoder, i: usize) usize {
        // of five bytes; of four where every match counts
        const x = load(u64, self.buf.ptr + i) << if (self.p.way == .optimal) 32 else 24;
        return @intCast(x *% 889523592379 >> @intCast(64 - @as(u7, self.p.hash)));
    }
    inline fn insert(self: *Encoder, i: usize) u32 {
        const h = self.slot(i);
        const old = self.head[h];
        self.head[h] = @intCast(i + 1);
        self.prev[i & (self.window - 1)] = old;
        return old;
    }
    inline fn length(self: *const Encoder, a: usize, b: usize, end: usize) usize {
        const buf = self.buf;
        var n: usize = 0;
        while (b + n + 8 <= end) {
            const x = load(u64, buf.ptr + a + n) ^ load(u64, buf.ptr + b + n);
            if (x != 0) return n + @ctz(x) / 8;
            n += 8;
        }
        while (b + n < end and buf[a + n] == buf[b + n]) n += 1;
        return n;
    }
    const Found = struct { len: usize = 0, off: usize = 0 };
    fn search(self: *Encoder, i: usize, end: usize, inserted: *usize) Found {
        while (inserted.* < i) : (inserted.* += 1) _ = self.insert(inserted.*);
        var next: usize = undefined;
        if (inserted.* == i) {
            next = self.insert(i);
            inserted.* = i + 1;
        } else next = self.prev[i & (self.window - 1)];
        var best = Found{ .len = 3 };
        const buf = self.buf.ptr;
        const prev = self.prev.ptr;
        const mask = self.window - 1;
        const low = i -| mask;
        const enough = @min(self.p.enough, end - i);
        // the last four bytes of a longer match: they decide most cases
        var last = load(u32, buf + i);
        var at: usize = 0;
        var tries = self.p.tries;
        while (next > low and next <= i and tries > 0) : (tries -= 1) {
            const c = next - 1;
            next = prev[c & mask];
            if (load(u32, buf + c + at) == last) {
                const n = self.length(c, i, end);
                if (n > best.len) {
                    best = .{ .len = n, .off = i - c };
                    if (n >= enough) break;
                    at = n - 3;
                    last = load(u32, buf + i + at);
                }
            }
            if (next > c) break;
        }
        return best;
    }
    /// Is it shorter than the literals?
    inline fn pays(self: *const Encoder, f: Found) bool {
        return f.len > 12 or f.len * self.price > 4 * (@as(usize, highBit(f.off)) + 7);
    }
    fn repeated(self: *const Encoder, i: usize, off: usize, end: usize) usize {
        if (off == 0 or off > i or off >= self.window or i + 4 > end) return 0;
        if (load(u32, self.buf.ptr + i) != load(u32, self.buf.ptr + i - off)) return 0;
        return self.length(i - off, i, end);
    }
    fn store(self: *Encoder, lits: []const u8, match: usize, off: usize) void {
        const zero = lits.len == 0;
        self.lits.pushSlice(lits);
        const o: u32 = @intCast(off);
        const r = self.reps;
        var code: u32 = o + 3;
        const k: usize = if (o == r[0]) 0 else if (o == r[1]) 1 else if (o == r[2]) 2 else if (o + 1 == r[0]) 3 else 4;
        if (!zero and k < 3) code = @intCast(k + 1) else if (zero and k > 0 and k < 4) code = @intCast(k);
        if (code > 3) self.reps = .{ o, r[0], r[1] } else {
            const used = code - 1 + @intFromBool(zero);
            if (used == 1) self.reps = .{ r[1], r[0], r[2] } else if (used > 1) self.reps = .{ o, r[0], r[1] };
        }
        self.seqs.push(.{ .lit = @intCast(lits.len), .match = @intCast(match), .off = code });
    }
    /// About how much a literal of this block costs.
    fn estimate(self: *Encoder) void {
        var counts: [256]u32 = @splat(0);
        for (self.buf[self.done..self.end]) |b| counts[b] += 1;
        const total: f64 = @floatFromInt(self.end - self.done);
        var bits: f64 = 0;
        for (counts) |n| if (n > 0) {
            bits -= @as(f64, @floatFromInt(n)) * @log2(@as(f64, @floatFromInt(n)) / total);
        };
        self.price = @intFromFloat(@max(1, 4 * bits / total));
    }
    const Slots = struct { long: usize, short: usize };
    inline fn slots(self: *const Encoder, x: u64) Slots {
        const s: u6 = @intCast(64 - @as(u7, self.p.hash));
        return .{ .long = @intCast(x *% 0xCF1BBCDCB7A56463 >> s), .short = @intCast((x << 24) *% 889523592379 >> s) };
    }
    inline fn note(self: *Encoder, i: usize) void {
        const h = self.slots(load(u64, self.buf.ptr + i));
        self.head[h.long] = @intCast(i + 1);
        self.prev[h.short] = @intCast(i + 1);
    }
    /// The last place with the same 8 bytes, else the last one with the same 5: no search.
    fn parseFast(self: *Encoder) void {
        self.seqs.items.len = 0;
        self.lits.items.len = 0;
        self.estimate();
        const buf = self.buf.ptr;
        const end = self.end;
        const stop = end - 9;
        var i = self.done;
        var anchor = i;
        while (i < stop) {
            const low = i -| (self.window - 1);
            const x = load(u64, buf + i);
            const h = self.slots(x);
            const long = self.head[h.long];
            const short = self.prev[h.short];
            self.head[h.long] = @intCast(i + 1);
            self.prev[h.short] = @intCast(i + 1);
            var at = i;
            var from: usize = undefined;
            const r = self.reps[0];
            if (r != 0 and r <= i and r < self.window and load(u32, buf + i + 1) == load(u32, buf + i + 1 - r)) {
                at = i + 1;
                from = at - r;
            } else if (long > low and long <= i and load(u64, buf + long - 1) == x) from = long - 1 else if (short > low and load(u32, buf + short - 1) == @as(u32, @truncate(x))) {
                from = short - 1;
                // the next position may have a long one
                const y = load(u64, buf + i + 1);
                const k = self.slots(y).long;
                const next = self.head[k];
                self.head[k] = @intCast(i + 2);
                if (next > low + 1 and load(u64, buf + next - 1) == y) {
                    at = i + 1;
                    from = next - 1;
                }
            } else {
                i += (i - anchor >> 8) + 1;
                continue;
            }
            var len = 4 + self.length(from + 4, at + 4, end);
            const off = at - from;
            if (off != r and !self.pays(.{ .len = len, .off = off })) {
                i += 1;
                continue;
            }
            while (at > anchor and from > 0 and buf[at - 1] == buf[from - 1]) {
                at -= 1;
                from -= 1;
                len += 1;
            }
            self.store(self.buf[anchor..at], len, off);
            i = at + len;
            anchor = i;
            if (i < stop) {
                self.note(at + 2);
                self.note(i - 2);
            }
            while (i < stop) {
                const n = self.repeated(i, self.reps[1], end);
                if (n < 4) break;
                self.store(&.{}, n, self.reps[1]);
                self.note(i);
                i += n;
                anchor = i;
            }
        }
        self.lits.pushSlice(self.buf[anchor..end]);
    }

    // ---- the cheapest of all ways through the matches
    /// Put a position into the binary tree of those with the same first bytes, which is ordered
    /// by what follows; on the way down are the longest matches. Returns how many were found,
    /// each longer than the one before.
    fn climb(self: *Encoder, i: usize, end: usize, found: ?*[64]Found) usize {
        const buf = self.buf.ptr;
        const mask = self.window - 1;
        const tree = self.prev;
        const h = self.slot(i);
        var m: usize = self.head[h];
        self.head[h] = @intCast(i + 1);
        const low = i -| mask;
        var less: usize = 2 * (i & mask);
        var greater = less + 1;
        var n_less: usize = 0;
        var n_greater: usize = 0;
        var best: usize = 3;
        var n: usize = 0;
        var tries = self.p.tries;
        while (m > low and tries > 0) : (tries -= 1) {
            const c = m - 1;
            var len = @min(n_less, n_greater);
            len += self.length(c + len, i + len, end);
            if (len > best) {
                best = len;
                if (found) |f| if (n < f.len) {
                    f[n] = .{ .len = len, .off = i - c };
                    n += 1;
                };
            }
            if (i + len >= end) break; // no telling which is greater
            const pair = 2 * (c & mask);
            if (buf[c + len] < buf[i + len]) {
                tree[less] = @intCast(m);
                n_less = len;
                less = pair + 1;
                m = tree[less];
            } else {
                tree[greater] = @intCast(m);
                n_greater = len;
                greater = pair;
                m = tree[greater];
            }
        }
        tree[less] = 0;
        tree[greater] = 0;
        return n;
    }
    /// What a distance is written as after these ones, and the list that follows.
    fn valueOf(reps: [3]u32, off: u32, zero: bool) u32 {
        if (!zero) {
            for (reps, 1..) |r, k| if (r == off) return @intCast(k);
        } else {
            if (off == reps[1]) return 1;
            if (off == reps[2]) return 2;
            if (off + 1 == reps[0]) return 3;
        }
        return off + 3;
    }
    fn after(reps: [3]u32, off: u32, zero: bool) [3]u32 {
        const c = valueOf(reps, off, zero);
        const k = if (c > 3) 3 else c - 1 + @intFromBool(zero);
        return switch (k) {
            0 => reps,
            1 => .{ reps[1], reps[0], reps[2] },
            else => .{ off, reps[0], reps[1] },
        };
    }
    fn parseOptimal(self: *Encoder) void {
        const first = self.prices == null;
        if (first) {
            const p = u.alloc.create(Prices) catch @panic("oom");
            p.* = .{ .lits = undefined, .codes = undefined };
            self.prices = p;
            for (self.buf[self.done..self.end]) |b| p.seen_lits[b] += 1;
            for (&p.seen, 0..) |*c, k| for (c[0..if (k == 0) 36 else if (k == 1) 29 else 53], 0..) |*n, i| {
                const shares: []const i16 = switch (k) {
                    0 => &tables.literals_length_default_distribution,
                    1 => &tables.offset_codes_default_distribution,
                    else => &tables.match_lengths_default_distribution,
                };
                n.* = @intCast(4 * @abs(shares[i]));
            };
            // a dictionary knows better
            for (&p.seen, &self.enc) |*c, *e| if (e.ready) for (c, e.norm[0..64]) |*n, x| {
                n.* = @intCast(x);
            };
            if (self.huff.ready) for (&p.seen_lits, self.huff.bits) |*n, b| {
                n.* = if (b == 0) 0 else @as(u32, 2048) >> @intCast(b);
            };
            p.update();
        }
        const reps = self.reps;
        self.weigh();
        if (first and self.p.tries >= 128 and self.done == 0) {
            // once more, now that the frequencies are known
            self.prices.?.learn(self.seqs.items, self.lits.items, true);
            self.reps = reps;
            // the tree has these positions already: begin afresh
            @memset(self.head, 0);
            self.weigh();
        }
        self.prices.?.learn(self.seqs.items, self.lits.items, first);
    }
    fn weigh(self: *Encoder) void {
        self.seqs.items.len = 0;
        self.lits.items.len = 0;
        const p = self.prices.?;
        const nodes = self.nodes;
        const buf = self.buf;
        const end = self.end;
        const stop = end - 8;
        var anchor = self.done; // literals from here on are not stored yet
        var i = self.done;
        const enough = self.p.enough;
        while (i < stop) {
            nodes[0] = .{ .price = 0, .match = 0, .off = 0, .lits = @intCast(i - anchor), .reps = self.reps };
            var last: usize = 0;
            var cur: usize = 0;
            var final: ?Found = null; // a match that is taken without looking further
            while (true) : (cur += 1) {
                const at = i + cur;
                if (cur > 0) {
                    const b = &nodes[cur - 1];
                    const price = b.price + p.lits[buf[at - 1]] + p.literals(b.lits + 1) - p.literals(b.lits);
                    if (price < nodes[cur].price) {
                        nodes[cur] = .{ .price = price, .match = b.match, .off = b.off, .lits = b.lits + 1, .reps = b.reps };
                    }
                }
                if (cur > 0 and cur == last) break;
                if (at >= stop) continue;
                const here = nodes[cur];
                var list: [64]Found = undefined;
                const n = self.climb(at, end, &list);
                const zero = here.lits == 0;
                var longest: usize = 0;
                const base = here.price + p.literals(0);
                const choices = [3]u32{ if (zero) here.reps[1] else here.reps[0], if (zero) here.reps[2] else here.reps[1], if (zero) here.reps[0] - 1 else here.reps[2] };
                for (choices, 1..) |off, value| {
                    if (off == 0 or off > at or off >= self.window) continue;
                    if (load(u32, buf.ptr + at) & 0xffffff != load(u32, buf.ptr + at - off) & 0xffffff) continue;
                    const len = 3 + self.length(at - off + 3, at + 3, end);
                    if (len <= longest) continue;
                    longest = len;
                    if (len > enough or cur + len > span) {
                        final = .{ .len = len, .off = off };
                        break;
                    }
                    reach(nodes, &last, cur, base + p.offset(@intCast(value)), p, 3, len, off);
                }
                if (final == null and n > 0 and list[n - 1].len > longest) {
                    if (list[n - 1].len > enough or cur + list[n - 1].len > span) final = list[n - 1] else {
                        var from: usize = 4;
                        for (list[0..n]) |f| {
                            reach(nodes, &last, cur, base + p.offset(@intCast(f.off + 3)), p, from, f.len, f.off);
                            from = f.len + 1;
                        }
                    }
                }
                if (final != null or last == 0) break;
            }
            // back from the end, turning the list round
            var way = cur;
            var next: usize = 0;
            var k = cur;
            while (true) {
                const n = nodes[k];
                if (n.match == 0) break;
                const start = k - n.lits - n.match;
                nodes[k].price = @intCast(next); // now: the node after this one
                next = k;
                way = start;
                k = start;
            }
            while (next != 0) {
                const n = nodes[next];
                const at = i + next - n.lits - n.match;
                self.store(buf[anchor..at], n.match, n.off);
                anchor = at + n.match;
                next = n.price;
            }
            i += cur;
            if (final) |f| {
                self.store(buf[anchor..i], f.len, f.off);
                const to = i + f.len;
                i += 1;
                // the positions inside; of a very long match only the beginning and the end
                if (f.len > 1 << 14) i = to - (1 << 13);
                while (i < to and i < stop) : (i += 1) _ = self.climb(i, end, null);
                i = to;
                anchor = to;
            } else if (cur == 0) i += 1;
        }
        self.lits.pushSlice(buf[anchor..end]);
    }
    /// Matches of these lengths from node `cur`.
    fn reach(nodes: []Node, last: *usize, cur: usize, base: u32, p: *const Prices, shortest: usize, longest: usize, off: usize) void {
        const here = nodes[cur];
        const list = after(here.reps, @intCast(off), here.lits == 0);
        while (last.* < cur + longest) {
            last.* += 1;
            nodes[last.*].price = std.math.maxInt(u32);
        }
        var len = shortest;
        while (len <= longest) : (len += 1) {
            const price = base + p.match(@intCast(len));
            const to = &nodes[cur + len];
            if (price < to.price) to.* = .{ .price = price, .match = @intCast(len), .off = @intCast(off), .lits = 0, .reps = list };
        }
    }
    fn parse(self: *Encoder) void {
        self.seqs.items.len = 0;
        self.lits.items.len = 0;
        const buf = self.buf;
        const end = self.end;
        const stop = end - 8;
        self.estimate();
        var i = self.done;
        var anchor = i;
        var inserted = i;
        while (i < stop) {
            var at = i + 1;
            var len = self.repeated(at, self.reps[0], end);
            var off: usize = self.reps[0];
            var rep = len >= 4;
            const f = self.search(i, end, &inserted);
            if (f.len >= 4 and f.len > len and self.pays(f)) {
                len = f.len;
                off = f.off;
                at = i;
                rep = false;
            }
            if (len < 4) {
                i += (i - anchor >> 8) + 1;
                continue;
            }
            // is it better to start later?
            var tries: usize = 0;
            var j = i;
            while (tries < self.p.lazy and j + 1 < stop and len < self.p.enough) {
                j += 1;
                tries += 1;
                const far: isize = if (rep) 0 else highBit(off + 1);
                const r = self.repeated(j, self.reps[0], end);
                if (r >= 4 and j != at and 3 * @as(isize, @intCast(r)) > 3 * @as(isize, @intCast(len)) - far + 1) {
                    len = r;
                    off = self.reps[0];
                    at = j;
                    rep = true;
                    tries = 0;
                }
                const g = self.search(j, end, &inserted);
                if (g.len >= 4 and self.pays(g) and 4 * @as(isize, @intCast(g.len)) - highBit(g.off + 1) > 4 * @as(isize, @intCast(len)) - (if (rep) 0 else @as(isize, highBit(off + 1))) + 4) {
                    len = g.len;
                    off = g.off;
                    at = j;
                    rep = false;
                    tries = 0;
                }
            }
            while (at > anchor and at > off and buf[at - 1] == buf[at - 1 - off]) {
                at -= 1;
                len += 1;
            }
            self.store(buf[anchor..at], len, off);
            i = at + len;
            anchor = i;
            while (i < stop) {
                const r = self.repeated(i, self.reps[1], end);
                if (r < 4) break;
                self.store(&.{}, r, self.reps[1]);
                i += r;
                anchor = i;
            }
        }
        while (inserted + 8 <= end) : (inserted += 1) _ = self.insert(inserted);
        self.lits.pushSlice(buf[anchor..end]);
    }

    // ---- entropy coding
    fn encode(self: *Encoder) void {
        self.literals();
        const o = &self.out;
        const seqs = self.seqs.items;
        if (seqs.len < 128) o.push(@intCast(seqs.len)) else if (seqs.len < 0x7F00) {
            o.push(@intCast((seqs.len >> 8) + 128));
            o.push(@truncate(seqs.len));
        } else {
            o.push(255);
            o.push(@truncate(seqs.len - 0x7F00));
            o.push(@truncate(seqs.len - 0x7F00 >> 8));
        }
        if (seqs.len == 0) return;
        const codes = u.alloc.alloc([3]u8, seqs.len) catch @panic("oom");
        defer u.alloc.free(codes);
        var counts: [3][64]u32 = @splat(@splat(0));
        for (seqs, codes) |s, *c| {
            c.* = .{ litCode(s.lit), highBit(s.off), matchCode(s.match) };
            for (0..3) |k| counts[k][c[k]] += 1;
        }
        const modes = o.items.len;
        o.push(0);
        for (0..3) |k| {
            const mode = choose(&self.enc[k], &counts[k], @intCast(seqs.len), k, o);
            o.items[modes] |= mode << @intCast(6 - 2 * k);
        }
        var b = Bits{ .out = o };
        var i = seqs.len - 1;
        const e = &self.enc;
        var sm = e[2].start(codes[i][2]);
        var so = e[1].start(codes[i][1]);
        var sl = e[0].start(codes[i][0]);
        extra(&b, seqs[i], codes[i]);
        while (i > 0) {
            i -= 1;
            const c = codes[i];
            e[1].step(&b, &so, c[1]);
            e[2].step(&b, &sm, c[2]);
            e[0].step(&b, &sl, c[0]);
            extra(&b, seqs[i], c);
        }
        e[2].last(&b, sm);
        e[1].last(&b, so);
        e[0].last(&b, sl);
        b.close();
    }
    inline fn extra(b: *Bits, s: Seq, c: [3]u8) void {
        const l = tables.literals_length_code_table[c[0]];
        const m = tables.match_length_code_table[c[2]];
        b.add(s.lit - l[0], l[1]);
        b.add(s.match - m[0], m[1]);
        b.add(s.off, @intCast(c[1])); // without the top bit
    }
    fn litCode(n: u32) u8 {
        if (n < 16) return @intCast(n);
        if (n >= 64) return @as(u8, highBit(n)) + 19;
        return ([48]u8{ 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 20, 20, 21, 21, 21, 21, 22, 22, 22, 22, 22, 22, 22, 22, 23, 23, 23, 23, 23, 23, 23, 23, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24, 24 })[n - 16];
    }
    fn matchCode(len: u32) u8 {
        const n = len - 3;
        if (n < 32) return @intCast(n);
        if (n >= 128) return @as(u8, highBit(n)) + 36;
        if (n < 40) return @intCast(32 + (n - 32) / 2);
        if (n < 48) return @intCast(36 + (n - 40) / 4);
        if (n < 64) return @intCast(38 + (n - 48) / 8);
        return if (n < 96) @intCast(40 + (n - 64) / 16) else 42;
    }
    /// The cheapest table for one kind of code: 0 the default, 1 a single code, 2 its own,
    /// 3 the one before.
    fn choose(enc: *FseEnc, all: *const [64]u32, total: u32, kind: usize, o: *u.Vec(u8)) u8 {
        var top: usize = 63;
        while (all[top] == 0) top -= 1;
        const counts = all[0 .. top + 1];
        const default: []const i16 = ([3][]const i16{ &tables.literals_length_default_distribution, &tables.offset_codes_default_distribution, &tables.match_lengths_default_distribution })[kind];
        const default_log: u6 = if (kind == 1) 5 else 6;
        if (counts[top] == total and total > 2) {
            o.push(@intCast(top));
            enc.build(&.{}, 0);
            enc.ready = false;
            return 1;
        }
        const plain = if (top < default.len) cost(counts, default, default_log) else std.math.inf(f64);
        const most: u6 = if (kind == 1) 8 else 9;
        var used: u32 = 0;
        for (counts) |c| used += @intFromBool(c > 0);
        var log: u6 = @min(most, @max(5, @as(u6, highBit(total)) -| 1));
        while (@as(u32, 1) << @intCast(log) < used) log += 1;
        var norm: [64]i16 = undefined;
        FseEnc.normalize(counts, total, log, norm[0..counts.len]);
        const at = o.items.len;
        FseEnc.describe(norm[0..counts.len], log, o);
        const own = cost(counts, norm[0..counts.len], log) + @as(f64, @floatFromInt(8 * (o.items.len - at)));
        if (enc.ready and cost(counts, enc.norm[0..counts.len], enc.log) <= @min(own, plain)) {
            o.items.len = at;
            return 3;
        }
        enc.ready = true;
        if (used > 1 and own < plain) {
            enc.build(norm[0..counts.len], log);
            return 2;
        }
        o.items.len = at;
        enc.build(default, default_log);
        return 0;
    }
    fn cost(counts: []const u32, norm: []const i16, log: u6) f64 {
        var bits: f64 = 0;
        for (counts, 0..) |c, s| if (c > 0) {
            if (norm[s] == 0) return std.math.inf(f64);
            bits += @as(f64, @floatFromInt(c)) * (@as(f64, @floatFromInt(log)) - @log2(@as(f64, @floatFromInt(@abs(norm[s])))));
        };
        return bits;
    }
    fn literals(self: *Encoder) void {
        const o = &self.out;
        const lits = self.lits.items;
        const at = o.items.len;
        if (lits.len > 0 and std.mem.allEqual(u8, lits, lits[0])) {
            plainHead(o, 1, lits.len);
            o.push(lits[0]);
            return;
        }
        if (lits.len >= 32) {
            var counts: [256]u32 = @splat(0);
            for (lits) |b| counts[b] += 1;
            const size: usize = if (lits.len < 1024) 3 else if (lits.len < 16384) 4 else 5;
            o.pushN(0, size);
            var new = HuffEnc{};
            const made = new.build(&counts, o);
            const table = o.items.len - at - size;
            const again = self.huff.ready and (!made or self.huff.size(&counts) <= new.size(&counts) + table);
            if (again) {
                new = self.huff;
                o.items.len = at + size;
            }
            if (made or again and self.huff.size(&counts) < lits.len) {
                if (size == 3) new.stream(lits, o) else {
                    const jump = o.items.len;
                    o.pushN(0, 6);
                    const each = (lits.len + 3) / 4;
                    for (0..4) |i| {
                        const from = o.items.len;
                        new.stream(lits[each * i .. @min(lits.len, each * (i + 1))], o);
                        if (i < 3) std.mem.writeInt(u16, o.items[jump + 2 * i ..][0..2], @intCast(o.items.len - from), .little);
                    }
                }
                const len = o.items.len - at - size;
                if (len + (lits.len >> 6) + 2 < lits.len) {
                    const bits: u6 = if (size == 3) 10 else if (size == 4) 14 else 18;
                    new.ready = true;
                    self.huff = new;
                    const v = @as(u64, if (again) 3 else 2) | @as(u64, if (size == 3) 0 else size - 2) << 2 | @as(u64, lits.len) << 4 | @as(u64, len) << (4 + bits);
                    for (0..size) |i| o.items[at + i] = @truncate(v >> @intCast(8 * i));
                    return;
                }
            }
            o.items.len = at;
        }
        plainHead(o, 0, lits.len);
        o.pushSlice(lits);
    }
    fn plainHead(o: *u.Vec(u8), kind: u8, n: usize) void {
        if (n < 32) return o.push(kind | @as(u8, @intCast(n << 3)));
        const size: usize = if (n < 4096) 2 else 3;
        const v = kind | (if (size == 2) @as(usize, 4) else 12) | n << 4;
        for (0..size) |i| o.push(@truncate(v >> @intCast(8 * i)));
    }
};
