// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// rar3.zig - RAR 2.9 - 4.x archives: header parsing and the version 29/36 decoder
// (LZ, PPMd and the standard VM filters).
const std = @import("std");
const u = @import("util.zig");
const Crc32 = @import("crc32.zig").Crc32;
const au = @import("arcutil.zig");
const cs = @import("charset.zig");
const rc = @import("rarcore.zig");
const ppmd = @import("ppmd.zig");
const linux = std.os.linux;
const ac = @import("arccrypt.zig");

const Entry = rc.Entry;
const BitIn = rc.BitIn;
const Huff = rc.Huff;

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

pub const ParseFlags = struct { solid: bool = false, multi: bool = false, enc_headers: bool = false, more: bool = false, bad_pw: bool = false, need_pw: bool = false };

/// read one block header, decrypting it when the archive has encrypted headers
fn readHeader(fd: i32, size: u64, pos: u64, enc: bool, first_enc: bool, out: *[]u8, consumed: *u64) enum { ok, end, bad_pw } {
    if (!enc) {
        var hb: [7]u8 = undefined;
        if (pos + 7 > size or !au.preadAll(fd, &hb, pos)) return .end;
        const hsize: usize = rd16(&hb, 5);
        if (hsize < 7 or pos + hsize > size) return .end;
        const buf = u.alloc.alloc(u8, hsize) catch return .end;
        if (!au.preadAll(fd, buf, pos)) return .end;
        out.* = buf;
        consumed.* = hsize;
        return .ok;
    }
    if (pos + 8 + 16 > size) return .end;
    var c = rc.Cipher{ .rar5 = false };
    if (!au.preadAll(fd, c.salt[0..8], pos)) return .end;
    const k = rc.keysFor(c) orelse return .bad_pw;
    var first: [16]u8 = undefined;
    if (!au.preadAll(fd, &first, pos + 8)) return .end;
    var cb = ac.Cbc.init128(k.key[0..16].*, k.iv);
    cb.decrypt(&first);
    const hsize: usize = rd16(&first, 5);
    if (hsize < 7 or first[2] < 0x72 or first[2] > 0x7b) return .bad_pw;
    const padded = (hsize + 15) & ~@as(usize, 15);
    // a length beyond the end: the first header was decrypted with a wrong password,
    // a later one belongs to an archive that was cut off
    if (pos + 8 + padded > size) return if (first_enc) .bad_pw else .end;
    const buf = u.alloc.alloc(u8, padded) catch return .end;
    if (!au.preadAll(fd, buf, pos + 8)) return .end;
    var cb2 = ac.Cbc.init128(k.key[0..16].*, k.iv);
    cb2.decrypt(buf);
    if ((Crc32.hash(buf[2..hsize]) & 0xffff) != rd16(buf, 0)) return .bad_pw;
    out.* = buf[0..hsize];
    consumed.* = 8 + padded;
    return .ok;
}

