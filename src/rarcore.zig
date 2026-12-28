// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// rarcore.zig - shared RAR machinery: bit input, Huffman, sliding window with
// post-processing filters, and the RAR 5.x/7.x LZ decoder.
const std = @import("std");
const u = @import("util.zig");
const Crc32 = @import("crc32.zig").Crc32;
const au = @import("arcutil.zig");
const cs = @import("charset.zig");
const rar3 = @import("rar3.zig");
const ac = @import("arccrypt.zig");
const linux = std.os.linux;

// ---------------------------------------------------------------
// encryption + multi-volume plumbing
// ---------------------------------------------------------------
pub const Cipher = struct {
    rar5: bool,
    salt: [16]u8 = [_]u8{0} ** 16, // RAR 3/4 use the first 8 bytes
    iv: [16]u8 = [_]u8{0} ** 16,
    lg2: u8 = 0,
    has_check: bool = false,
    check: [12]u8 = [_]u8{0} ** 12,
    tweak: bool = false, // RAR 5: stored CRC32 is keyed with the password
};

/// one contiguous piece of packed data (a file occupies one piece per volume)
pub const Seg = struct { fd: i32, off: u64, len: u64, enc: ?Cipher = null };

pub const Keys = struct { key: [32]u8, iv: [16]u8, hash_key: [32]u8, check: [8]u8 };

pub var password: ?[]const u8 = null;
pub var pw_given = false; // -p<pw> on the command line: never prompt
var pw_tries: u32 = 0;
var pw_denied = false;

/// the password to use; asks on the terminal when none was supplied
pub fn getPassword(retry: bool) ?[]const u8 {
    if (password != null and !retry) return password;
    if (pw_given or pw_denied or pw_tries >= 3) return null;
    pw_tries += 1;
    const pw = ac.askPassword("Enter password: ") orelse {
        pw_denied = true;
        return null;
    };
    password = pw;
    if (keycache_ready) keycache.items.len = 0;
    return pw;
}

const KeyEnt = struct { c: Cipher, pw: []const u8, k: Keys };
var keycache: u.Vec(KeyEnt) = undefined;
var keycache_ready = false;

pub fn keysFor(c: Cipher) ?Keys {
    const pw = password orelse return null;
    if (!keycache_ready) {
        keycache = u.Vec(KeyEnt).init(u.alloc);
        keycache_ready = true;
    }
    for (keycache.items) |ke| {
        if (ke.c.rar5 == c.rar5 and ke.c.lg2 == c.lg2 and std.mem.eql(u8, &ke.c.salt, &c.salt) and std.mem.eql(u8, ke.pw, pw)) return ke.k;
    }
    var k: Keys = undefined;
    if (c.rar5) {
        const r = ac.rar5Kdf(pw, c.salt, c.lg2);
        k = .{ .key = r.key, .iv = c.iv, .hash_key = r.hash_key, .check = r.check };
    } else {
        const r = ac.rar4Kdf(pw, c.salt[0..8].*);
        k = .{ .key = [_]u8{0} ** 32, .iv = r.iv, .hash_key = undefined, .check = undefined };
        @memcpy(k.key[0..16], &r.key);
    }
    keycache.push(.{ .c = c, .pw = pw, .k = k });
    return k;
}

pub fn passwordMatches(c: Cipher) bool {
    if (!c.rar5 or !c.has_check) return true;
    const k = keysFor(c) orelse return false;
    if (!std.mem.eql(u8, &k.check, c.check[0..8])) return false;
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&k.check, &h, .{});
    return std.mem.eql(u8, h[0..4], c.check[8..12]);
}

pub fn forgetPassword() void {
    password = null;
}

pub const PwState = enum { ok, none, wrong };

/// make sure a password that fits this cipher is loaded (RAR 5 has a check value;
/// for RAR 3/4 a wrong password is only noticed by the checksum)
pub fn ensurePassword(c: Cipher) PwState {
    var retry = false;
    while (true) {
        _ = getPassword(retry) orelse return if (password == null) .none else .wrong;
        if (passwordMatches(c)) return .ok;
        if (pw_given) return .wrong;
        u.err("unrar: the specified password is incorrect\n");
        retry = true;
        if (pw_tries >= 3) return .wrong;
    }
}

pub fn addSeg(e: *Entry, s: Seg) void {
    const n = u.alloc.alloc(Seg, e.segs.len + 1) catch return;
    @memcpy(n[0..e.segs.len], e.segs);
    n[e.segs.len] = s;
    e.segs = n;
    e.psize += s.len;
}

