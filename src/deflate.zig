// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Raw deflate compressor for gzip and zip: hash chains with lazy matching, the same search
// limits per level as zlib. A state is about 330 KiB, so allocate it.
const std = @import("std");
const Writer = std.Io.Writer;

const wsize = 32768;
const min_match = 3;
const max_match = 258;
const reach = max_match + min_match + 1; // look-ahead needed for a full search
const max_dist = wsize - reach;
const max_syms = 16384; // per block

const Level = struct { good: u16, lazy: u16, nice: u16, chain: u16 };
const levels = [9]Level{
    .{ .good = 4, .lazy = 4, .nice = 8, .chain = 4 }, // 1..3 are greedy, `lazy` does not matter
    .{ .good = 4, .lazy = 5, .nice = 16, .chain = 8 },
    .{ .good = 4, .lazy = 6, .nice = 32, .chain = 32 },
    .{ .good = 4, .lazy = 4, .nice = 16, .chain = 16 },
    .{ .good = 8, .lazy = 16, .nice = 32, .chain = 32 },
    .{ .good = 8, .lazy = 16, .nice = 128, .chain = 128 },
    .{ .good = 8, .lazy = 32, .nice = 128, .chain = 256 },
    .{ .good = 32, .lazy = 128, .nice = 258, .chain = 1024 },
    .{ .good = 32, .lazy = 258, .nice = 258, .chain = 4096 },
};

const Code = struct { sym: u16, extra: u4 };
fn lenCode(l: u32) Code { // l = length - 3
    if (l < 8) return .{ .sym = @intCast(257 + l), .extra = 0 };
    if (l == 255) return .{ .sym = 285, .extra = 0 };
    const e: u4 = @intCast(29 - @clz(l));
    return .{ .sym = @intCast(261 + 4 * @as(u32, e) + ((l >> e) & 3)), .extra = e };
}
fn distCode(d: u32) Code { // d = distance - 1
    if (d < 4) return .{ .sym = @intCast(d), .extra = 0 };
    const e: u4 = @intCast(30 - @clz(d));
    return .{ .sym = @intCast(2 + 2 * @as(u32, e) + ((d >> e) & 1)), .extra = e };
}

/// Code lengths of at most `limit` bits for the symbols with a frequency (Moffat and
/// Katajainen's in-place construction, then the Kraft sum is repaired). At least two symbols
/// get a code, as some decoders insist on it.
fn codeLengths(freq: []u32, lens: []u8, limit: u5) void {
    var syms: [288]u16 = undefined;
    var n: usize = 0;
    for (freq, 0..) |f, i| if (f > 0) {
        syms[n] = @intCast(i);
        n += 1;
    };
    var spare: u16 = 0;
    while (n < 2) : (spare += 1) if (freq[spare] == 0) {
        freq[spare] = 1;
        syms[n] = spare;
        n += 1;
    };
    @memset(lens, 0);
    for (1..n) |i| {
        const s = syms[i];
        var j = i;
        while (j > 0 and freq[s] < freq[syms[j - 1]]) : (j -= 1) syms[j] = syms[j - 1];
        syms[j] = s;
    }
    var a: [288]u32 = undefined;
    for (syms[0..n], 0..) |s, i| a[i] = freq[s];
    // parents
    a[0] += a[1];
    var root: usize = 0;
    var leaf: usize = 2;
    var next: usize = 1;
    while (next + 1 < n) : (next += 1) {
        a[next] = 0;
        for (0..2) |_| {
            if (leaf >= n or (root < next and a[root] < a[leaf])) {
                a[next] += a[root];
                a[root] = @intCast(next);
                root += 1;
            } else {
                a[next] += a[leaf];
                leaf += 1;
            }
        }
    }
    // depths of the inner nodes, then how many leaves there are on each level
    var count: [64]u32 = @splat(0);
    a[n - 2] = 0;
    var i = n - 2;
    while (i > 0) {
        i -= 1;
        a[i] = a[a[i]] + 1;
    }
    var open: u32 = 1;
    var inner: usize = n - 1; // not yet visited
    var depth: u32 = 0;
    while (open > 0) : (depth += 1) {
        var used: u32 = 0;
        while (inner > 0 and a[inner - 1] == depth) : (inner -= 1) used += 1;
        count[@min(depth, limit)] += open - used;
        open = 2 * used;
    }
    var total: u32 = 0;
    for (1..@as(usize, limit) + 1) |l| total += count[l] << @intCast(limit - l);
    while (total > @as(u32, 1) << limit) : (total -= 1) {
        count[limit] -= 1;
        var l = limit - 1;
        while (count[l] == 0) l -= 1;
        count[l] -= 1;
        count[l + 1] += 2;
    }
    var at = n;
    for (1..@as(usize, limit) + 1) |l| for (0..count[l]) |_| {
        at -= 1;
        lens[syms[at]] = @intCast(l);
    };
}