pub fn parse(entries: *u.Vec(Entry), fd: i32, size: u64, start: u64, charset: cs.Charset, pf: *ParseFlags) void {
    _ = charset;
    var pos = start;
    var enc_hdr = false;
    var first_enc = true;
    while (pos + 7 <= size) {
        var h: []u8 = undefined;
        var consumed: u64 = 0;
        switch (readHeader(fd, size, pos, enc_hdr, first_enc, &h, &consumed)) {
            .ok => if (enc_hdr) {
                first_enc = false;
            },
            .end => break,
            .bad_pw => {
                pf.bad_pw = true;
                return;
            },
        }
        const typ = h[2];
        const flags = rd16(h, 3);
        const hsize: usize = h.len;
        var add: u64 = 0;
        if (flags & 0x8000 != 0 and typ != 0x74 and typ != 0x7a and hsize >= 11) add = rd32(h, 7);
        switch (typ) {
            0x73 => {
                pf.solid = flags & 0x08 != 0;
                pf.multi = flags & 0x01 != 0;
                if (flags & 0x80 != 0) {
                    pf.enc_headers = true;
                    if (rc.getPassword(false) == null) {
                        pf.need_pw = true;
                        return;
                    }
                    enc_hdr = true;
                }
            },
            0x74 => {
                if (hsize < 32) break;
                var psize: u64 = rd32(h, 7);
                var usz: u64 = rd32(h, 11);
                const host = h[15];
                const crc = rd32(h, 16);
                const ftime = rd32(h, 20);
                const unp_ver = h[24];
                const method = h[25];
                const nlen: usize = rd16(h, 26);
                const attr = rd32(h, 28);
                var o: usize = 32;
                if (flags & 0x100 != 0) {
                    if (o + 8 > hsize) break;
                    psize |= @as(u64, rd32(h, o)) << 32;
                    usz |= @as(u64, rd32(h, o + 4)) << 32;
                    o += 8;
                }
                if (o + nlen > hsize) break;
                const name = h[o .. o + nlen];
                o += nlen;
                var e = Entry{
                    .name = name,
                    .usize = usz,
                    .psize = 0,
                    .crc = crc,
                    .has_crc = true,
                    .mtime = au.dosToUnix(@intCast(ftime >> 16), @intCast(ftime & 0xffff)),
                    .attr = attr,
                    .host = host,
                    .is_dir = flags & 0xe0 == 0xe0,
                    .solid = flags & 0x10 != 0,
                    .method = if (method >= 0x30) method - 0x30 else 255,
                    .unp_ver = unp_ver,
                    .split_before = flags & 1 != 0,
                    .split_after = flags & 2 != 0,
                    .encrypted = flags & 4 != 0,
                    .unicode = flags & 0x200 != 0,
                };
                if (e.is_dir) e.usize = 0;
                if (e.host == 3 and attr & linux.S.IFMT == linux.S.IFDIR) e.is_dir = true;
                var cipher: ?rc.Cipher = null;
                if (e.encrypted) {
                    var c = rc.Cipher{ .rar5 = false };
                    if (flags & 0x400 != 0 and o + 8 <= hsize) @memcpy(c.salt[0..8], h[o .. o + 8]);
                    cipher = c;
                }
                rc.addEntry(entries, blk: {
                    var e2 = e;
                    rc.addSeg(&e2, .{ .fd = fd, .off = pos + consumed, .len = psize, .enc = cipher });
                    break :blk e2;
                });
                add = psize;
            },
            0x7a => {
                // sub-block (comments, NTFS streams ...): skip with its data
                if (hsize >= 11) add = rd32(h, 7);
            },
            0x7b => {
                pf.more = flags & 1 != 0;
                return;
            },
            else => {},
        }
        pos += consumed + add;
    }
}

/// Decode a RAR "encoded" wide file name: `name` is the OEM part, `enc` the packed Unicode part.
fn decodeWide(name: []const u8, enc: []const u8, out: *u.Vec(u16)) void {
    if (enc.len == 0) return;
    var ep: usize = 0;
    const high: u16 = enc[ep];
    ep += 1;
    var flagbits: u32 = 0;
    var flags: u32 = 0;
    while (ep < enc.len) {
        if (flagbits == 0) {
            flags = enc[ep];
            ep += 1;
            flagbits = 8;
        }
        if (ep >= enc.len and flagbits == 8) break;
        switch (flags >> 6) {
            0 => {
                if (ep >= enc.len) return;
                out.push(enc[ep]);
                ep += 1;
            },
            1 => {
                if (ep >= enc.len) return;
                out.push(@as(u16, enc[ep]) + (high << 8));
                ep += 1;
            },
            2 => {
                if (ep + 1 >= enc.len) return;
                out.push(@as(u16, enc[ep]) + (@as(u16, enc[ep + 1]) << 8));
                ep += 2;
            },
            else => {
                if (ep >= enc.len) return;
                var length: u32 = enc[ep];
                ep += 1;
                if (length & 0x80 != 0) {
                    if (ep >= enc.len) return;
                    const corr: u8 = enc[ep];
                    ep += 1;
                    length = (length & 0x7f) + 2;
                    while (length > 0) : (length -= 1) {
                        const dp = out.items.len;
                        const base: u8 = if (dp < name.len) name[dp] else 0;
                        out.push(@as(u16, base +% corr) + (high << 8));
                    }
                } else {
                    length += 2;
                    while (length > 0) : (length -= 1) {
                        const dp = out.items.len;
                        out.push(if (dp < name.len) name[dp] else 0);
                    }
                }
            },
        }
        flags = (flags << 2) & 0xff;
        flagbits -= 2;
    }
}