/// append a file header; a continuation (split_before) joins the previous entry
pub fn addEntry(entries: *u.Vec(Entry), e: Entry) void {
    if (e.split_before and entries.items.len > 0) {
        const last = &entries.items[entries.items.len - 1];
        if (last.split_after and std.mem.eql(u8, last.name, e.name)) {
            for (e.segs) |sg| addSeg(last, sg);
            last.split_after = e.split_after;
            if (e.has_crc) {
                last.crc = e.crc;
                last.has_crc = true;
            }
            if (e.size_known and e.usize >= last.usize) last.usize = e.usize;
            return;
        }
    }
    entries.push(e);
}

pub const Entry = struct {
    segs: []const Seg = &.{},
    name: []const u8 = "",
    uname: []const u8 = "",
    usize: u64 = 0,
    psize: u64 = 0,
    crc: u32 = 0,
    has_crc: bool = false,
    mtime: i64 = 0,
    attr: u32 = 0,
    host: u8 = 0,
    is_dir: bool = false,
    size_known: bool = true,
    solid: bool = false,
    method: u8 = 0, // 0 = stored
    unp_ver: u8 = 0,
    split_before: bool = false,
    split_after: bool = false,
    encrypted: bool = false,
    dict: u64 = 0,
    redir_type: u8 = 0,
    redir: ?[]const u8 = null,
    unicode: bool = false, // RAR 2.9-4.x: name carries a wide-character part
};

pub const Result = enum { ok, crc, corrupt, unsupported, write, skipped };

pub fn resultMsg(r: Result) []const u8 {
    return switch (r) {
        .ok => "OK",
        .crc => "CRC failed",
        .corrupt => "corrupt data",
        .unsupported => "unsupported compression method",
        .write => "write error",
        .skipped => "depends on a skipped file",
    };
}

pub fn finishName(e: *Entry, ver: u8, charset: cs.Charset) void {
    var out = u.Vec(u8).init(u.alloc);
    if (ver == 5) {
        cs.toUtf8(.utf8, e.name, &out);
    } else {
        rar3.nameToUtf8(e, charset, &out);
    }
    for (out.items) |*c| if (c.* == '\\' and ver != 5) {
        c.* = '/';
    };
    e.uname = out.items;
}

// ---------------------------------------------------------------
// bit input (MSB first)
// ---------------------------------------------------------------
pub const BitIn = struct {
    segs: []const Seg = &.{},
    next_seg: usize = 0,
    seg_fd: i32 = -1,
    seg_pos: u64 = 0,
    seg_left: u64 = 0,
    cbc: ?ac.Cbc = null,
    remaining: u64 = 0,
    buf: [65536]u8 = undefined,
    bpos: usize = 0,
    blen: usize = 0,
    acc: u64 = 0,
    nbits: u32 = 0,
    fed: u64 = 0,
    over: bool = false, // prefetched past the end of the packed data
    total: u64 = 0,
    bad: bool = false,

    pub fn start(self: *BitIn, segs: []const Seg) void {
        var t: u64 = 0;
        for (segs) |sg| t += sg.len;
        self.* = .{ .segs = segs, .remaining = t, .total = t };
    }
    fn refill(self: *BitIn) bool {
        while (self.seg_left == 0) {
            if (self.next_seg >= self.segs.len) return false;
            const sg = self.segs[self.next_seg];
            self.next_seg += 1;
            self.seg_fd = sg.fd;
            self.seg_pos = sg.off;
            self.seg_left = sg.len;
            self.cbc = null;
            if (sg.enc) |c| {
                const k = keysFor(c) orelse {
                    self.bad = true;
                    self.seg_left = 0;
                    self.next_seg = self.segs.len;
                    return false;
                };
                self.cbc = if (c.rar5) ac.Cbc.init256(k.key, c.iv) else ac.Cbc.init128(k.key[0..16].*, k.iv);
                self.seg_left &= ~@as(u64, 15);
            }
        }
        const want: usize = @intCast(@min(@as(u64, self.buf.len), self.seg_left));
        if (!au.preadAll(self.seg_fd, self.buf[0..want], self.seg_pos)) {
            self.seg_left = 0;
            self.next_seg = self.segs.len;
            self.remaining = 0;
            return false;
        }
        if (self.cbc) |*c| c.decrypt(self.buf[0..want]);
        self.seg_pos += want;
        self.seg_left -= want;
        self.remaining -= want;
        self.bpos = 0;
        self.blen = want;
        return true;
    }
    pub inline fn fill(self: *BitIn) void {
        while (self.nbits <= 56) {
            var b: u64 = 0;
            if (self.bpos < self.blen) {
                b = self.buf[self.bpos];
                self.bpos += 1;
            } else if (self.refill()) {
                b = self.buf[self.bpos];
                self.bpos += 1;
            } else self.over = true;
            self.acc |= b << @intCast(56 - self.nbits);
            self.nbits += 8;
            self.fed += 1;
        }
    }
    pub inline fn peek(self: *BitIn, n: u6) u64 {
        return self.acc >> @intCast(64 - @as(u7, n));
    }
    pub inline fn skip(self: *BitIn, n: u32) void {
        self.acc <<= @intCast(n);
        self.nbits -= n;
    }
    pub inline fn bits(self: *BitIn, n: u6) u64 {
        if (n == 0) return 0;
        self.fill();
        const v = self.peek(n);
        self.skip(n);
        return v;
    }
    pub fn consumed(self: *const BitIn) u64 {
        return self.fed * 8 - self.nbits;
    }
    pub fn alignByte(self: *BitIn) void {
        self.skip(self.nbits % 8);
    }
    /// true once more bits were consumed than the packed area holds
    pub fn overrun(self: *const BitIn) bool {
        return self.consumed() > self.total * 8;
    }
};