/// Canonical codes, bit-reversed for output.
fn assignCodes(lens: []const u8, codes: []u16) void {
    var next: [17]u16 = @splat(0);
    for (lens) |l| next[l + 1] += 1;
    next[1] = 0; // unused symbols
    for (2..16) |l| next[l] = (next[l] + next[l - 1]) << 1;
    for (lens, codes) |l, *code| if (l > 0) {
        code.* = @bitReverse(next[l]) >> @intCast(16 - l);
        next[l] +%= 1;
    };
}

pub const Deflate = struct {
    out: *Writer,
    level: Level,
    greedy: bool,
    // the window: data[0..end] is input, everything before pos is indexed
    data: [2 * wsize + 8]u8,
    head: [wsize]u16, // most recent position of each hash; 0 = none
    prev: [wsize]u16, // the position before, by position % wsize
    pos: usize,
    end: usize,
    // the match found at pos - 1, or a literal there
    pending: bool,
    last_len: usize,
    last_dist: usize,
    // the block being collected: distance << 16 | length - 3, or a literal byte
    syms: [max_syms]u32,
    nsyms: usize,
    lit_freq: [286]u32,
    dist_freq: [30]u32,
    raw_start: isize, // where its input starts; negative: no longer in the window
    raw_len: usize,
    bits: u64,
    nbits: u6,
    buf: [4096]u8,
    len: usize,

    pub fn init(self: *Deflate, out: *Writer, level: usize) void {
        self.out = out;
        self.level = levels[level - 1];
        self.greedy = level <= 3;
        @memset(&self.head, 0);
        @memset(self.data[2 * wsize ..], 0);
        self.pos = 0;
        self.end = 0;
        self.pending = false;
        self.last_len = min_match - 1;
        self.last_dist = 0;
        self.raw_start = 0;
        self.bits = 0;
        self.nbits = 0;
        self.len = 0;
        self.newBlock();
    }

    pub fn write(self: *Deflate, input: []const u8) Writer.Error!void {
        var rest = input;
        while (rest.len > 0) {
            if (self.end == 2 * wsize) self.slide();
            const n = @min(rest.len, 2 * wsize - self.end);
            @memcpy(self.data[self.end..][0..n], rest[0..n]);
            self.end += n;
            rest = rest[n..];
            try self.run(reach);
        }
    }

    pub fn finish(self: *Deflate) Writer.Error!void {
        try self.run(1);
        if (self.pending) try self.literal(self.data[self.pos - 1]);
        try self.block(true);
        try self.alignByte();
        try self.out.writeAll(self.buf[0..self.len]);
    }

    fn slide(self: *Deflate) void {
        @memcpy(self.data[0..wsize], self.data[wsize..][0..wsize]);
        self.pos -= wsize;
        self.end -= wsize;
        self.raw_start -= wsize;
        const V = @Vector(16, u16);
        for ([_]*[wsize]u16{ &self.head, &self.prev }) |table| {
            var i: usize = 0;
            while (i < wsize) : (i += 16) {
                const v: V = table[i..][0..16].*;
                table[i..][0..16].* = v -| @as(V, @splat(wsize));
            }
        }
    }

    inline fn load(comptime T: type, p: [*]const u8) T {
        return std.mem.readInt(T, p[0..@sizeOf(T)], .little);
    }

    /// Index position p; returns the previous one with the same hash.
    inline fn insert(self: *Deflate, p: usize) usize {
        const h = ((load(u32, self.data[p..].ptr) << 8) *% 0x9E3779B1) >> 17;
        const old = self.head[h];
        self.prev[p % wsize] = old;
        self.head[h] = @intCast(p);
        return old;
    }

    /// The longest match at pos that beats `floor` bytes; 0 if there is none.
    fn search(self: *Deflate, first: usize, floor: usize, limit: usize) struct { len: usize, dist: usize } {
        const here = self.data[self.pos..].ptr;
        const oldest = self.pos -| max_dist;
        const nice = @min(self.level.nice, limit);
        var chain: usize = if (floor >= self.level.good) self.level.chain / 4 else self.level.chain;
        var best = floor;
        var dist: usize = 0;
        var cand = first;
        if (best >= limit) return .{ .len = 0, .dist = 0 };
        var tail = load(u16, here + best - 1);
        while (cand > oldest) {
            const there = self.data[cand..].ptr;
            if (load(u16, there + best - 1) == tail) {
                var n: usize = 0;
                while (n < limit) {
                    const diff = load(u64, here + n) ^ load(u64, there + n);
                    if (diff != 0) {
                        n += @ctz(diff) / 8;
                        break;
                    }
                    n += 8;
                }
                n = @min(n, limit);
                if (n > best) {
                    best = n;
                    dist = self.pos - cand;
                    if (n >= nice) break;
                    tail = load(u16, here + best - 1);
                }
            }
            chain -= 1;
            if (chain == 0) break;
            cand = self.prev[cand % wsize];
        }
        return .{ .len = if (dist > 0) best else 0, .dist = dist };
    }

    /// Compress until fewer than `keep` bytes are left.
    fn run(self: *Deflate, keep: usize) Writer.Error!void {
        while (self.end - self.pos >= keep) {
            const limit = @min(self.end - self.pos, max_match);
            const cand = if (limit >= min_match) self.insert(self.pos) else 0;
            if (self.greedy) {
                const m = self.search(cand, min_match - 1, limit);
                if (m.len == 0) {
                    self.pos += 1;
                    try self.literal(self.data[self.pos - 1]);
                    continue;
                }
                self.index(self.pos + 1, m.len - 1);
                self.pos += m.len;
                try self.match(m.len, m.dist);
                continue;
            }
            // a match is only used when the next position has no longer one
            const before = self.last_len;
            const before_dist = self.last_dist;
            self.last_len = min_match - 1;
            if (cand > 0 and before < self.level.lazy) {
                const m = self.search(cand, before, limit);
                if (m.len > min_match or m.len == min_match and m.dist <= 4096) {
                    self.last_len = m.len;
                    self.last_dist = m.dist;
                }
            }
            if (before >= min_match and self.last_len <= before) {
                self.index(self.pos + 1, before - 2);
                self.pos += before - 1;
                self.pending = false;
                self.last_len = min_match - 1;
                try self.match(before, before_dist);
                continue;
            }
            self.pos += 1;
            if (self.pending) try self.literal(self.data[self.pos - 2]);
            self.pending = true;
        }
    }

    fn index(self: *Deflate, from: usize, n: usize) void {
        const stop = @min(from + n, self.end -| (min_match - 1));
        var p = from;
        while (p < stop) : (p += 1) _ = self.insert(p);
    }

    fn literal(self: *Deflate, byte: u8) Writer.Error!void {
        self.lit_freq[byte] += 1;
        self.raw_len += 1;
        try self.symbol(byte);
    }
    fn match(self: *Deflate, len: usize, dist: usize) Writer.Error!void {
        self.lit_freq[lenCode(@intCast(len - min_match)).sym] += 1;
        self.dist_freq[distCode(@intCast(dist - 1)).sym] += 1;
        self.raw_len += len;
        try self.symbol(@intCast(dist << 16 | (len - min_match)));
    }
    inline fn symbol(self: *Deflate, s: u32) Writer.Error!void {
        self.syms[self.nsyms] = s;
        self.nsyms += 1;
        if (self.nsyms == max_syms) try self.block(false);
    }

    fn newBlock(self: *Deflate) void {
        self.nsyms = 0;
        self.raw_len = 0;
        @memset(&self.lit_freq, 0);
        @memset(&self.dist_freq, 0);
        self.lit_freq[256] = 1;
    }

    inline fn put(self: *Deflate, value: u32, n: u5) Writer.Error!void {
        self.bits |= @as(u64, value) << self.nbits;
        self.nbits += n;
        if (self.nbits >= 32) {
            if (self.len + 4 > self.buf.len) try self.drain();
            std.mem.writeInt(u32, self.buf[self.len..][0..4], @truncate(self.bits), .little);
            self.len += 4;
            self.bits >>= 32;
            self.nbits -= 32;
        }
    }
    fn drain(self: *Deflate) Writer.Error!void {
        try self.out.writeAll(self.buf[0..self.len]);
        self.len = 0;
    }
    /// Pad to a byte boundary and empty the bit buffer.
    fn alignByte(self: *Deflate) Writer.Error!void {
        if (self.len + 4 > self.buf.len) try self.drain();
        while (self.nbits > 0) {
            self.buf[self.len] = @truncate(self.bits);
            self.len += 1;
            self.bits >>= 8;
            self.nbits -|= 8;
        }
    }

    /// Write the collected symbols in the cheapest of the three formats.
    fn block(self: *Deflate, final: bool) Writer.Error!void {
        const last = @intFromBool(final);
        var lens: [286 + 30]u8 = undefined;
        codeLengths(&self.lit_freq, lens[0..286], 15);
        codeLengths(&self.dist_freq, lens[286..], 15);
        var nlit: usize = 286;
        while (lens[nlit - 1] == 0) nlit -= 1;
        var ndist: usize = 30;
        while (lens[286 + ndist - 1] == 0) ndist -= 1;

        // the code lengths, run-length coded: symbol | repeat count << 8
        var runs: [286 + 30]u16 = undefined;
        var nruns: usize = 0;
        var run_freq: [19]u32 = @splat(0);
        var all: [286 + 30]u8 = undefined;
        @memcpy(all[0..nlit], lens[0..nlit]);
        @memcpy(all[nlit..][0..ndist], lens[286..][0..ndist]);
        var i: usize = 0;
        while (i < nlit + ndist) {
            const l = all[i];
            var n: usize = 1;
            while (i + n < nlit + ndist and all[i + n] == l) n += 1;
            i += n;
            if (l != 0) {
                runs[nruns] = l;
                nruns += 1;
                run_freq[l] += 1;
                n -= 1;
            }
            while (n > 0) {
                var sym: u16 = l;
                var take: usize = 1;
                if (l != 0 and n >= 3) {
                    sym = 16;
                    take = @min(n, 6);
                } else if (l == 0 and n >= 11) {
                    sym = 18;
                    take = @min(n, 138);
                } else if (l == 0 and n >= 3) {
                    sym = 17;
                    take = n;
                }
                runs[nruns] = sym | @as(u16, @intCast(take)) << 8;
                nruns += 1;
                run_freq[sym] += 1;
                n -= take;
            }
        }
        const repeat_bits = [3]u5{ 2, 3, 7 };
        const repeat_min = [3]u16{ 3, 3, 11 };
        var run_lens: [19]u8 = undefined;
        codeLengths(&run_freq, &run_lens, 7);
        const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
        var norder: usize = 19;
        while (norder > 4 and run_lens[order[norder - 1]] == 0) norder -= 1;

        // sizes in bits; extra bits cost the same with both tables
        var dynamic: usize = 14 + 3 * norder;
        for (runs[0..nruns]) |r| {
            const sym = r & 255;
            dynamic += run_lens[sym];
            if (sym >= 16) dynamic += repeat_bits[sym - 16];
        }
        var fixed: usize = 0;
        var extra: usize = 0;
        for (self.lit_freq, 0..) |f, s| {
            dynamic += f * lens[s];
            fixed += f * fixedLen(s);
            if (s >= 265 and s < 285) extra += f * ((s - 261) / 4);
        }
        for (self.dist_freq, 0..) |f, s| {
            dynamic += f * lens[286 + s];
            fixed += f * 5;
            if (s >= 4) extra += f * ((s - 2) / 2);
        }
        const start = self.raw_start;
        self.raw_start += @intCast(self.raw_len);
        if (start >= 0 and self.raw_len <= 65535 and self.raw_len > 0 and self.raw_len * 8 + 40 <= @min(dynamic, fixed) + extra) {
            const n: u32 = @intCast(self.raw_len);
            try self.put(last, 3);
            try self.alignByte();
            try self.put(n, 16);
            try self.put(n ^ 0xffff, 16);
            try self.drain();
            try self.out.writeAll(self.data[@intCast(start)..][0..n]);
            return self.newBlock();
        }
        if (fixed <= dynamic) {
            try self.put(@as(u32, last) | 1 << 1, 3);
            for (lens[0..286], 0..) |*l, s| l.* = fixedLen(s);
            @memset(lens[286..], 5);
        } else {
            try self.put(@as(u32, last) | 2 << 1, 3);
            try self.put(@intCast(nlit - 257), 5);
            try self.put(@intCast(ndist - 1), 5);
            try self.put(@intCast(norder - 4), 4);
            for (order[0..norder]) |s| try self.put(run_lens[s], 3);
            var run_codes: [19]u16 = undefined;
            assignCodes(&run_lens, &run_codes);
            for (runs[0..nruns]) |r| {
                const sym = r & 255;
                try self.put(run_codes[sym], @intCast(run_lens[sym]));
                if (sym >= 16) try self.put((r >> 8) - repeat_min[sym - 16], repeat_bits[sym - 16]);
            }
        }
        var codes: [288 + 30]u16 = undefined;
        if (fixed <= dynamic) {
            // codes 286 and 287 are never used but count in the numbering
            var all_lens: [288]u8 = undefined;
            for (&all_lens, 0..) |*l, s| l.* = fixedLen(s);
            assignCodes(&all_lens, codes[0..288]);
        } else assignCodes(lens[0..286], codes[0..286]);
        assignCodes(lens[286..], codes[288..]);
        for (self.syms[0..self.nsyms]) |s| {
            if (s < 256) {
                try self.put(codes[s], @intCast(lens[s]));
                continue;
            }
            const l = lenCode(s & 0xffff);
            const d = distCode((s >> 16) - 1);
            try self.put(codes[l.sym], @intCast(lens[l.sym]));
            if (l.extra > 0) try self.put(low(s, l.extra), l.extra);
            try self.put(codes[288 + d.sym], @intCast(lens[286 + d.sym]));
            if (d.extra > 0) try self.put(low((s >> 16) - 1, d.extra), d.extra);
        }
        try self.put(codes[256], @intCast(lens[256]));
        self.newBlock();
    }
    inline fn low(v: u32, n: u4) u32 {
        return v & ((@as(u32, 1) << n) - 1);
    }
    fn fixedLen(s: usize) u8 {
        return if (s < 144) 8 else if (s < 256) 9 else if (s < 280) 7 else 8;
    }
};

