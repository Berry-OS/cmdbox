// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// bzip2 bunzip2 bzcat - bzip2 compatible compressor / decompressor (own implementation)
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");

const Error = error{ NotBz, Truncated, Corrupt, Crc, NoMem, Io, Unsupported };

// ---------------------------------------------------------------- CRC (MSB first, poly 0x04c11db7)
const crcUpdate = @import("crc32.zig").update;

// ---------------------------------------------------------------- bit reader
const BitReader = struct {
    fd: i32,
    buf: [65536]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,
    acc: u64 = 0,
    nbits: u6 = 0,

    fn fill(self: *BitReader) Error!bool {
        while (true) {
            const r = linux.read(self.fd, &self.buf, self.buf.len);
            if (u.errno(r) == .INTR) continue;
            if (!u.ok(r)) return error.Io;
            if (r == 0) return false;
            self.pos = 0;
            self.end = r;
            return true;
        }
    }

    fn bits(self: *BitReader, n: u6) Error!u32 {
        while (self.nbits < n) {
            if (self.pos >= self.end) {
                if (!try self.fill()) return error.Truncated;
            }
            self.acc = (self.acc << 8) | self.buf[self.pos];
            self.pos += 1;
                self.nbits += 8;
        }
        self.nbits -= n;
        return @intCast((self.acc >> self.nbits) & ((@as(u64, 1) << n) - 1));
    }

    /// Buffer enough for the longest code (20 bits) unless the input ends before that.
    inline fn prepare(self: *BitReader) Error!void {
        if (self.nbits >= 20) return;
        while (self.nbits <= 48) {
            if (self.pos >= self.end and !try self.fill()) return;
            self.acc = (self.acc << 8) | self.buf[self.pos];
            self.pos += 1;
            self.nbits += 8;
        }
    }

    fn bit(self: *BitReader) Error!u1 {
        return @intCast(try self.bits(1));
    }

    fn alignByte(self: *BitReader) void {
        self.nbits -= self.nbits % 8;
    }

    /// true when no more input is available (after alignment)
    fn atEof(self: *BitReader) Error!bool {
        if (self.nbits >= 8) return false;
        if (self.pos < self.end) return false;
        return !(try self.fill());
    }
};

// ---------------------------------------------------------------- decoder
const BLOCK_MAGIC: u64 = 0x314159265359;
const END_MAGIC: u64 = 0x177245385090;

const Out = struct {
    fd: i32,
    discard: bool,
    buf: u.Vec(u8),

    fn flush(self: *Out) Error!void {
        if (self.buf.items.len > 0 and !self.discard) try writeAll(self.fd, self.buf.items);
        self.buf.items.len = 0;
    }

    fn put(self: *Out, d: []const u8) Error!void {
        self.buf.pushSlice(d);
        if (self.buf.items.len >= 1 << 16) try self.flush();
    }
};

fn writeAll(fd: i32, data: []const u8) error{Io}!void {
    if (!(u.File{ .fd = fd }).write(data)) return error.Io;
}

fn magic48(br: *BitReader) Error!u64 {
    const hi = try br.bits(24);
    const lo = try br.bits(24);
    return (@as(u64, hi) << 24) | lo;
}

/// The Huffman-coded symbols of one block: up to six tables, switched every 50 symbols.
const Symbols = struct {
    const quick = 10; // codes up to this length take a single lookup
    br: *BitReader,
    selectors: []const u8,
    group: usize = 0,
    left: usize = 0, // symbols until the next selector
    cur: usize = 0,
    limit: [6][24]i32 = undefined,
    base: [6][24]i32 = undefined,
    perm: [6][258]u16 = undefined,
    min_len: [6]usize = undefined,
    table: [6][1 << quick]u16 = undefined, // symbol << 5 | length; 0 = use the slow path

    fn addTable(self: *Symbols, t: usize, lengths: []const u8) void {
        var mn: usize = 32;
        var mx: usize = 0;
        for (lengths) |l| {
            mn = @min(mn, l);
            mx = @max(mx, l);
        }
        self.min_len[t] = mn;
        makeDecodeTables(&self.limit[t], &self.base[t], &self.perm[t], lengths, mn, mx, lengths.len);
        const table = &self.table[t];
        @memset(table, 0);
        var at: usize = 0;
        for (mn..@min(mx, quick) + 1) |l| for (lengths, 0..) |have, symbol| if (have == l) {
            const n = @as(usize, 1) << @intCast(quick - l);
            if (at + n > table.len) return @memset(table, 0); // not a prefix code: leave it to the slow path
            @memset(table[at..][0..n], @intCast(symbol << 5 | l));
            at += n;
        };
    }

    inline fn next(self: *Symbols) Error!usize {
        if (self.left == 0) {
            if (self.group >= self.selectors.len) return error.Corrupt;
            self.cur = self.selectors[self.group];
            self.group += 1;
            self.left = 50;
        }
        self.left -= 1;
        const br = self.br;
        try br.prepare();
        if (br.nbits >= quick) {
            const e = self.table[self.cur][@as(usize, @truncate(br.acc >> (br.nbits - quick))) & ((1 << quick) - 1)];
            if (e != 0) {
                br.nbits -= @intCast(e & 31);
                return e >> 5;
            }
        }
        return self.slow();
    }
    fn slow(self: *Symbols) Error!usize {
        const t = self.cur;
        var zn = self.min_len[t];
        var zvec: i32 = @intCast(try self.br.bits(@intCast(zn)));
        while (true) {
            if (zn > 20) return error.Corrupt;
            if (zvec <= self.limit[t][zn]) break;
            zn += 1;
            zvec = (zvec << 1) | @as(i32, try self.br.bit());
        }
        const idx = zvec - self.base[t][zn];
        if (idx < 0 or idx >= 258) return error.Corrupt;
        return self.perm[t][@intCast(idx)];
    }
};

fn makeDecodeTables(limit: *[24]i32, base: *[24]i32, perm: *[258]u16, length: []const u8, min_len: usize, max_len: usize, alpha: usize) void {
    var pp: usize = 0;
    var i: usize = min_len;
    while (i <= max_len) : (i += 1) {
        for (0..alpha) |j| if (length[j] == i) {
            perm[pp] = @intCast(j);
            pp += 1;
        };
    }
    @memset(base, 0);
    for (0..alpha) |k| base[length[k] + 1] += 1;
    for (1..24) |k| base[k] += base[k - 1];
    @memset(limit, 0);
    var vec: i32 = 0;
    i = min_len;
    while (i <= max_len) : (i += 1) {
        vec += base[i + 1] - base[i];
        limit[i] = vec - 1;
        vec <<= 1;
    }
    i = min_len + 1;
    while (i <= max_len) : (i += 1) base[i] = ((limit[i - 1] + 1) << 1) - base[i];
}