// ---------------------------------------------------------------
// canonical Huffman decoder (max code length 15)
// ---------------------------------------------------------------
pub const Huff = struct {
    count: [16]u16 = @splat(0),
    first: [16]u32 = @splat(0),
    idx: [16]u16 = @splat(0),
    sym: [320]u16 = @splat(0),
    quick: [1024]u16 = @splat(0),
    ok: bool = false,

    pub fn build(self: *Huff, lens: []const u8) void {
        self.count = @splat(0);
        self.quick = @splat(0);
        for (lens) |l| self.count[l] += 1;
        self.count[0] = 0;
        var code: u32 = 0;
        var index: u16 = 0;
        var offs: [16]u16 = undefined;
        for (1..16) |l| {
            self.first[l] = code;
            self.idx[l] = index;
            offs[l] = index;
            index += self.count[l];
            code = (code + self.count[l]) << 1;
        }
        for (lens, 0..) |l, s| {
            if (l == 0) continue;
            self.sym[offs[l]] = @intCast(s);
            offs[l] += 1;
        }
        for (1..11) |l| {
            var k: u32 = 0;
            while (k < self.count[l]) : (k += 1) {
                const c = (self.first[l] + k) << @intCast(10 - l);
                const entry: u16 = @intCast((l << 10) | self.sym[self.idx[l] + k]);
                const span = @as(u32, 1) << @intCast(10 - l);
                var j: u32 = 0;
                while (j < span and c + j < 1024) : (j += 1) self.quick[c + j] = entry;
            }
        }
        self.ok = true;
    }
    pub inline fn decode(self: *const Huff, bi: *BitIn) u16 {
        bi.fill();
        const v: u32 = @intCast(bi.peek(15));
        const e = self.quick[v >> 5];
        if (e != 0) {
            bi.skip(e >> 10);
            return e & 0x3ff;
        }
        var l: u5 = 11;
        while (l <= 15) : (l += 1) {
            const code = v >> @intCast(15 - l);
            if (code >= self.first[l] and code - self.first[l] < self.count[l]) {
                bi.skip(l);
                return self.sym[self.idx[l] + (code - self.first[l])];
            }
        }
        bi.bad = true;
        bi.skip(15);
        return 0;
    }
};

// ---------------------------------------------------------------
// output side: sliding window + filters + sink
// ---------------------------------------------------------------
pub const Sink = struct {
    fd: i32,
    crc: Crc32 = Crc32.init(),
    count: u64 = 0,
    failed: bool = false,
    pub fn write(self: *Sink, data: []const u8) void {
        if (data.len == 0) return;
        self.crc.update(data);
        self.count += data.len;
        if (self.fd >= 0 and !self.failed and !(u.File{ .fd = self.fd }).write(data)) self.failed = true;
    }
};

pub const FKind = enum { delta, e8_5, e8e9_5, arm, e8_3, e8e9_3, itanium, rgb, audio };
pub const Filter = struct { start: u64, len: usize, kind: FKind, a: u32 = 0, b: u32 = 0 };