pub fn nameToUtf8(e: *Entry, charset: cs.Charset, out: *u.Vec(u8)) void {
    const raw = e.name;
    if (e.unicode) {
        if (std.mem.indexOfScalar(u8, raw, 0)) |z| {
            var wide = u.Vec(u16).init(u.alloc);
            decodeWide(raw[0..z], raw[z + 1 ..], &wide);
            if (wide.items.len > 0) {
                var i: usize = 0;
                while (i < wide.items.len) {
                    var cp: u21 = wide.items[i];
                    i += 1;
                    if (cp >= 0xd800 and cp < 0xdc00 and i < wide.items.len and wide.items[i] >= 0xdc00 and wide.items[i] < 0xe000) {
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (wide.items[i] - 0xdc00);
                        i += 1;
                    }
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &b) catch {
                        out.pushSlice("\xef\xbf\xbd");
                        continue;
                    };
                    out.pushSlice(b[0..n]);
                }
                return;
            }
            cs.toUtf8(charset, raw[0..z], out);
            return;
        }
    }
    cs.toUtf8(charset, raw, out);
}

// ---------------------------------------------------------------
// decoder
// ---------------------------------------------------------------
const NC = 299;
const DC = 60;
const LDC = 17;
const RC = 28;
const TABLE_SIZE = NC + DC + LDC + RC;

const ldecode = [28]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224 };
const lbits = [28]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5 };
const sddecode = [8]u8{ 0, 4, 8, 16, 32, 64, 128, 192 };
const sdbits = [8]u8{ 2, 2, 3, 4, 5, 6, 6, 6 };
const dbits: [60]u8 = blk: {
    var b: [60]u8 = undefined;
    for (0..60) |i| b[i] = if (i < 4) 0 else if (i < 34) @intCast((i - 4) / 2 + 1) else if (i < 48) 16 else 18;
    break :blk b;
};
const ddecode: [60]u32 = blk: {
    var d: [60]u32 = undefined;
    var dist: u32 = 0;
    for (0..60) |i| {
        d[i] = dist;
        dist += @as(u32, 1) << @intCast(dbits[i]);
    }
    break :blk d;
};

pub const State = struct {
    ld: Huff = .{},
    dd: Huff = .{},
    ldd: Huff = .{},
    rd: Huff = .{},
    old_table: [TABLE_SIZE]u8 = @splat(0),
    old: [4]u32 = @splat(0),
    last_len: u32 = 0,
    low_dist_rep: u32 = 0,
    prev_low_dist: u32 = 0,
    ppm_block: bool = false,
    tables_read: bool = false,
    esc: u8 = 2,
    ppm: ppmd.Ppm = .{},
    kinds: [1024]?rc.FKind = @splat(null),
    nfilters: usize = 0,
    old_flen: [1024]u32 = @splat(0),
    last_filter: usize = 0,
};

fn readTables(bi: *BitIn, st: *State) bool {
    bi.alignByte();
    bi.fill();
    if (bi.peek(1) == 1) {
        st.ppm_block = true;
        return st.ppm.decodeInit(bi, &st.esc);
    }
    st.ppm_block = false;
    st.prev_low_dist = 0;
    st.low_dist_rep = 0;
    bi.fill();
    const keep = bi.peek(2) & 1 != 0; // second bit: keep previous table
    bi.skip(2);
    if (!keep) st.old_table = @splat(0);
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
    var tab: [TABLE_SIZE]u8 = undefined;
    i = 0;
    while (i < TABLE_SIZE) {
        const num = bd.decode(bi);
        if (bi.bad or bi.overrun()) return false;
        if (num < 16) {
            tab[i] = @intCast((num + st.old_table[i]) & 0xf);
            i += 1;
        } else if (num < 18) {
            var n: usize = if (num == 16) @intCast(bi.bits(3) + 3) else @intCast(bi.bits(7) + 11);
            if (i == 0) return false;
            while (n > 0 and i < TABLE_SIZE) : (n -= 1) {
                tab[i] = tab[i - 1];
                i += 1;
            }
        } else {
            var n: usize = if (num == 18) @intCast(bi.bits(3) + 3) else @intCast(bi.bits(7) + 11);
            while (n > 0 and i < TABLE_SIZE) : (n -= 1) {
                tab[i] = 0;
                i += 1;
            }
        }
    }
    st.ld.build(tab[0..NC]);
    st.dd.build(tab[NC .. NC + DC]);
    st.ldd.build(tab[NC + DC .. NC + DC + LDC]);
    st.rd.build(tab[NC + DC + LDC .. TABLE_SIZE]);
    st.old_table = tab;
    return true;
}