fn decodeStream(br: *BitReader, out: *Out, first: bool) Error!bool {
    // returns false when no further stream follows
    if (!first) {
        br.alignByte();
        if (try br.atEof()) return false;
    }
    const b = try br.bits(8);
    const z = br.bits(8) catch return if (first) error.NotBz else error.NotBz;
    const h = br.bits(8) catch return error.NotBz;
    const lv = br.bits(8) catch return error.NotBz;
    if (b != 'B' or z != 'Z' or h != 'h' or lv < '1' or lv > '9') {
        if (first) return error.NotBz;
        return error.NotBz;
    }
    const level: u32 = lv - '0';
    const block_max: usize = 100000 * level;
    const tt = u.alloc.alloc(u32, block_max) catch return error.NoMem;
    defer u.alloc.free(tt);
    var combined: u32 = 0;
    while (true) {
        const mg = try magic48(br);
        if (mg == END_MAGIC) {
            const stored = try br.bits(32);
            if (stored != combined) return error.Crc;
            return true;
        }
        if (mg != BLOCK_MAGIC) return error.Corrupt;
        const stored_crc = try br.bits(32);
        if (try br.bit() == 1) return error.Unsupported; // randomised blocks are obsolete
        const orig_ptr = try br.bits(24);
        // symbol map
        var seq_to_unseq: [256]u8 = undefined;
        var n_in_use: usize = 0;
        const in16 = try br.bits(16);
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            if (in16 & (@as(u32, 0x8000) >> @intCast(i)) != 0) {
                const b16 = try br.bits(16);
                var j: usize = 0;
                while (j < 16) : (j += 1) {
                    if (b16 & (@as(u32, 0x8000) >> @intCast(j)) != 0) {
                        seq_to_unseq[n_in_use] = @intCast(i * 16 + j);
                        n_in_use += 1;
                    }
                }
            }
        }
        if (n_in_use == 0) return error.Corrupt;
        const alpha = n_in_use + 2;
        const n_groups = try br.bits(3);
        if (n_groups < 2 or n_groups > 6) return error.Corrupt;
        const n_sel = try br.bits(15);
        if (n_sel < 1) return error.Corrupt;
        const selectors = u.alloc.alloc(u8, n_sel) catch return error.NoMem;
        defer u.alloc.free(selectors);
        var pos = [_]u8{ 0, 1, 2, 3, 4, 5 };
        i = 0;
        while (i < n_sel) : (i += 1) {
            var j: usize = 0;
            while (try br.bit() == 1) {
                j += 1;
                if (j >= n_groups) return error.Corrupt;
            }
            const v = pos[j];
            while (j > 0) : (j -= 1) pos[j] = pos[j - 1];
            pos[0] = v;
            selectors[i] = v;
        }
        // coding tables
        var lens: [6][258]u8 = undefined;
        var t: usize = 0;
        while (t < n_groups) : (t += 1) {
            var curr: i32 = @intCast(try br.bits(5));
            var k: usize = 0;
            while (k < alpha) : (k += 1) {
                while (true) {
                    if (curr < 1 or curr > 20) return error.Corrupt;
                    if (try br.bit() == 0) break;
                    if (try br.bit() == 0) curr += 1 else curr -= 1;
                }
                lens[t][k] = @intCast(curr);
            }
        }
        var symbols = Symbols{ .br = br, .selectors = selectors };
        for (0..n_groups) |g| symbols.addTable(g, lens[g][0..alpha]);
        // MTF / RLE2 decoding
        var yy: [256]u8 = undefined;
        for (0..256) |k| yy[k] = @intCast(k);
        var unzftab = [_]u32{0} ** 256;
        const eob = alpha - 1;
        var nblock: usize = 0;
        var sym = try symbols.next();
        while (true) {
            if (sym == eob) break;
            if (sym <= 1) {
                var es: i64 = -1;
                var nn: i64 = 1;
                while (sym <= 1) {
                    es += if (sym == 0) nn else 2 * nn;
                    nn *= 2;
                    if (nn > 1 << 24) return error.Corrupt;
                    sym = try symbols.next();
                }
                es += 1;
                const uc = seq_to_unseq[yy[0]];
                unzftab[uc] += @intCast(es);
                if (nblock + @as(usize, @intCast(es)) > block_max) return error.Corrupt;
                @memset(tt[nblock..][0..@intCast(es)], uc);
                nblock += @intCast(es);
                continue;
            }
            if (nblock >= block_max) return error.Corrupt;
            const mi = sym - 1;
            if (mi >= n_in_use) return error.Corrupt;
            const v = yy[mi];
            var k = mi;
            while (k > 0) : (k -= 1) yy[k] = yy[k - 1];
            yy[0] = v;
            const uc = seq_to_unseq[v];
            unzftab[uc] += 1;
            tt[nblock] = uc;
            nblock += 1;
            sym = try symbols.next();
        }
        if (orig_ptr >= nblock) return error.Corrupt;
        // inverse BWT
        var cftab: [257]u32 = undefined;
        cftab[0] = 0;
        for (0..256) |k| cftab[k + 1] = cftab[k] + unzftab[k];
        i = 0;
        while (i < nblock) : (i += 1) {
            const uc: u8 = @truncate(tt[i]);
            tt[cftab[uc]] |= @as(u32, @intCast(i)) << 8;
            cftab[uc] += 1;
        }
        var tpos: u32 = tt[orig_ptr] >> 8;
        var crc: u32 = 0xFFFFFFFF;
        var last: i32 = -1;
        var run: u32 = 0;
        var chunk: [4096]u8 = undefined;
        var cn: usize = 0;
        i = 0;
        while (i < nblock) : (i += 1) {
            tpos = tt[tpos];
            const ch: u8 = @truncate(tpos);
            tpos >>= 8;
            if (run == 4) {
                var r: u32 = ch;
                while (r > 0) : (r -= 1) {
                    if (cn == chunk.len) {
                        crc = crcUpdate(crc, chunk[0..cn]);
                        try out.put(chunk[0..cn]);
                        cn = 0;
                    }
                    chunk[cn] = @intCast(last);
                    cn += 1;
                }
                run = 0;
                last = -1;
                continue;
            }
            if (cn == chunk.len) {
                crc = crcUpdate(crc, chunk[0..cn]);
                try out.put(chunk[0..cn]);
                cn = 0;
            }
            chunk[cn] = ch;
            cn += 1;
            if (ch == last) {
                run += 1;
            } else {
                last = ch;
                run = 1;
            }
        }
        crc = crcUpdate(crc, chunk[0..cn]);
        try out.put(chunk[0..cn]);
        crc = ~crc;
        if (crc != stored_crc) return error.Crc;
        combined = ((combined << 1) | (combined >> 31)) ^ crc;
    }
}

// ---------------------------------------------------------------- encoder
const BitWriter = struct {
    out: *u.Vec(u8),
    acc: u64 = 0,
    n: u6 = 0,

    fn put(self: *BitWriter, nbits: u6, value: u32) void {
        self.acc = self.acc << nbits | value;
        self.n += nbits;
        if (self.n >= 32) {
            self.n -= 32;
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @truncate(self.acc >> self.n), .big);
            self.out.pushSlice(&word);
        }
    }

    fn flush(self: *BitWriter) void {
        while (self.n >= 8) {
            self.n -= 8;
            self.out.push(@truncate(self.acc >> self.n));
        }
        if (self.n > 0) self.out.push(@truncate(self.acc << (8 - self.n)));
        self.n = 0;
    }
};