pub const Lz = struct {
    win: []u8 = &.{},
    mask: usize = 0,
    pos: u64 = 0,
    written: u64 = 0,
    base: u64 = 0, // first valid history position (non-solid reset)
    file_base: u64 = 0,
    sink: *Sink = undefined,
    filters: u.Vec(Filter),
    t1: u.Vec(u8),
    t2: u.Vec(u8),

    pub fn alloc(self: *Lz, want: usize) bool {
        var n: usize = 1 << 20;
        while (n < want) n <<= 1;
        if (self.win.len >= n) return true;
        if (self.win.len != 0) u.alloc.free(self.win);
        self.win = u.alloc.alloc(u8, n) catch return false;
        self.mask = n - 1;
        return true;
    }
    pub fn reset(self: *Lz) void {
        self.pos = 0;
        self.written = 0;
        self.base = 0;
    }
    pub inline fn put(self: *Lz, b: u8) void {
        self.win[@intCast(self.pos & self.mask)] = b;
        self.pos += 1;
    }
    /// copy `len` bytes from `dist` back; false if the distance is impossible
    pub inline fn copy(self: *Lz, len: usize, dist: u64) bool {
        if (dist == 0 or dist > self.pos - self.base or dist > self.win.len) return false;
        var src = self.pos - dist;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            self.win[@intCast(self.pos & self.mask)] = self.win[@intCast(src & self.mask)];
            self.pos += 1;
            src += 1;
        }
        return true;
    }
    fn writeRange(self: *Lz, from: u64, to: u64) void {
        var p = from;
        while (p < to) {
            const off: usize = @intCast(p & self.mask);
            const n: usize = @intCast(@min(to - p, self.win.len - off));
            self.sink.write(self.win[off .. off + n]);
            p += n;
        }
        self.written = to;
    }
    fn gather(self: *Lz, from: u64, len: usize, dst: *u.Vec(u8)) void {
        dst.items = dst.items.ptr[0..0];
        dst.reserve(len);
        var p = from;
        var left = len;
        while (left > 0) {
            const off: usize = @intCast(p & self.mask);
            const n = @min(left, self.win.len - off);
            dst.pushSlice(self.win[off .. off + n]);
            p += n;
            left -= n;
        }
    }
    fn dropFilter(self: *Lz) void {
        const n = self.filters.items.len;
        if (n > 1) u.move(Filter, self.filters.items[0 .. n - 1], self.filters.items[1..n]);
        self.filters.pop();
    }
    pub fn flush(self: *Lz, upto: u64, final: bool) void {
        while (true) {
            if (self.filters.items.len == 0) {
                if (upto > self.written) self.writeRange(self.written, upto);
                return;
            }
            const f = self.filters.items[0];
            if (f.start < self.written) {
                self.dropFilter();
                continue;
            }
            if (self.written < f.start) {
                const stop = @min(upto, f.start);
                if (stop > self.written) self.writeRange(self.written, stop);
                if (self.written < f.start) return;
            }
            if (upto >= f.start + f.len) {
                self.gather(f.start, f.len, &self.t1);
                var cur: []u8 = self.t1.items;
                var in_t1 = true;
                var fl = f;
                while (true) {
                    const out = if (in_t1) &self.t2 else &self.t1;
                    const res = applyFilter(fl, cur, out, f.start - self.file_base);
                    if (res.ptr != cur.ptr) in_t1 = !in_t1;
                    cur = res;
                    self.dropFilter();
                    if (self.filters.items.len > 0 and self.filters.items[0].start == f.start and self.filters.items[0].len == f.len) {
                        fl = self.filters.items[0];
                        continue;
                    }
                    break;
                }
                self.sink.write(cur);
                self.written = f.start + f.len;
                continue;
            }
            if (final) {
                if (upto > self.written) self.writeRange(self.written, upto);
                self.filters.items = self.filters.items.ptr[0..0];
            }
            return;
        }
    }
};

fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn wr32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}