// ---- VM filter description parsing ----
const VmBits = struct {
    d: []const u8,
    pos: usize = 0, // in bits
    fn get16(self: *const VmBits) u32 {
        const byte = self.pos / 8;
        var v: u32 = 0;
        var k: usize = 0;
        while (k < 3) : (k += 1) v = (v << 8) | (if (byte + k < self.d.len) self.d[byte + k] else 0);
        return (v >> @intCast(8 - (self.pos & 7))) & 0xffff;
    }
    fn add(self: *VmBits, n: usize) void {
        self.pos += n;
    }
    fn overflow(self: *const VmBits) bool {
        return self.pos > self.d.len * 8;
    }
    fn readData(self: *VmBits) u32 {
        var data = self.get16();
        switch (data & 0xc000) {
            0 => {
                self.add(6);
                return (data >> 10) & 0xf;
            },
            0x4000 => {
                if (data & 0x3c00 == 0) {
                    data = 0xffffff00 | ((data >> 2) & 0xff);
                    self.add(14);
                } else {
                    data = (data >> 6) & 0xff;
                    self.add(10);
                }
                return data;
            },
            0x8000 => {
                self.add(2);
                data = self.get16();
                self.add(16);
                return data;
            },
            else => {
                self.add(2);
                data = self.get16() << 16;
                self.add(16);
                data |= self.get16();
                self.add(16);
                return data;
            },
        }
    }
};

fn stdKind(code: []const u8) ?rc.FKind {
    if (code.len < 2) return null;
    var x: u8 = 0;
    for (code[1..]) |b| x ^= b;
    if (x != code[0]) return null;
    const crc = Crc32.hash(code);
    const tab = [_]struct { len: usize, crc: u32, kind: rc.FKind }{
        .{ .len = 53, .crc = 0xad576887, .kind = .e8_3 },
        .{ .len = 57, .crc = 0x3cd7e57e, .kind = .e8e9_3 },
        .{ .len = 120, .crc = 0x3769893f, .kind = .itanium },
        .{ .len = 29, .crc = 0x0e06077d, .kind = .delta },
        .{ .len = 149, .crc = 0x1c2c5dc8, .kind = .rgb },
        .{ .len = 216, .crc = 0xbc85e701, .kind = .audio },
    };
    for (tab) |t| if (t.len == code.len and t.crc == crc) return t.kind;
    return null;
}

fn addVmCode(st: *State, lz: *rc.Lz, first: u32, code: []const u8) bool {
    var vb = VmBits{ .d = code };
    var fpos: usize = undefined;
    if (first & 0x80 != 0) {
        const v = vb.readData();
        if (v == 0) {
            st.nfilters = 0;
            st.old_flen = @splat(0);
            lz.filters.items = lz.filters.items.ptr[0..0];
            fpos = 0;
        } else fpos = v - 1;
    } else fpos = st.last_filter;
    if (fpos > st.nfilters or fpos >= st.kinds.len) return false;
    st.last_filter = fpos;
    const is_new = fpos == st.nfilters;
    if (is_new) st.nfilters += 1;
    var bstart: u64 = vb.readData();
    if (first & 0x40 != 0) bstart += 258;
    var blen: u32 = undefined;
    if (first & 0x20 != 0) blen = vb.readData() else blen = st.old_flen[fpos];
    st.old_flen[fpos] = blen;
    var regs = [_]u32{0} ** 7;
    regs[3] = 0x3c000;
    regs[4] = blen;
    if (first & 0x10 != 0) {
        const mask = vb.get16() >> 9;
        vb.add(7);
        var i: u5 = 0;
        while (i < 7) : (i += 1) if (mask & (@as(u32, 1) << i) != 0) {
            regs[i] = vb.readData();
        };
    }
    if (is_new) {
        const csize = vb.readData();
        if (csize >= 0x10000 or csize == 0) return false;
        const prog = u.alloc.alloc(u8, csize) catch return false;
        defer u.alloc.free(prog);
        for (prog) |*b| {
            if (vb.overflow()) return false;
            b.* = @intCast(vb.get16() >> 8);
            vb.add(8);
        }
        st.kinds[fpos] = stdKind(prog);
        if (st.kinds[fpos] == null) return false; // custom VM programs are not supported
    }
    const kind = st.kinds[fpos] orelse return false;
    if (blen > 0x20000 or blen == 0 or blen > lz.win.len / 2 or bstart >= lz.win.len) return true; // unusable: ignore
    const a: u32 = regs[0];
    const b: u32 = regs[1];
    lz.filters.push(.{ .start = lz.pos + bstart, .len = blen, .kind = kind, .a = a, .b = b });
    return true;
}