/// Sorts the cyclic rotations of a block. The first `text_depth` bytes are compared directly,
/// eight at a time, which decides nearly everything in ordinary data. What is still equal goes
/// through Larsson-Sadakane prefix doubling, so that repetitive input cannot take forever.
const Rotations = struct {
    I: []u32, // rotations in order; a finished run of k entries starts with `done | k`
    V: []u32, // V[i] = group of rotation i = index of the group's last entry
    h: usize,
    seed: u32 = 1,

    const done: u32 = 1 << 31;
    const text_depth = 2 + 3 * 8;
    const small = 1024; // groups up to this size are sorted with their keys next to each other

    /// eight bytes of rotation i from `depth` on
    inline fn textKey(s: []const u8, i: u32, depth: usize) u64 {
        const at = i + depth;
        if (at + 8 <= s.len) return std.mem.readInt(u64, s[at..][0..8], .big);
        var k: u64 = 0;
        for (0..8) |b| k = k << 8 | s[(at + b) % s.len];
        return k;
    }
    fn random(self: *Rotations, n: usize) usize {
        self.seed = self.seed *% 1664525 +% 1013904223;
        return (self.seed >> 8) % n;
    }
    /// Sort lo..hi, which agree in the first `depth` bytes, by the bytes up to text_depth.
    fn sortText(self: *Rotations, s: []const u8, from: usize, to: usize, depth: usize, keys: *[small]u64) void {
        var lo = from;
        const hi = to;
        const I = self.I;
        while (hi - lo > small and depth < text_depth) {
            const p = [3]u64{ textKey(s, I[lo + self.random(hi - lo)], depth), textKey(s, I[lo + self.random(hi - lo)], depth), textKey(s, I[lo + self.random(hi - lo)], depth) };
            const pivot = @max(@min(p[0], p[1]), @min(@max(p[0], p[1]), p[2]));
            var lt = lo;
            var i = lo;
            var gt = hi;
            while (i < gt) {
                const x = I[i];
                const k = textKey(s, x, depth);
                if (k > pivot) {
                    gt -= 1;
                    I[i] = I[gt];
                    I[gt] = x;
                    continue;
                }
                if (k < pivot) {
                    I[i] = I[lt];
                    I[lt] = x;
                    lt += 1;
                }
                i += 1;
            }
            self.sortText(s, lo, lt, depth, keys);
            self.sortText(s, lt, gt, depth + 8, keys);
            lo = gt;
        }
        if (hi - lo <= 1 or depth == text_depth) {
            if (hi > lo) self.group(lo, hi);
            return;
        }
        self.sortSmall(s, lo, I[lo..hi], depth, keys[0 .. hi - lo]);
    }
    fn sortSmall(self: *Rotations, s: []const u8, base: usize, I: []u32, depth: usize, keys: []u64) void {
        if (I.len == 1 or depth == text_depth) return self.group(base, base + I.len);
        for (I, keys) |i, *k| k.* = textKey(s, i, depth);
        self.sortKeys(keys, I);
        var i: usize = 0;
        while (i < I.len) {
            var j = i + 1;
            while (j < I.len and keys[j] == keys[i]) j += 1;
            self.sortSmall(s, base + i, I[i..j], depth + 8, keys[i..j]);
            i = j;
        }
    }
    fn sortKeys(self: *Rotations, all_keys: []u64, all: []u32) void {
        var keys = all_keys;
        var I = all;
        while (keys.len > 16) {
            const p = [3]u64{ keys[self.random(keys.len)], keys[self.random(keys.len)], keys[self.random(keys.len)] };
            const pivot = @max(@min(p[0], p[1]), @min(@max(p[0], p[1]), p[2]));
            var lt: usize = 0;
            var i: usize = 0;
            var gt = keys.len;
            while (i < gt) {
                // swapped by hand: a small build calls std.mem.swap
                const k = keys[i];
                const x = I[i];
                if (k > pivot) {
                    gt -= 1;
                    keys[i] = keys[gt];
                    I[i] = I[gt];
                    keys[gt] = k;
                    I[gt] = x;
                    continue;
                }
                if (k < pivot) {
                    keys[i] = keys[lt];
                    I[i] = I[lt];
                    keys[lt] = k;
                    I[lt] = x;
                    lt += 1;
                }
                i += 1;
            }
            self.sortKeys(keys[0..lt], I[0..lt]);
            keys = keys[gt..];
            I = I[gt..];
        }
        for (0..keys.len) |n| {
            const k = keys[n];
            const x = I[n];
            var j = n;
            while (j > 0 and keys[j - 1] > k) : (j -= 1) {
                keys[j] = keys[j - 1];
                I[j] = I[j - 1];
            }
            keys[j] = k;
            I[j] = x;
        }
    }

    inline fn key(self: *const Rotations, i: u32) u32 {
        const at = i + self.h;
        return self.V[if (at >= self.V.len) at - self.V.len else at];
    }
    /// entries lo..hi (exclusive) share all keys: make them one group
    fn group(self: *Rotations, lo: usize, hi: usize) void {
        for (self.I[lo..hi]) |i| self.V[i] = @intCast(hi - 1);
        if (hi - lo == 1) self.I[lo] = done | 1;
    }
    /// Split a group by key(), ascending; smaller keys must be regrouped first.
    fn split(self: *Rotations, from: usize, to: usize) void {
        var lo = from;
        const hi = to;
        const I = self.I;
        while (hi - lo > 1) {
            if (hi - lo == 2) {
                // by far the most common size
                const x = I[lo];
                const y = I[lo + 1];
                const kx = self.key(x);
                const ky = self.key(y);
                if (kx == ky) return self.group(lo, hi);
                if (kx > ky) {
                    I[lo] = y;
                    I[lo + 1] = x;
                }
                self.group(lo, lo + 1);
                return self.group(lo + 1, hi);
            }
            // median of three; big groups sample at random so that no input can force deep recursion
            var at = [3]usize{ 0, (hi - lo) / 2, hi - lo - 1 };
            if (hi - lo > 64) for (&at) |*x| {
                x.* = self.random(hi - lo);
            };
            var a = self.key(I[lo + at[0]]);
            const m = self.key(I[lo + at[1]]);
            const z = self.key(I[lo + at[2]]);
            a = @max(@min(a, m), @min(@max(a, m), z));
            var lt = lo;
            var i = lo;
            var gt = hi;
            while (i < gt) {
                const x = I[i];
                const k = self.key(x);
                if (k > a) {
                    gt -= 1;
                    I[i] = I[gt];
                    I[gt] = x;
                    continue;
                }
                if (k < a) {
                    I[i] = I[lt];
                    I[lt] = x;
                    lt += 1;
                }
                i += 1;
            }
            self.split(lo, lt);
            self.group(lt, gt);
            lo = gt;
        }
        if (hi - lo == 1) self.group(lo, hi);
    }
};

/// The large buffers of a block, kept from one block to the next: new ones would have all their
/// pages faulted in again. compressStream gives them back.
const Spare = struct {
    var I: []u32 = &.{};
    var V: []u32 = &.{};

    fn take(comptime T: type, buf: *[]T, n: usize) Error![]T {
        if (buf.len < n) {
            u.alloc.free(buf.*);
            buf.* = &.{};
            buf.* = u.alloc.alloc(T, n) catch return error.NoMem;
        }
        return buf.*[0..n];
    }
    fn release() void {
        inline for (.{ &I, &V }) |buf| {
            u.alloc.free(buf.*);
            buf.* = &.{};
        }
    }
};