/// Apply `f` to `data`; the result is `data` (in place) or `out`.
pub fn applyFilter(f: Filter, data: []u8, out: *u.Vec(u8), file_off: u64) []u8 {
    const n = data.len;
    switch (f.kind) {
        .delta => {
            out.items = out.items.ptr[0..0];
            out.pushN(0, n);
            const ch: usize = @max(1, f.a);
            var src: usize = 0;
            var c: usize = 0;
            while (c < ch) : (c += 1) {
                var prev: u8 = 0;
                var d = c;
                while (d < n) : (d += ch) {
                    prev = prev -% data[src];
                    src += 1;
                    out.items[d] = prev;
                }
            }
            return out.items;
        },
        .e8_5, .e8e9_5, .e8_3, .e8e9_3 => {
            if (n < 5) return data;
            const five = f.kind == .e8_5 or f.kind == .e8e9_5;
            const e9 = f.kind == .e8e9_5 or f.kind == .e8e9_3;
            const fsize: u32 = 0x1000000;
            var cur: usize = 0;
            while (cur + 4 < n) {
                const b = data[cur];
                cur += 1;
                if (b == 0xe8 or (e9 and b == 0xe9)) {
                    const off32: u32 = @truncate(if (five) (cur + file_off) % fsize else cur + file_off);
                    const addr = rd32(data, cur);
                    if (addr & 0x80000000 != 0) {
                        if ((addr +% off32) & 0x80000000 == 0) wr32(data, cur, addr +% fsize);
                    } else if ((addr -% fsize) & 0x80000000 != 0) wr32(data, cur, addr -% off32);
                    cur += 4;
                }
            }
            return data;
        },
        .arm => {
            var cur: usize = 0;
            while (cur + 3 < n) : (cur += 4) {
                if (data[cur + 3] == 0xeb) {
                    var off: u32 = @as(u32, data[cur]) | (@as(u32, data[cur + 1]) << 8) | (@as(u32, data[cur + 2]) << 16);
                    off -%= @truncate((cur + file_off) / 4);
                    data[cur] = @truncate(off);
                    data[cur + 1] = @truncate(off >> 8);
                    data[cur + 2] = @truncate(off >> 16);
                }
            }
            return data;
        },
        .itanium => {
            if (n < 21) return data;
            const masks = [16]u8{ 4, 4, 6, 6, 0, 0, 7, 7, 4, 4, 0, 0, 4, 4, 0, 0 };
            var cur: usize = 0;
            var foff: u32 = @truncate(file_off >> 4);
            while (cur + 21 < n) {
                const bt: i32 = @as(i32, data[cur] & 0x1f) - 0x10;
                if (bt >= 0) {
                    const cmd = masks[@intCast(bt)];
                    if (cmd != 0) {
                        var i: u5 = 0;
                        while (i <= 2) : (i += 1) {
                            if (cmd & (@as(u8, 1) << @intCast(i)) == 0) continue;
                            const start: u32 = @as(u32, i) * 41 + 5;
                            const op = getBits(data[cur..], start + 37, 4);
                            if (op == 5) {
                                const offset = getBits(data[cur..], start + 13, 20);
                                setBits(data[cur..], (offset -% foff) & 0xfffff, start + 13, 20);
                            }
                        }
                    }
                }
                cur += 16;
                foff +%= 1;
            }
            return data;
        },
        .rgb => {
            out.items = out.items.ptr[0..0];
            out.pushN(0, n);
            const dst = out.items;
            const width: i64 = @as(i64, f.a) - 3;
            if (width < 0 or f.b > 2) return data;
            const w: usize = @intCast(width);
            var src: usize = 0;
            var ch: usize = 0;
            while (ch < 3) : (ch += 1) {
                var prev: i32 = 0;
                var i = ch;
                while (i < n) : (i += 3) {
                    var pred: i32 = undefined;
                    if (i >= w + 3) {
                        const upper: i32 = dst[i - w];
                        const ul: i32 = dst[i - w - 3];
                        pred = prev + upper - ul;
                        const pa = @abs(pred - prev);
                        const pb = @abs(pred - upper);
                        const pc = @abs(pred - ul);
                        if (pa <= pb and pa <= pc) pred = prev else if (pb <= pc) pred = upper else pred = ul;
                    } else pred = prev;
                    const v: u8 = @truncate(@as(u32, @bitCast(pred)) -% data[src]);
                    src += 1;
                    dst[i] = v;
                    prev = v;
                }
            }
            var i: usize = f.b;
            while (i + 2 < n -| 0 and i < n -| 2) : (i += 3) {
                const g = dst[i + 1];
                dst[i] +%= g;
                dst[i + 2] +%= g;
            }
            return out.items;
        },
        .audio => {
            out.items = out.items.ptr[0..0];
            out.pushN(0, n);
            const dst = out.items;
            const channels: usize = @max(1, f.a);
            var src: usize = 0;
            var chn: usize = 0;
            while (chn < channels) : (chn += 1) {
                var prev_byte: u32 = 0;
                var prev_delta: i32 = 0;
                var dif: [7]u32 = @splat(0);
                var d1: i32 = 0;
                var d2: i32 = 0;
                var d3: i32 = 0;
                var k1: i32 = 0;
                var k2: i32 = 0;
                var k3: i32 = 0;
                var i = chn;
                var bc: u32 = 0;
                while (i < n) : (i += channels) {
                    d3 = d2;
                    d2 = prev_delta - d1;
                    d1 = prev_delta;
                    var pred: u32 = 8 *% prev_byte +% @as(u32, @bitCast(k1 * d1 + k2 * d2 + k3 * d3));
                    pred = (pred >> 3) & 0xff;
                    const cur: u32 = data[src];
                    src += 1;
                    pred = (pred -% cur) & 0xff;
                    dst[i] = @truncate(pred);
                    prev_delta = @as(i8, @bitCast(@as(u8, @truncate(pred -% prev_byte))));
                    prev_byte = pred;
                    const d: i32 = @as(i32, @as(i8, @bitCast(@as(u8, @truncate(cur))))) << 3;
                    dif[0] += @abs(d);
                    dif[1] += @abs(d - d1);
                    dif[2] += @abs(d + d1);
                    dif[3] += @abs(d - d2);
                    dif[4] += @abs(d + d2);
                    dif[5] += @abs(d - d3);
                    dif[6] += @abs(d + d3);
                    if (bc & 0x1f == 0) {
                        var min_dif = dif[0];
                        var num: usize = 0;
                        dif[0] = 0;
                        var j: usize = 1;
                        while (j < 7) : (j += 1) {
                            if (dif[j] < min_dif) {
                                min_dif = dif[j];
                                num = j;
                            }
                            dif[j] = 0;
                        }
                        switch (num) {
                            1 => if (k1 >= -16) {
                                k1 -= 1;
                            },
                            2 => if (k1 < 16) {
                                k1 += 1;
                            },
                            3 => if (k2 >= -16) {
                                k2 -= 1;
                            },
                            4 => if (k2 < 16) {
                                k2 += 1;
                            },
                            5 => if (k3 >= -16) {
                                k3 -= 1;
                            },
                            6 => if (k3 < 16) {
                                k3 += 1;
                            },
                            else => {},
                        }
                    }
                    bc += 1;
                }
            }
            return out.items;
        },
    }
}