test "round trip" {
    const Inflate = @import("inflate.zig").Inflate;
    const a = std.testing.allocator;
    var rnd = std.Random.DefaultPrng.init(1);
    const r = rnd.random();
    const z = try a.create(Deflate);
    defer a.destroy(z);
    const x = try a.create(Inflate);
    defer a.destroy(x);
    for (0..108) |round| {
        const data = try a.alloc(u8, switch (round % 4) {
            0 => round / 4,
            1 => r.uintLessThan(usize, 2000),
            else => r.uintLessThan(usize, 300_000),
        });
        defer a.free(data);
        const kind = r.uintLessThan(u8, 5);
        for (data, 0..) |*b, i| b.* = switch (kind) {
            0 => r.int(u8),
            1 => 'a',
            2 => "abc \n"[r.uintLessThan(usize, 5)],
            3 => if (i > 40_000 and r.uintLessThan(u8, 50) != 0) data[i - 1 - r.uintLessThan(usize, 3) * 16_000] else r.int(u8),
            else => if (r.uintLessThan(u16, 400) == 0) r.int(u8) else @truncate(i / 256),
        };
        var out = Writer.Allocating.init(a);
        defer out.deinit();
        z.init(&out.writer, round % 9 + 1);
        var at: usize = 0;
        while (at < data.len) {
            const n = @min(data.len - at, 1 + r.uintLessThan(usize, 70_000));
            try z.write(data[at..][0..n]);
            at += n;
        }
        try z.finish();
        const buf = try a.alloc(u8, out.written().len + 16);
        defer a.free(buf);
        @memcpy(buf[0..out.written().len], out.written());
        var in = std.Io.Reader.fixed(buf[0..out.written().len]);
        x.init(&in);
        at = 0;
        while (try x.next()) |bytes| {
            try std.testing.expectEqualSlices(u8, data[at..][0..bytes.len], bytes);
            at += bytes.len;
        }
        try std.testing.expectEqual(data.len, at);
    }
}