/// Burrows-Wheeler transform: returns the row of `s` itself. The last column is left in the
/// first n bytes of Spare.I, whose room after it serves the next stage (see encodeBlock).
fn transform(s: []const u8) Error!u32 {
    const n = s.len;
    // two more entries: room for the last column and the MTF output side by side
    const I = (try Spare.take(u32, &Spare.I, n + 2))[0..n];
    const V = try Spare.take(u32, &Spare.V, n);
    var r = Rotations{ .I = I, .V = V, .h = Rotations.text_depth };
    {
        // counting sort by two bytes, then each bucket on its own
        const starts = u.alloc.alloc(u32, 65537) catch return error.NoMem;
        defer u.alloc.free(starts);
        const keys = u.alloc.create([Rotations.small]u64) catch return error.NoMem;
        defer u.alloc.destroy(keys);
        @memset(starts, 0);
        const pair = struct {
            fn at(t: []const u8, i: usize) usize {
                return @as(usize, t[i]) << 8 | t[if (i + 1 == t.len) 0 else i + 1];
            }
        }.at;
        for (0..n) |i| starts[pair(s, i)] += 1;
        var sum: u32 = 0;
        for (starts) |*e| {
            sum += e.*;
            e.* = sum;
        }
        var i = n;
        while (i > 0) {
            i -= 1;
            const e = &starts[pair(s, i)];
            e.* -= 1;
            I[e.*] = @intCast(i);
        }
        for (starts[0..65536], starts[1..]) |lo, hi| if (lo < hi) r.sortText(s, lo, hi, 2, keys);
    }
    var open = true;
    while (open and r.h < n) : (r.h *= 2) {
        open = false;
        var i: usize = 0;
        while (i < n) {
            var run: usize = 0; // join neighbouring finished runs
            while (i + run < n and I[i + run] & Rotations.done != 0) run += I[i + run] & ~Rotations.done;
            if (run > 0) {
                I[i] = Rotations.done | @as(u32, @intCast(run));
                i += run;
                continue;
            }
            const end = V[I[i]] + 1;
            r.split(i, end);
            open = true;
            i = end;
        }
    }
    // V now ranks every rotation; the members of a remaining group are identical (periodic
    // input), so every row of a group gets the same last byte: it is written at the group's
    // last row (V's value), then copied down to the rows above that no rotation named
    const bytes: [*]u8 = @ptrCast(I.ptr);
    const out = bytes[0..n];
    const ends = bytes[n..][0 .. (n + 7) / 8];
    @memset(ends, 0);
    for (V, 0..) |g, k| {
        out[g] = s[if (k == 0) n - 1 else k - 1];
        ends[g >> 3] |= @as(u8, 1) << @intCast(g & 7);
    }
    var row = n;
    var cur: u8 = 0;
    while (row > 0) {
        row -= 1;
        if (ends[row >> 3] & (@as(u8, 1) << @intCast(row & 7)) != 0) cur = out[row] else out[row] = cur;
    }
    return V[0];
}

/// Huffman code lengths limited to max_len (same scaling trick as the reference implementation).
fn makeCodeLengths(len: []u8, freq: []const u32, max_len: u8) void {
    const alpha = freq.len;
    var weight: [258]u64 = undefined;
    var parent: [516]i32 = undefined;
    var scale: u32 = 0;
    var nodes = u.Vec(struct { w: u64, id: u32 }).init(u.alloc);
    defer nodes.deinit();
    while (true) {
        nodes.items.len = 0;
        for (0..alpha) |i| {
            const f: u64 = if (freq[i] == 0) 1 else freq[i];
            weight[i] = (f << 8) >> @intCast(scale);
            if (weight[i] == 0) weight[i] = 1;
            nodes.push(.{ .w = weight[i], .id = @intCast(i) });
        }
        @memset(&parent, -1);
        var next_id: u32 = @intCast(alpha);
        var wts: [516]u64 = undefined;
        for (0..alpha) |i| wts[i] = weight[i];
        while (nodes.items.len > 1) {
            // pick the two smallest
            var a: usize = 0;
            for (nodes.items, 0..) |nd, i| if (nd.w < nodes.items[a].w or (nd.w == nodes.items[a].w and nd.id < nodes.items[a].id)) {
                a = i;
            };
            const na = nodes.items[a];
            nodes.items[a] = nodes.items[nodes.items.len - 1];
            nodes.items.len -= 1;
            var b: usize = 0;
            for (nodes.items, 0..) |nd, i| if (nd.w < nodes.items[b].w or (nd.w == nodes.items[b].w and nd.id < nodes.items[b].id)) {
                b = i;
            };
            const nb = nodes.items[b];
            nodes.items[b] = nodes.items[nodes.items.len - 1];
            nodes.items.len -= 1;
            parent[na.id] = @intCast(next_id);
            parent[nb.id] = @intCast(next_id);
            wts[next_id] = na.w + nb.w;
            nodes.push(.{ .w = na.w + nb.w, .id = next_id });
            next_id += 1;
        }
        var too_long = false;
        for (0..alpha) |i| {
            var d: u32 = 0;
            var k: i32 = @intCast(i);
            while (parent[@intCast(k)] >= 0) : (d += 1) k = parent[@intCast(k)];
            if (alpha == 1) d = 1;
            len[i] = @intCast(@min(d, 255));
            if (d > max_len) too_long = true;
        }
        if (!too_long) return;
        scale += 1;
    }
}