fn getBits(d: []const u8, bitpos: u32, count: u5) u32 {
    const a = bitpos / 8;
    const sh: u5 = @intCast(bitpos & 7);
    var v: u32 = @as(u32, d[a]) | (@as(u32, d[a + 1]) << 8) | (@as(u32, d[a + 2]) << 16) | (@as(u32, d[a + 3]) << 24);
    v >>= sh;
    return v & (@as(u32, 0xffffffff) >> @intCast(32 - @as(u6, count)));
}
fn setBits(d: []u8, value: u32, bitpos: u32, count: u5) void {
    const a = bitpos / 8;
    const sh: u5 = @intCast(bitpos & 7);
    var and_mask: u32 = @as(u32, 0xffffffff) >> @intCast(32 - @as(u6, count));
    and_mask = ~(and_mask << sh);
    var bf = value << sh;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        d[a + i] &= @truncate(and_mask);
        d[a + i] |= @truncate(bf);
        and_mask = (and_mask >> 8) | 0xff000000;
        bf >>= 8;
    }
}

// ---------------------------------------------------------------
// RAR 5.x / 7.x LZ
// ---------------------------------------------------------------
const R5 = struct {
    ld: Huff = .{},
    dd: Huff = .{},
    ldd: Huff = .{},
    rd: Huff = .{},
    old: [4]u64 = @splat(0),
    last_len: u32 = 0,
    have_tables: bool = false,
    block_active: bool = false,
    last_block: bool = false,
    block_end: u64 = 0,
    dc: usize = 64,
};