pub fn unpack(dec: *rc.Decoder, e: *const Entry, sink: *rc.Sink) rc.Result {
    const lz = &dec.lz;
    const bi = &dec.bi;
    const st = &dec.r3;
    const fresh = !e.solid or !dec.started;
    if (fresh) {
        if (!lz.alloc(4 << 20)) return .corrupt;
        lz.reset();
        st.old = @splat(0);
        st.last_len = 0;
        st.tables_read = false;
        st.old_table = @splat(0);
        st.ppm_block = false;
        st.nfilters = 0;
        st.old_flen = @splat(0);
        st.last_filter = 0;
    }
    dec.started = true;
    lz.sink = sink;
    lz.filters.items = lz.filters.items.ptr[0..0];
    lz.file_base = lz.pos;
    lz.written = lz.pos;
    bi.start(e.segs);
    const limit: u64 = if (e.size_known) lz.pos + e.usize else std.math.maxInt(u64);
    while (lz.pos < limit) {
        if (!st.tables_read) {
            if (!readTables(bi, st)) return if (st.ppm_block) .unsupported else .corrupt;
            st.tables_read = true;
        }
        if (bi.bad or (bi.over and bi.overrun())) return .corrupt;
        if (lz.pos - lz.written >= (1 << 18)) lz.flush(lz.pos, false);
        if (st.ppm_block) {
            const ch = st.ppm.decodeChar(bi);
            if (ch < 0) {
                st.ppm_block = false;
                break;
            }
            if (ch == st.esc) {
                const next = st.ppm.decodeChar(bi);
                switch (next) {
                    0 => {
                        st.tables_read = false;
                        continue;
                    },
                    2, -1 => break,
                    3 => {
                        var first = st.ppm.decodeChar(bi);
                        if (first < 0) return .corrupt;
                        var length: u32 = @as(u32, @intCast(first & 7)) + 1;
                        if (length == 7) {
                            const b = st.ppm.decodeChar(bi);
                            if (b < 0) return .corrupt;
                            length = @as(u32, @intCast(b)) + 7;
                        } else if (length == 8) {
                            const b1 = st.ppm.decodeChar(bi);
                            const b2 = st.ppm.decodeChar(bi);
                            if (b1 < 0 or b2 < 0) return .corrupt;
                            length = (@as(u32, @intCast(b1)) << 8) + @as(u32, @intCast(b2));
                        }
                        const code = u.alloc.alloc(u8, length) catch return .corrupt;
                        defer u.alloc.free(code);
                        for (code) |*b| {
                            const c = st.ppm.decodeChar(bi);
                            if (c < 0) return .corrupt;
                            b.* = @intCast(c);
                        }
                        if (!addVmCode(st, lz, @intCast(first), code)) return .unsupported;
                        first = 0;
                        continue;
                    },
                    4 => {
                        var dist: u32 = 0;
                        var length: u32 = 0;
                        var k: usize = 0;
                        while (k < 4) : (k += 1) {
                            const c = st.ppm.decodeChar(bi);
                            if (c < 0) return .corrupt;
                            if (k == 3) length = @intCast(c) else dist = (dist << 8) + @as(u32, @intCast(c));
                        }
                        if (!lz.copy(@intCast(@min(@as(u64, length) + 32, limit - lz.pos)), @as(u64, dist) + 2)) return .corrupt;
                        continue;
                    },
                    5 => {
                        const l = st.ppm.decodeChar(bi);
                        if (l < 0) return .corrupt;
                        if (!lz.copy(@intCast(@min(@as(u64, @intCast(l)) + 4, limit - lz.pos)), 1)) return .corrupt;
                        continue;
                    },
                    else => {},
                }
                // an escape character that is not a command is a literal
                lz.put(@intCast(ch));
                continue;
            }
            lz.put(@intCast(ch));
            continue;
        }
        const num: u32 = st.ld.decode(bi);
        if (num < 256) {
            lz.put(@intCast(num));
            continue;
        }
        if (num >= 271) {
            const n = num - 271;
            var len: u32 = ldecode[n] + 3;
            if (lbits[n] > 0) len += @intCast(bi.bits(@intCast(lbits[n])));
            const dn = st.dd.decode(bi);
            if (dn >= DC) return .corrupt;
            var dist: u32 = ddecode[dn] + 1;
            const nb: u32 = dbits[dn];
            if (nb > 0) {
                if (dn > 9) {
                    if (nb > 4) dist += @as(u32, @intCast(bi.bits(@intCast(nb - 4)))) << 4;
                    if (st.low_dist_rep > 0) {
                        st.low_dist_rep -= 1;
                        dist += st.prev_low_dist;
                    } else {
                        const low = st.ldd.decode(bi);
                        if (low == 16) {
                            st.low_dist_rep = 15;
                            dist += st.prev_low_dist;
                        } else {
                            dist += low;
                            st.prev_low_dist = low;
                        }
                    }
                } else dist += @intCast(bi.bits(@intCast(nb)));
            }
            if (dist >= 0x2000) {
                len += 1;
                if (dist >= 0x40000) len += 1;
            }
            if (!lz.copy(@intCast(@min(@as(u64, len), limit - lz.pos)), dist)) return .corrupt;
            st.old[3] = st.old[2];
            st.old[2] = st.old[1];
            st.old[1] = st.old[0];
            st.old[0] = dist;
            st.last_len = len;
            continue;
        }
        if (num == 256) {
            // end of block
            bi.fill();
            const b = bi.peek(2);
            var new_file = false;
            var new_table = false;
            if (b & 2 != 0) {
                new_table = true;
                bi.skip(1);
            } else {
                new_file = true;
                new_table = b & 1 != 0;
                bi.skip(2);
            }
            st.tables_read = !new_table;
            if (new_file) break;
            continue;
        }
        if (num == 257) {
            const first: u32 = @intCast(bi.bits(8));
            var length: u32 = (first & 7) + 1;
            if (length == 7) {
                length = @as(u32, @intCast(bi.bits(8))) + 7;
            } else if (length == 8) {
                length = @intCast(bi.bits(16));
            }
            const code = u.alloc.alloc(u8, length) catch return .corrupt;
            defer u.alloc.free(code);
            for (code) |*b| b.* = @intCast(bi.bits(8));
            if (!addVmCode(st, lz, first, code)) return .unsupported;
            continue;
        }
        if (num == 258) {
            if (st.last_len != 0 and !lz.copy(@intCast(@min(@as(u64, st.last_len), limit - lz.pos)), st.old[0])) return .corrupt;
            continue;
        }
        if (num < 263) {
            const dn = num - 259;
            const dist = st.old[dn];
            var k = dn;
            while (k > 0) : (k -= 1) st.old[k] = st.old[k - 1];
            st.old[0] = dist;
            const ln = st.rd.decode(bi);
            if (ln >= 28) return .corrupt;
            var len: u32 = ldecode[ln] + 2;
            if (lbits[ln] > 0) len += @intCast(bi.bits(@intCast(lbits[ln])));
            st.last_len = len;
            if (!lz.copy(@intCast(@min(@as(u64, len), limit - lz.pos)), dist)) return .corrupt;
            continue;
        }
        if (num < 272) {
            const n = num - 263;
            var dist: u32 = sddecode[n] + 1;
            if (sdbits[n] > 0) dist += @intCast(bi.bits(@intCast(sdbits[n])));
            st.old[3] = st.old[2];
            st.old[2] = st.old[1];
            st.old[1] = st.old[0];
            st.old[0] = dist;
            st.last_len = 2;
            if (!lz.copy(@intCast(@min(@as(u64, 2), limit - lz.pos)), dist)) return .corrupt;
            continue;
        }
        return .corrupt;
    }
    lz.flush(lz.pos, true);
    return .ok;
}