fn encodeBlock(bw: *BitWriter, blk: []const u8, crc: u32) Error!void {
    const n = blk.len;
    const orig_ptr = try transform(blk);
    // the last column, then the MTF symbols (at most one per byte, and the end): both fit in
    // the rotation array, which is done with
    const room: [*]u8 = @ptrCast(Spare.I.ptr);
    const last_col = room[0..n];
    const mtf: []u16 = @as([*]u16, @ptrCast(@alignCast(room + std.mem.alignForward(usize, n, 2))))[0 .. n + 1];
    var nmtf: usize = 0;
    var in_use = [_]bool{false} ** 256;
    for (blk) |b| in_use[b] = true;
    var unseq_to_seq: [256]u8 = undefined;
    var n_in_use: usize = 0;
    for (0..256) |i| if (in_use[i]) {
        unseq_to_seq[i] = @intCast(n_in_use);
        n_in_use += 1;
    };
    const alpha = n_in_use + 2;
    // MTF + RLE2
    var yy: [256]u8 = undefined;
    for (0..n_in_use) |i| yy[i] = @intCast(i);
    var freq = [_]u32{0} ** 258;
    var zpend: u32 = 0;
    const flushRun = struct {
        fn f(z: *u32, v: []u16, len: *usize, fr: *[258]u32) void {
            if (z.* == 0) return;
            z.* -= 1;
            while (true) {
                const b: u16 = @intCast(z.* & 1);
                v[len.*] = b;
                len.* += 1;
                fr[b] += 1;
                if (z.* < 2) break;
                z.* = (z.* - 2) / 2;
            }
            z.* = 0;
        }
    }.f;
    for (last_col) |b| {
        const sq = unseq_to_seq[b];
        if (yy[0] == sq) {
            zpend += 1;
        } else {
            flushRun(&zpend, mtf, &nmtf, &freq);
            // find the symbol while moving everything before it back by one
            var j: usize = 0;
            var held = sq;
            while (true) : (j += 1) {
                const next = yy[j];
                yy[j] = held;
                held = next;
                if (held == sq) break;
            }
            mtf[nmtf] = @intCast(j + 1);
            nmtf += 1;
            freq[j + 1] += 1;
        }
    }
    flushRun(&zpend, mtf, &nmtf, &freq);
    const eob: u16 = @intCast(n_in_use + 1);
    mtf[nmtf] = eob;
    nmtf += 1;
    freq[eob] += 1;
    // Huffman table selection
    const n_groups: usize = if (nmtf < 200) 2 else if (nmtf < 600) 3 else if (nmtf < 1200) 4 else if (nmtf < 2400) 5 else 6;
    var lens: [6][258]u8 = undefined;
    // initial split by cumulative frequency
    {
        var n_part = n_groups;
        var rem_f: u64 = nmtf;
        var gs: usize = 0;
        while (n_part > 0) : (n_part -= 1) {
            const t_freq: u64 = rem_f / n_part;
            var ge: usize = gs;
            var a_freq: u64 = 0;
            while (a_freq < t_freq and ge < alpha) {
                a_freq += freq[ge];
                ge += 1;
            }
            if (ge > gs and n_part != n_groups and n_part != 1 and ((n_groups - n_part) % 2 == 1)) {
                a_freq -= freq[ge - 1];
                ge -= 1;
            }
            for (0..alpha) |v| lens[n_part - 1][v] = if (v >= gs and v < ge) 0 else 15;
            rem_f -= a_freq;
            gs = ge;
        }
    }
    const n_sel = (nmtf + 49) / 50;
    const selectors = u.alloc.alloc(u8, n_sel) catch return error.NoMem;
    defer u.alloc.free(selectors);
    var iter: usize = 0;
    while (iter < 4) : (iter += 1) {
        var rfreq: [6][258]u32 = undefined;
        for (0..n_groups) |t| @memset(rfreq[t][0..alpha], 0);
        // costs of one symbol in all six tables, ten bits each (50 symbols * 17 bits < 1024)
        var packed_lens: [258]u64 = undefined;
        for (packed_lens[0..alpha], 0..) |*cost, sym| {
            cost.* = 0;
            for (0..n_groups) |t| cost.* |= @as(u64, lens[t][sym]) << @intCast(10 * t);
        }
        var gi: usize = 0;
        var sel_i: usize = 0;
        while (gi < nmtf) : (sel_i += 1) {
            const ge = @min(gi + 50, nmtf);
            var best: usize = 0;
            var best_cost: u32 = std.math.maxInt(u32);
            var costs: u64 = 0;
            for (mtf[gi..ge]) |sym| costs += packed_lens[sym];
            for (0..n_groups) |t| {
                const cost: u32 = @intCast((costs >> @intCast(10 * t)) & 1023);
                if (cost < best_cost) {
                    best_cost = cost;
                    best = t;
                }
            }
            selectors[sel_i] = @intCast(best);
            for (mtf[gi..ge]) |sym| rfreq[best][sym] += 1;
            gi = ge;
        }
        for (0..n_groups) |t| makeCodeLengths(lens[t][0..alpha], rfreq[t][0..alpha], 17);
    }
    // assign codes
    var codes: [6][258]u32 = undefined;
    for (0..n_groups) |t| {
        var mn: u8 = 32;
        var mx: u8 = 0;
        for (lens[t][0..alpha]) |l| {
            mn = @min(mn, l);
            mx = @max(mx, l);
        }
        var vec: u32 = 0;
        var l = mn;
        while (l <= mx) : (l += 1) {
            for (0..alpha) |i| if (lens[t][i] == l) {
                codes[t][i] = vec;
                vec += 1;
            };
            vec <<= 1;
        }
    }
    // header
    bw.put(24, 0x314159);
    bw.put(24, 0x265359);
    bw.put(32, crc);
    bw.put(1, 0);
    bw.put(24, orig_ptr);
    var in16: u32 = 0;
    for (0..16) |i| {
        for (0..16) |j| if (in_use[i * 16 + j]) {
            in16 |= @as(u32, 0x8000) >> @intCast(i);
        };
    }
    bw.put(16, in16);
    for (0..16) |i| {
        if (in16 & (@as(u32, 0x8000) >> @intCast(i)) != 0) {
            var b16: u32 = 0;
            for (0..16) |j| if (in_use[i * 16 + j]) {
                b16 |= @as(u32, 0x8000) >> @intCast(j);
            };
            bw.put(16, b16);
        }
    }
    bw.put(3, @intCast(n_groups));
    bw.put(15, @intCast(n_sel));
    var pos = [_]u8{ 0, 1, 2, 3, 4, 5 };
    for (selectors[0..n_sel]) |s| {
        var j: usize = 0;
        while (pos[j] != s) j += 1;
        var k = j;
        while (k > 0) : (k -= 1) pos[k] = pos[k - 1];
        pos[0] = s;
        for (0..j) |_| bw.put(1, 1);
        bw.put(1, 0);
    }
    for (0..n_groups) |t| {
        var curr: i32 = lens[t][0];
        bw.put(5, @intCast(curr));
        for (0..alpha) |i| {
            while (curr < lens[t][i]) {
                bw.put(2, 2);
                curr += 1;
            }
            while (curr > lens[t][i]) {
                bw.put(2, 3);
                curr -= 1;
            }
            bw.put(1, 0);
        }
    }
    var gi: usize = 0;
    var si: usize = 0;
    while (gi < nmtf) : (si += 1) {
        const ge = @min(gi + 50, nmtf);
        const t = selectors[si];
        for (mtf[gi..ge]) |sym| bw.put(@intCast(lens[t][sym]), codes[t][sym]);
        gi = ge;
    }
}

/// Returns how many bytes went to `out_fd`.
fn compressStream(in_fd: i32, out_fd: i32, level: u32, in_total: *u64) Error!u64 {
    defer Spare.release();
    const block_max: usize = 100000 * level - 19;
    var out = u.Vec(u8).init(u.alloc);
    defer out.deinit();
    var written: u64 = 0;
    var bw = BitWriter{ .out = &out };
    bw.put(24, 0x425A68); // "BZh"
    bw.put(8, '0' + level);
    const blk = u.alloc.alloc(u8, block_max + 16) catch return error.NoMem;
    defer u.alloc.free(blk);
    var n: usize = 0;
    var crc: u32 = 0xFFFFFFFF;
    var combined: u32 = 0;
    var run_byte: u8 = 0;
    var run_len: u32 = 0;
    var input: [65536]u8 = undefined;
    while (true) {
        const r = linux.read(in_fd, &input, input.len);
        if (u.errno(r) == .INTR) continue;
        if (!u.ok(r)) return error.Io;
        if (r == 0) break;
        in_total.* += r;
        var summed: usize = 0; // input[0..summed] is in crc
        for (input[0..r], 0..) |b, i| {
            if (b == run_byte and run_len > 0 and run_len < 255) {
                run_len += 1;
                continue;
            }
            n += putRun(blk[n..], run_byte, run_len);
            run_byte = b;
            run_len = 1;
            if (n >= block_max) {
                crc = ~crcUpdate(crc, input[summed..i]);
                summed = i;
                try encodeBlock(&bw, blk[0..n], crc);
                combined = ((combined << 1) | (combined >> 31)) ^ crc;
                n = 0;
                crc = 0xFFFFFFFF;
                try writeAll(out_fd, out.items);
                written += out.items.len;
                out.items.len = 0;
            }
        }
        crc = crcUpdate(crc, input[summed..r]);
    }
    n += putRun(blk[n..], run_byte, run_len);
    if (n > 0) {
        try encodeBlock(&bw, blk[0..n], ~crc);
        combined = ((combined << 1) | (combined >> 31)) ^ ~crc;
    }
    bw.put(24, 0x177245);
    bw.put(24, 0x385090);
    bw.put(32, combined);
    bw.flush();
    try writeAll(out_fd, out.items);
    return written + out.items.len;
}