pub const Decoder = struct {
    fd: i32,
    lz: Lz,
    bi: BitIn = .{},
    r5: R5 = .{},
    r3: rar3.State = .{},
    started: bool = false,
    broken: bool = false,
    archive_solid: bool,

    /// In place: the struct has 128 KB, nearly all zeros, which would be a constant in the binary.
    pub fn init(self: *Decoder, fd: i32, solid: bool) void {
        @memset(std.mem.asBytes(self), 0);
        self.fd = fd;
        self.archive_solid = solid;
        self.bi.segs = &.{};
        self.bi.seg_fd = -1;
        self.r5.dc = 64;
        self.r3.esc = 2;
        self.r3.ppm.mem = &.{};
        self.lz = .{ .filters = u.Vec(Filter).init(u.alloc), .t1 = u.Vec(u8).init(u.alloc), .t2 = u.Vec(u8).init(u.alloc) };
    }

    fn copyStored(self: *Decoder, e: *const Entry, sink: *Sink) Result {
        _ = self;
        const bi = u.alloc.create(BitIn) catch return .corrupt;
        defer u.alloc.destroy(bi);
        bi.start(e.segs);
        var left: u64 = if (e.size_known) @min(e.psize, e.usize) else e.psize;
        while (left > 0) {
            if (bi.bpos >= bi.blen and !bi.refill()) return if (bi.bad) .corrupt else .corrupt;
            const n: usize = @intCast(@min(left, @as(u64, bi.blen - bi.bpos)));
            sink.write(bi.buf[bi.bpos..][0..n]);
            bi.bpos += n;
            left -= n;
        }
        return .ok;
    }

    pub fn unpack(self: *Decoder, e: *const Entry, ver: u8, out_fd: i32, write: bool) Result {
        var sink = Sink{ .fd = if (write) out_fd else -1 };
        if (self.broken and e.solid) return .skipped;
        var res: Result = .ok;
        if (e.method == 0) {
            res = self.copyStored(e, &sink);
        } else if (ver == 5) {
            res = self.unpack5(e, &sink);
        } else if (e.unp_ver == 29 or e.unp_ver == 36) {
            res = rar3.unpack(self, e, &sink);
        } else res = .unsupported;
        if (res == .ok and sink.failed) res = .write;
        if (res != .ok and e.method != 0) self.broken = true;
        if (res == .ok and e.size_known and sink.count != e.usize) {
                res = .corrupt;
        }
        if (res == .ok and e.has_crc) {
            var got = sink.crc.final();
            if (ver == 5 and e.segs.len > 0) if (e.segs[0].enc) |c| if (c.tweak) {
                const k = keysFor(c) orelse return .corrupt;
                got = ac.rar5TweakCrc(k.hash_key, got);
            };
            if (got != e.crc) res = .crc;
        }
        return res;
    }

    fn unpack5(self: *Decoder, e: *const Entry, sink: *Sink) Result {
        const lz = &self.lz;
        const bi = &self.bi;
        const st = &self.r5;
        if (e.dict > (4 << 30) or e.unp_ver > 1) return .unsupported;
        const want: usize = @intCast(@max(e.dict, 16 << 20));
        const fresh = !e.solid or !self.started;
        if (fresh) {
            if (!lz.alloc(@min(want, @as(usize, @intCast(@max(e.usize, 16 << 20))) + (1 << 20)))) return .corrupt;
            lz.reset();
            st.old = @splat(0);
            st.last_len = 0;
            st.have_tables = false;
        } else if (lz.win.len < @min(want, 1 << 30) and lz.win.len < 1 << 24) {
            return .unsupported;
        }
        self.started = true;
        st.dc = if (e.unp_ver >= 1) 80 else 64;
        st.block_active = false;
        lz.sink = sink;
        lz.filters.items = lz.filters.items.ptr[0..0];
        lz.file_base = lz.pos;
        lz.written = lz.pos;
        bi.start(e.segs);
        const limit: u64 = if (e.size_known) lz.pos + e.usize else std.math.maxInt(u64);
        var since_flush: u64 = 0;
        while (lz.pos < limit) {
            if (!st.block_active or bi.consumed() >= st.block_end) {
                if (st.block_active and st.last_block) return .corrupt;
                if (!readBlock5(bi, st)) return .corrupt;
            }
            if (bi.over and bi.overrun()) return .corrupt;
            const sym = st.ld.decode(bi);
            if (sym < 256) {
                lz.put(@intCast(sym));
            } else if (sym >= 262) {
                var len = slotToLen(bi, sym - 262);
                const dist = readDist5(bi, st);
                if (dist > 0x100) {
                    len += 1;
                    if (dist > 0x2000) {
                        len += 1;
                        if (dist > 0x40000) len += 1;
                    }
                }
                st.old[3] = st.old[2];
                st.old[2] = st.old[1];
                st.old[1] = st.old[0];
                st.old[0] = dist;
                st.last_len = len;
                if (!lz.copy(@intCast(@min(@as(u64, len), limit - lz.pos)), dist)) return .corrupt;
            } else if (sym == 256) {
                if (!readFilter5(bi, lz)) return .corrupt;
            } else if (sym == 257) {
                if (st.last_len != 0 and !lz.copy(@intCast(@min(@as(u64, st.last_len), limit - lz.pos)), st.old[0])) return .corrupt;
            } else {
                const n = sym - 258;
                const dist = st.old[n];
                var k = n;
                while (k > 0) : (k -= 1) st.old[k] = st.old[k - 1];
                st.old[0] = dist;
                const slot = st.rd.decode(bi);
                const len = slotToLen(bi, slot);
                st.last_len = len;
                if (!lz.copy(@intCast(@min(@as(u64, len), limit - lz.pos)), dist)) return .corrupt;
            }
            if (bi.bad) return .corrupt;
            since_flush = lz.pos - lz.written;
            if (since_flush >= (1 << 18)) lz.flush(lz.pos, false);
        }
        lz.flush(lz.pos, true);
        return .ok;
    }
};

fn slotToLen(bi: *BitIn, slot: u32) u32 {
    var lbits: u6 = 0;
    var len: u32 = 2;
    if (slot < 8) {
        len += slot;
    } else {
        lbits = @intCast(slot / 4 - 1);
        len += (4 | (slot & 3)) << @intCast(lbits);
    }
    if (lbits > 0) len += @intCast(bi.bits(lbits));
    return len;
}