/// First run-length stage: four equal bytes are followed by a count of further ones.
inline fn putRun(dst: []u8, byte: u8, len: u32) usize {
    const n = @min(len, 4);
    for (dst[0..n]) |*b| b.* = byte;
    if (len < 4) return n;
    dst[4] = @intCast(len - 4);
    return 5;
}

const usage_text =
    "bzip2, a block-sorting file compressor.  Version 1.0.8, 13-Jul-2019.\n" ++
    "\n" ++
    "   usage: bzip2 [flags and input files in any order]\n" ++
    "\n" ++
    "   -h --help           print this message\n" ++
    "   -d --decompress     force decompression\n" ++
    "   -z --compress       force compression\n" ++
    "   -k --keep           keep (don't delete) input files\n" ++
    "   -f --force          overwrite existing output files\n" ++
    "   -t --test           test compressed file integrity\n" ++
    "   -c --stdout         output to standard out\n" ++
    "   -q --quiet          suppress noncritical error messages\n" ++
    "   -v --verbose        be verbose (a 2nd -v gives more)\n" ++
    "   -L --license        display software version & license\n" ++
    "   -V --version        display software version & license\n" ++
    "   -s --small          use less memory (at most 2500k)\n" ++
    "   -1 .. -9            set block size to 100k .. 900k\n" ++
    "   --fast              alias for -1\n" ++
    "   --best              alias for -9\n" ++
    "\n" ++
    "   If invoked as `bzip2', default action is to compress.\n" ++
    "              as `bunzip2',  default action is to decompress.\n" ++
    "              as `bzcat', default action is to decompress to stdout.\n" ++
    "\n" ++
    "   If no file names are given, bzip2 compresses or decompresses\n" ++
    "   from standard input to standard output.  You can combine\n" ++
    "   short flags, so `-v -4' means the same as -v4 or -4v, &c.\n" ++
    "\n";

const recover_text = "\nYou can use the `bzip2recover' program to attempt to recover\ndata from undamaged sections of corrupted files.\n\n";

const Cfg = struct {
    decomp: bool = false,
    test_: bool = false,
    stdout: bool = false,
    keep: bool = false,
    force: bool = false,
    quiet: bool = false,
    verbose: u32 = 0,
    level: u32 = 9,
    prog: []const u8 = "bzip2",
};

var worst: u8 = 0;

fn fail(code: u8) void {
    if (code > worst) worst = code;
}

fn padName(name: []const u8) []const u8 {
    const s = u.allocPrint(u.alloc, "{s}:", .{name}) catch return name;
    if (s.len >= 8) return s;
    const o = u.alloc.alloc(u8, 8) catch return s;
    @memcpy(o[0..s.len], s);
    @memset(o[s.len..], ' ');
    return o;
}

fn copyMeta(st: u.Stat, fd: i32, path: []const u8) void {
    _ = linux.fchown(fd, st.uid, st.gid);
    _ = linux.fchmod(fd, @intCast(st.mode & 0o7777));
    var times = [2]linux.timespec{ .{ .sec = @intCast(st.atime), .nsec = @intCast(st.atime_nsec) }, .{ .sec = @intCast(st.mtime), .nsec = @intCast(st.mtime_nsec) } };
    _ = linux.utimensat(linux.AT.FDCWD, u.zstr(path), &times, 0);
}

fn decodeAll(in_fd: i32, out: *Out, trailing: *bool) Error!void {
    const br = u.alloc.create(BitReader) catch return error.NoMem;
    defer u.alloc.destroy(br);
    br.* = .{ .fd = in_fd };
    var first = true;
    while (true) {
        const more = decodeStream(br, out, first) catch |e| {
            if (!first and e == error.NotBz) {
                trailing.* = true;
                break;
            }
            if (!first and e == error.Truncated) {
                trailing.* = true;
                break;
            }
            return e;
        };
        first = false;
        if (!more) break;
    }
    try out.flush();
}

const integrity_text = "\nIt is possible that the compressed file(s) have become corrupted.\nYou can use the -tvv option to test integrity of such files.\n";

fn report(cfg: *const Cfg, disp: []const u8, out_name: []const u8, e: Error, is_stdin: bool) void {
    switch (e) {
        error.NotBz => {
            if (cfg.test_) u.errf("{s}: {s}: bad magic number (file not created by bzip2)\n{s}", .{ cfg.prog, disp, recover_text }) else u.errf("{s}: {s} is not a bzip2 file.\n", .{ cfg.prog, disp });
        },
        error.Truncated => {
            if (cfg.test_) {
                u.errf("{s}: {s}: file ends unexpectedly\n{s}", .{ cfg.prog, disp, recover_text });
            } else u.errf("\n{s}: Compressed file ends unexpectedly;\n\tperhaps it is corrupted?  *Possible* reason follows.\n{s}: {s}\n\tInput file = {s}, output file = {s}\n{s}{s}", .{ cfg.prog, cfg.prog, if (is_stdin) "Inappropriate ioctl for device" else "No such file or directory", disp, out_name, integrity_text, recover_text });
        },
        error.Crc, error.Corrupt => {
            if (cfg.test_) u.errf("{s}: {s}: data integrity (CRC) error in data\n{s}", .{ cfg.prog, disp, recover_text }) else u.errf("\n{s}: Data integrity error when decompressing.\n\tInput file = {s}, output file = {s}\n{s}{s}", .{ cfg.prog, disp, out_name, integrity_text, recover_text });
        },
        error.Unsupported => u.errf("{s}: {s}: this stream uses randomised blocks, which are not supported\n", .{ cfg.prog, disp }),
        error.NoMem => u.errf("{s}: Can't allocate enough memory\n", .{cfg.prog}),
        error.Io => u.errf("{s}: I/O or other error, bailing out.  Possible reason follows.\n", .{cfg.prog}),
    }
}

/// -dcf: a file that is not compressed passes unchanged.
fn copyPlain(fd: i32) bool {
    var head: [3]u8 = undefined;
    const n = linux.pread(fd, &head, 3, 0);
    if (!u.ok(n) or n == 3 and std.mem.eql(u8, &head, "BZh")) return false;
    var buf: [65536]u8 = undefined;
    while (true) {
        const got = (u.File{ .fd = fd }).read(&buf);
        if (got == 0) return true;
        u.out(buf[0..got]);
    }
}

fn processOne(cfg: *const Cfg, name: []const u8) void {
    const is_stdin = std.mem.eql(u8, name, "-");
    const disp: []const u8 = if (is_stdin) "(stdin)" else name;
    var st: ?u.Stat = null;
    var in_fd: i32 = 0;
    if (!is_stdin) {
        st = u.stat(name, false);
        if (st == null) {
            u.errf("{s}: Can't open input file {s}: No such file or directory.\n", .{ cfg.prog, name });
            fail(1);
            return;
        }
        const t = st.?.mode & linux.S.IFMT;
        if (t == linux.S.IFDIR) {
            u.errf("{s}: Input file {s} is a directory.\n", .{ cfg.prog, name });
            fail(1);
            return;
        }
        if (t != linux.S.IFREG and !cfg.stdout) {
            u.errf("{s}: Input file {s} is not a normal file.\n", .{ cfg.prog, name });
            fail(1);
            return;
        }
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0);
        if (!u.ok(rc)) {
            u.errf("{s}: Can't open input file {s}: {s}.\n", .{ cfg.prog, name, u.strerr(u.errno(rc)) });
            fail(1);
            return;
        }
        in_fd = @intCast(rc);
    }
    defer if (!is_stdin) {
        _ = linux.close(in_fd);
    };
    const to_stdout = cfg.stdout or is_stdin;
    if (!cfg.decomp and !cfg.test_) {
        // ----- compress
        if (!is_stdin and !cfg.stdout) {
            const sufs = [_][]const u8{ ".bz2", ".bz", ".tbz2", ".tbz" };
            for (sufs) |sf| if (std.mem.endsWith(u8, name, sf)) {
                u.errf("{s}: Input file {s} already has {s} suffix.\n", .{ cfg.prog, name, sf });
                fail(1);
                return;
            };
        }
        if (st) |s0| if (!cfg.stdout and !cfg.force and !cfg.test_ and s0.nlink > 1) {
            u.errf("{s}: Input file {s} has {d} other link{s}.\n", .{ cfg.prog, name, s0.nlink - 1, if (s0.nlink > 2) "s" else "" });
            fail(1);
            return;
        };
        if (to_stdout and u.isTty(1)) {
            u.errf("{s}: I won't write compressed data to a terminal.\n{s}: For help, type: `{s} --help'.\n", .{ cfg.prog, cfg.prog, cfg.prog });
            fail(1);
            return;
        }
        var out_fd: i32 = 1;
        const dest = u.allocPrint(u.alloc, "{s}.bz2", .{name}) catch return;
        if (!to_stdout) {
            if (u.stat(dest, false) != null) {
                if (!cfg.force) {
                    u.errf("{s}: Output file {s} already exists.\n", .{ cfg.prog, dest });
                    fail(1);
                    return;
                }
                _ = linux.unlink(u.zstr(dest));
            }
            const rc = u.open(u.zstr(dest), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
            if (!u.ok(rc)) {
                u.errf("{s}: Can't create output file {s}: {s}.\n", .{ cfg.prog, dest, u.strerr(u.errno(rc)) });
                fail(1);
                return;
            }
            out_fd = @intCast(rc);
        }
        var in_total: u64 = 0;
        const out_total = compressStream(in_fd, out_fd, cfg.level, &in_total) catch |e| {
            report(cfg, disp, "", e, is_stdin);
            if (!to_stdout) {
                _ = linux.close(out_fd);
                _ = linux.unlink(u.zstr(dest));
            }
            fail(2);
            return;
        };
        if (!to_stdout) {
            if (st) |s| copyMeta(s, out_fd, dest);
            _ = linux.close(out_fd);
            if (!cfg.keep) _ = linux.unlink(u.zstr(name));
        }
        if (cfg.verbose >= 1) {
            if (in_total == 0) {
                u.errf("  {s}  no data compressed.\n", .{padName(disp)});
            } else {
                const fi: f64 = @floatFromInt(in_total);
                const fo: f64 = @floatFromInt(out_total);
                u.errf("  {s} {d: >6.3}:1, {d: >6.3} bits/byte, {d: >5.2}% saved, {d} in, {d} out.\n", .{ padName(disp), fi / fo, 8.0 * fo / fi, 100.0 * (1.0 - fo / fi), in_total, out_total });
            }
        }
        return;
    }
    // ----- decompress / test
    if (is_stdin and u.isTty(0)) {
        u.errf("{s}: I won't read compressed data from a terminal.\n{s}: For help, type: `{s} --help'.\n", .{ cfg.prog, cfg.prog, cfg.prog });
        fail(1);
        return;
    }
    var dest: ?[]const u8 = null;
    if (!to_stdout and !cfg.test_) {
        const maps = [_][2][]const u8{ .{ ".bz2", "" }, .{ ".bz", "" }, .{ ".tbz2", ".tar" }, .{ ".tbz", ".tar" } };
        var found = false;
        for (maps) |m| if (std.mem.endsWith(u8, name, m[0]) and name.len > m[0].len) {
            dest = u.allocPrint(u.alloc, "{s}{s}", .{ name[0 .. name.len - m[0].len], m[1] }) catch return;
            found = true;
            break;
        };
        if (!found) {
            if (!cfg.quiet) u.errf("{s}: Can't guess original name for {s} -- using {s}.out\n", .{ cfg.prog, name, name });
            dest = u.allocPrint(u.alloc, "{s}.out", .{name}) catch return;
        }
    }
    if (st) |s0| if (!cfg.stdout and !cfg.force and !cfg.test_ and s0.nlink > 1) {
        u.errf("{s}: Input file {s} has {d} other link{s}.\n", .{ cfg.prog, name, s0.nlink - 1, if (s0.nlink > 2) "s" else "" });
        fail(1);
        return;
    };
    if (cfg.force and to_stdout and !cfg.test_ and copyPlain(in_fd)) return;
    var out_fd: i32 = 1;
    var created = false;
    if (dest) |d| {
        if (u.stat(d, false) != null) {
            if (!cfg.force) {
                u.errf("{s}: Output file {s} already exists.\n", .{ cfg.prog, d });
                fail(1);
                return;
            }
            _ = linux.unlink(u.zstr(d));
        }
        const rc = u.open(u.zstr(d), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        if (!u.ok(rc)) {
            u.errf("{s}: Can't create output file {s}: {s}.\n", .{ cfg.prog, d, u.strerr(u.errno(rc)) });
            fail(1);
            return;
        }
        out_fd = @intCast(rc);
        created = true;
    }
    var out = Out{ .fd = out_fd, .discard = cfg.test_, .buf = u.Vec(u8).init(u.alloc) };
    var trailing = false;
    decodeAll(in_fd, &out, &trailing) catch |e| {
        report(cfg, disp, if (dest) |d| d else "(stdout)", e, is_stdin);
        if (created and e != error.NotBz) u.errf("{s}: Deleting output file {s}, if it exists.\n", .{ cfg.prog, dest.? });
        if (created) {
            _ = linux.close(out_fd);
            _ = linux.unlink(u.zstr(dest.?));
        }
        fail(2);
        return;
    };
    if (trailing and !cfg.quiet) u.errf("{s}: {s}: trailing garbage after EOF ignored\n", .{ cfg.prog, disp });
    if (created) {
        if (st) |s| copyMeta(s, out_fd, dest.?);
        _ = linux.close(out_fd);
        if (!cfg.keep) _ = linux.unlink(u.zstr(name));
    }
    if (cfg.verbose >= 1) {
        if (cfg.verbose >= 2 and cfg.test_) {
            u.errf("  {s} \n    [1: huff+mtf rt+rld]\n    ok\n", .{padName(disp)});
        } else u.errf("  {s} {s}\n", .{ padName(disp), if (cfg.test_) "ok" else "done" });
    }
}

fn runAs(args: []const []const u8, prog_name: []const u8) u8 {
    const name = u.basename(prog_name);
    var cfg = Cfg{};
    cfg.prog = name;
    if (std.mem.eql(u8, name, "bunzip2")) cfg.decomp = true;
    if (std.mem.eql(u8, name, "bzcat")) {
        cfg.decomp = true;
        cfg.stdout = true;
    }
    var files = u.Vec([]const u8).init(u.alloc);
    var done = false;
    for (args) |a| {
        if (done or a.len < 2 or a[0] != '-') {
            files.push(a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            done = true;
            continue;
        }
        if (a[1] == '-') {
            const n = a[2..];
            if (std.mem.eql(u8, n, "decompress")) cfg.decomp = true else if (std.mem.eql(u8, n, "compress")) cfg.decomp = false else if (std.mem.eql(u8, n, "keep")) cfg.keep = true else if (std.mem.eql(u8, n, "force")) cfg.force = true else if (std.mem.eql(u8, n, "test")) {
                cfg.test_ = true;
                cfg.decomp = true;
            } else if (std.mem.eql(u8, n, "stdout")) cfg.stdout = true else if (std.mem.eql(u8, n, "quiet")) cfg.quiet = true else if (std.mem.eql(u8, n, "verbose")) cfg.verbose += 1 else if (std.mem.eql(u8, n, "small")) {} else if (std.mem.eql(u8, n, "fast")) cfg.level = 1 else if (std.mem.eql(u8, n, "best")) cfg.level = 9 else if (std.mem.eql(u8, n, "help")) {
                u.out(usage_text);
                return 0;
            } else if (std.mem.eql(u8, n, "version") or std.mem.eql(u8, n, "license")) {
                u.err("bzip2, a block-sorting file compressor.  Version 1.0.8 (cmdbox), 13-Jul-2019.\n");
                return 0;
            } else {
                u.errf("{s}: Bad flag `{s}'\n", .{ name, a });
                u.err(usage_text);
                return 1;
            }
            continue;
        }
        for (a[1..]) |ch| switch (ch) {
            'd' => cfg.decomp = true,
            'z' => cfg.decomp = false,
            'k' => cfg.keep = true,
            'f' => cfg.force = true,
            't' => {
                cfg.test_ = true;
                cfg.decomp = true;
            },
            'c' => cfg.stdout = true,
            'q' => cfg.quiet = true,
            'v' => cfg.verbose += 1,
            's' => {},
            'h' => {
                u.out(usage_text);
                return 0;
            },
            'L', 'V' => {
                u.err("bzip2, a block-sorting file compressor.  Version 1.0.8 (cmdbox), 13-Jul-2019.\n");
                return 0;
            },
            '1'...'9' => cfg.level = ch - '0',
            else => {
                u.errf("{s}: Bad flag `{s}'\n", .{ name, a });
                u.err(usage_text);
                return 1;
            },
        };
    }
    if (files.items.len == 0) {
        processOne(&cfg, "-");
    } else for (files.items) |f| processOne(&cfg, f);
    return worst;
}

pub fn bzip2(args: []const []const u8) u8 {
    return runAs(args, "bzip2");
}
pub fn bunzip2(args: []const []const u8) u8 {
    return runAs(args, "bunzip2");
}
pub fn bzcat(args: []const []const u8) u8 {
    return runAs(args, "bzcat");
}

/// bzip2recover: every block of a damaged file as a file of its own.
pub fn recover(args: []const []const u8) u8 {
    if (args.len != 1) {
        u.err("bzip2recover: usage is `bzip2recover damaged_file_name'.\n\trestrictions on size of recovered file: None\n");
        return 1;
    }
    const name = args[0];
    const in = @import("input.zig").read(name, false) orelse {
        u.errf("bzip2recover: can't read `{s}'\n", .{name});
        return 1;
    };
    u.err("bzip2recover: searching for block boundaries ...\n");
    const Block = struct { start: usize, end: usize };
    var blocks = u.Vec(Block).init(u.alloc);
    const nbits = in.len * 8;
    var window: u64 = 0;
    var start: ?usize = null;
    const mask = (1 << 48) - 1;
    for (in, 0..) |byte, k| {
        for (0..8) |b| {
            window = window << 1 | (byte >> @intCast(7 - b) & 1);
            const at = k * 8 + b + 1; // bits seen
            if (at < 48 or (window & mask != BLOCK_MAGIC and window & mask != END_MAGIC)) continue;
            const edge = at - 48;
            if (start) |s0| if (edge > s0 + 80) {
                blocks.push(.{ .start = s0, .end = edge });
                u.errf("   block {d} runs from {d} to {d}\n", .{ blocks.items.len, s0, edge - 1 });
            };
            start = if (window & mask == BLOCK_MAGIC) edge else null;
        }
    }
    if (start) |s0| if (nbits > s0 + 80) {
        blocks.push(.{ .start = s0, .end = nbits });
        u.errf("   block {d} runs from {d} to {d} (incomplete)\n", .{ blocks.items.len, s0, nbits });
    };
    if (blocks.items.len == 0) {
        u.err("bzip2recover: sorry, I couldn't find any block boundaries.\n");
        return 1;
    }
    u.err("bzip2recover: splitting into blocks\n");
    const dir = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[0 .. i + 1] else "";
    for (blocks.items, 1..) |b, i| {
        const Bits = struct {
            out: u.Vec(u8),
            acc: u8 = 0,
            n: u4 = 0,
            fn put(self: *@This(), v: u64, count: usize) void {
                for (0..count) |j| {
                    self.acc = self.acc << 1 | @as(u8, @intCast(v >> @intCast(count - 1 - j) & 1));
                    self.n += 1;
                    if (self.n == 8) {
                        self.out.push(self.acc);
                        self.n = 0;
                    }
                }
            }
        };
        var w = Bits{ .out = u.Vec(u8).init(u.alloc) };
        w.out.pushSlice("BZh9");
        var crc: u64 = 0;
        for (b.start..b.end) |at| {
            const bit: u64 = in[at / 8] >> @intCast(7 - at % 8) & 1;
            if (at >= b.start + 48 and at < b.start + 80) crc = crc << 1 | bit;
            w.put(bit, 1);
        }
        w.put(END_MAGIC, 48);
        w.put(crc, 32);
        while (w.n != 0) w.put(0, 1);
        const base = name[dir.len..];
        const out = u.allocPrint(u.alloc, "{s}rec{d:0>5}{s}{s}", .{ dir, i, base, if (std.mem.endsWith(u8, base, ".bz2")) "" else ".bz2" }) catch return 1;
        u.errf("   writing block {d} to `{s}' ...\n", .{ i, out });
        const f = u.File.open(out, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666) orelse {
            u.errf("bzip2recover: can't write `{s}'\n", .{out});
            return 1;
        };
        defer f.close();
        if (!f.write(w.out.items)) return 1;
        w.out.deinit();
    }
    u.err("bzip2recover: finished\n");
    return 0;
}