fn readDist5(bi: *BitIn, st: *R5) u64 {
    const slot = st.dd.decode(bi);
    var dist: u64 = 1;
    var dbits: u6 = 0;
    if (slot < 4) {
        dist += slot;
    } else {
        dbits = @intCast(slot / 2 - 1);
        dist += @as(u64, 2 | (slot & 1)) << @intCast(dbits);
    }
    if (dbits > 0) {
        if (dbits >= 4) {
            if (dbits > 4) dist += bi.bits(dbits - 4) << 4;
            dist += st.ldd.decode(bi);
        } else dist += bi.bits(dbits);
    }
    return dist;
}

fn readFilterData(bi: *BitIn) u64 {
    const count = bi.bits(2) + 1;
    var v: u64 = 0;
    var i: u6 = 0;
    while (i < count) : (i += 1) v += bi.bits(8) << (i * 8);
    return v;
}

fn readFilter5(bi: *BitIn, lz: *Lz) bool {
    const bstart = readFilterData(bi);
    const blen = readFilterData(bi);
    const typ = bi.bits(3);
    var ch: u32 = 0;
    var kind: FKind = .delta;
    switch (typ) {
        0 => {
            kind = .delta;
            ch = @intCast(bi.bits(5) + 1);
        },
        1 => kind = .e8_5,
        2 => kind = .e8e9_5,
        3 => kind = .arm,
        else => return true, // unknown filter type: ignore like unrar
    }
    if (blen > 0x400000 or blen > lz.win.len / 2 or bstart >= lz.win.len) return false;
    if (lz.filters.items.len >= 8192) return false;
    lz.filters.push(.{ .start = lz.pos + bstart, .len = @intCast(blen), .kind = kind, .a = ch });
    return true;
}

fn readBlock5(bi: *BitIn, st: *R5) bool {
    bi.alignByte();
    const flags: u32 = @intCast(bi.bits(8));
    const cksum: u32 = @intCast(bi.bits(8));
    const nb = ((flags >> 3) & 3) + 1;
    if (nb == 4) return false;
    var size: u32 = @intCast(bi.bits(8));
    var x: u32 = 0x5a ^ flags ^ size;
    if (nb > 1) {
        const b: u32 = @intCast(bi.bits(8));
        size += b << 8;
        x ^= b;
    }
    if (nb > 2) {
        const b: u32 = @intCast(bi.bits(8));
        size += b << 16;
        x ^= b;
    }
    if (x & 0xff != cksum) return false;
    if (size == 0) return false;
    st.block_end = bi.consumed() + @as(u64, size - 1) * 8 + (flags & 7) + 1;
    st.last_block = flags & 0x40 != 0;
    st.block_active = true;
    if (flags & 0x80 != 0) {
        if (!readTables5(bi, st)) return false;
        st.have_tables = true;
    }
    return st.have_tables;
}

fn readTables5(bi: *BitIn, st: *R5) bool {
    var bl: [20]u8 = undefined;
    var i: usize = 0;
    while (i < 20) {
        const l: u8 = @intCast(bi.bits(4));
        if (l == 15) {
            var z: usize = @intCast(bi.bits(4));
            if (z == 0) {
                bl[i] = 15;
                i += 1;
            } else {
                z += 2;
                while (z > 0 and i < 20) : (z -= 1) {
                    bl[i] = 0;
                    i += 1;
                }
            }
        } else {
            bl[i] = l;
            i += 1;
        }
    }
    var bd = Huff{};
    bd.build(&bl);
    const nc = 306;
    const total = nc + st.dc + 16 + 44;
    var tab: [306 + 80 + 16 + 44]u8 = undefined;
    i = 0;
    while (i < total) {
        const num = bd.decode(bi);
        if (bi.bad) return false;
        if (num < 16) {
            tab[i] = @intCast(num);
            i += 1;
        } else if (num < 18) {
            var n: usize = if (num == 16) @intCast(bi.bits(3) + 3) else @intCast(bi.bits(7) + 11);
            if (i == 0) return false;
            while (n > 0 and i < total) : (n -= 1) {
                tab[i] = tab[i - 1];
                i += 1;
            }
        } else {
            var n: usize = if (num == 18) @intCast(bi.bits(3) + 3) else @intCast(bi.bits(7) + 11);
            while (n > 0 and i < total) : (n -= 1) {
                tab[i] = 0;
                i += 1;
            }
        }
        if (bi.overrun()) return false;
    }
    st.ld.build(tab[0..nc]);
    st.dd.build(tab[nc .. nc + st.dc]);
    st.ldd.build(tab[nc + st.dc .. nc + st.dc + 16]);
    st.rd.build(tab[nc + st.dc + 16 .. total]);
    return true;
}
