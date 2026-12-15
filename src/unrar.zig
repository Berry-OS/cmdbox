// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// unrar.zig - RAR extractor: RAR 5.x/7.x and RAR 2.9-4.x (LZ, PPMd, standard filters)
//
// Names: RAR5 stores UTF-8. RAR4 stores a Unicode name when the 0x200 flag is
// set, otherwise OEM bytes, which are decoded with --charset / -O (default
// "auto": UTF-8, then CP932, EUC-JP, CP437).
// Encryption: RAR 5 (AES-256, PBKDF2) and RAR 3/4 (AES-128, SHA-1 key schedule), data and headers.
// Multi-volume sets are joined across .partN.rar / .rar,.r00 volumes.
// Not supported: RAR 1.x/2.0 compression.
const std = @import("std");
const u = @import("util.zig");
const au = @import("arcutil.zig");
const cs = @import("charset.zig");
const rar3 = @import("rar3.zig");
const rc = @import("rarcore.zig");
const ac = @import("arccrypt.zig");
const linux = std.os.linux;

const Entry = rc.Entry;

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

// ---------------------------------------------------------------
// header parsing
// ---------------------------------------------------------------
const Vint = struct {
    b: []const u8,
    p: usize = 0,
    bad: bool = false,
    fn get(self: *Vint) u64 {
        var v: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            if (self.p >= self.b.len or shift > 63) {
                self.bad = true;
                return 0;
            }
            const c = self.b[self.p];
            self.p += 1;
            v |= @as(u64, c & 0x7f) << shift;
            if (c & 0x80 == 0) return v;
            shift += 7;
        }
    }
};

const Archive = struct {
    fd: i32,
    size: u64,
    ver: u8, // 3 (RAR 1.5-4.x) or 5
    entries: u.Vec(Entry),
    solid: bool = false,
    encrypted_headers: bool = false,
    multivolume: bool = false,
};

fn readSig(fd: i32) ?struct { ver: u8, off: u64 } {
    var b: [8 + 0x20000]u8 = undefined;
    // self-extracting archives: search the first 128 KiB
    var n: usize = 0;
    while (n < b.len) {
        const r = linux.pread(fd, @ptrCast(&b[n]), b.len - n, @intCast(n));
        if (!u.ok(r) or r == 0) break;
        n += r;
    }
    var i: usize = 0;
    while (i + 7 <= n) : (i += 1) {
        if (b[i] != 'R') continue;
        if (i + 8 <= n and std.mem.eql(u8, b[i .. i + 8], "Rar!\x1a\x07\x01\x00")) return .{ .ver = 5, .off = i + 8 };
        if (std.mem.eql(u8, b[i .. i + 7], "Rar!\x1a\x07\x00")) return .{ .ver = 3, .off = i + 7 };
    }
    return null;
}

fn parseRar5(a: *Archive, fd: i32, size: u64, start: u64, pf: *rar3.ParseFlags) void {
    var pos = start;
    var hk: ?rc.Keys = null; // set once an archive encryption header was seen
    var hb: [16]u8 = undefined;
    while (pos + 7 <= size) {
        var hdr: []u8 = undefined;
        var len_bytes: usize = 0;
        var total: usize = 0;
        var consumed: u64 = 0;
        if (hk) |k| {
            // 16-byte IV, then the header padded to a multiple of 16 and encrypted with AES-256-CBC
            var iv: [16]u8 = undefined;
            if (pos + 48 > size or !au.preadAll(fd, &iv, pos) or !au.preadAll(fd, &hb, pos + 16)) break;
            var c1 = ac.Cbc.init256(k.key, iv);
            c1.decrypt(&hb);
            var vi = Vint{ .b = hb[4..] };
            const hsize = vi.get();
            if (vi.bad or hsize == 0 or hsize > (2 << 20)) {
                pf.bad_pw = true;
                return;
            }
            len_bytes = vi.p;
            total = @intCast(hsize);
            const padded = (4 + len_bytes + total + 15) & ~@as(usize, 15);
            const buf = u.alloc.alloc(u8, padded) catch return;
            if (pos + 16 + padded > size or !au.preadAll(fd, buf, pos + 16)) break;
            var c2 = ac.Cbc.init256(k.key, iv);
            c2.decrypt(buf);
            if (std.hash.Crc32.hash(buf[4 .. 4 + len_bytes + total]) != rd32(buf, 0)) {
                pf.bad_pw = true;
                return;
            }
            hdr = buf[4 .. 4 + len_bytes + total];
            consumed = 16 + padded;
        } else {
            if (!au.preadAll(fd, &hb, pos)) {
                // short tail
                const left: usize = @intCast(@min(16, size - pos));
                if (left < 8 or !au.preadAll(fd, hb[0..left], pos)) break;
            }
            const stored_crc = rd32(&hb, 0);
            var vi = Vint{ .b = hb[4..] };
            const hsize = vi.get();
            if (vi.bad or hsize == 0 or hsize > (2 << 20)) break;
            len_bytes = vi.p;
            total = @intCast(hsize);
            hdr = u.alloc.alloc(u8, len_bytes + total) catch return;
            if (!au.preadAll(fd, hdr, pos + 4)) break;
            if (std.hash.Crc32.hash(hdr) != stored_crc) {
                u.err("unrar: warning: header checksum error\n");
                break;
            }
            consumed = 4 + len_bytes + total;
        }
        var h = Vint{ .b = hdr[len_bytes..] };
        const typ = h.get();
        const flags = h.get();
        var extra_size: u64 = 0;
        var data_size: u64 = 0;
        if (flags & 1 != 0) extra_size = h.get();
        if (flags & 2 != 0) data_size = h.get();
        const data_off = pos + consumed;
        switch (typ) {
            1 => {
                const af = h.get();
                pf.solid = af & 4 != 0;
                pf.multi = af & 1 != 0;
            },
            4 => {
                pf.enc_headers = true;
                _ = h.get(); // version
                const efl = h.get();
                if (h.p + 17 > h.b.len) return;
                var c = rc.Cipher{ .rar5 = true, .lg2 = h.b[h.p] };
                @memcpy(&c.salt, h.b[h.p + 1 ..][0..16]);
                h.p += 17;
                if (efl & 1 != 0 and h.p + 12 <= h.b.len) {
                    c.has_check = true;
                    @memcpy(&c.check, h.b[h.p..][0..12]);
                }
                if (rc.getPassword(false) == null) {
                    pf.need_pw = true;
                    return;
                }
                if (!rc.passwordMatches(c)) {
                    pf.bad_pw = true;
                    return;
                }
                hk = rc.keysFor(c);
            },
            2, 3 => {
                const ff = h.get();
                const usz = h.get();
                const attr = h.get();
                var mtime: i64 = 0;
                var has_time = false;
                var crc: u32 = 0;
                var has_crc = false;
                if (ff & 2 != 0) {
                    if (h.p + 4 <= h.b.len) mtime = rd32(h.b, h.p);
                    h.p += 4;
                    has_time = true;
                }
                if (ff & 4 != 0) {
                    if (h.p + 4 <= h.b.len) crc = rd32(h.b, h.p);
                    h.p += 4;
                    has_crc = true;
                }
                const comp = h.get();
                const host = h.get();
                const nlen: usize = @intCast(h.get());
                if (h.bad or h.p + nlen > h.b.len) break;
                const name = h.b[h.p .. h.p + nlen];
                h.p += nlen;
                if (typ == 2) {
                    var e = Entry{
                        .name = name,
                        .usize = usz,
                        .crc = crc,
                        .has_crc = has_crc,
                        .mtime = if (has_time) mtime else 0,
                        .attr = @intCast(attr & 0xffffffff),
                        .host = @intCast(host),
                        .is_dir = ff & 1 != 0,
                        .size_known = ff & 8 == 0,
                        .solid = comp & 0x40 != 0,
                        .method = @intCast((comp >> 7) & 7),
                        .unp_ver = @intCast(comp & 0x3f),
                        .split_before = flags & 8 != 0,
                        .split_after = flags & 0x10 != 0,
                    };
                    const v1 = e.unp_ver >= 1;
                    var dp: u64 = (comp >> 10) & (if (v1) @as(u64, 0x1f) else 0xf);
                    if (dp > 40) dp = 40;
                    var dict: u64 = @as(u64, 128 * 1024) << @intCast(dp);
                    if (v1) dict += dict / 32 * ((comp >> 15) & 0x1f);
                    e.dict = dict;
                    var cipher: ?rc.Cipher = null;
                    // extra area: encryption, redirection, high precision time
                    if (extra_size > 0 and extra_size <= h.b.len) {
                        var x = Vint{ .b = h.b[h.b.len - @as(usize, @intCast(extra_size)) ..] };
                        while (x.p < x.b.len) {
                            const rs: usize = @intCast(x.get());
                            const rstart = x.p;
                            if (x.bad or rs == 0 or rstart + rs > x.b.len) break;
                            const rt = x.get();
                            var r = Vint{ .b = x.b[x.p .. rstart + rs] };
                            switch (rt) {
                                1 => {
                                    e.encrypted = true;
                                    _ = r.get();
                                    const efl = r.get();
                                    if (!r.bad and r.p + 33 <= r.b.len) {
                                        var c = rc.Cipher{ .rar5 = true, .lg2 = r.b[r.p], .tweak = efl & 2 != 0 };
                                        @memcpy(&c.salt, r.b[r.p + 1 ..][0..16]);
                                        @memcpy(&c.iv, r.b[r.p + 17 ..][0..16]);
                                        if (efl & 1 != 0 and r.p + 45 <= r.b.len) {
                                            c.has_check = true;
                                            @memcpy(&c.check, r.b[r.p + 33 ..][0..12]);
                                        }
                                        cipher = c;
                                    }
                                },
                                3 => {
                                    const tf = r.get();
                                    if (tf & 2 != 0 and !has_time) {
                                        if (tf & 1 != 0) {
                                            if (r.p + 4 <= r.b.len) e.mtime = rd32(r.b, r.p);
                                        } else if (r.p + 8 <= r.b.len) {
                                            const ft = std.mem.readInt(u64, r.b[r.p..][0..8], .little);
                                            e.mtime = @as(i64, @intCast(ft / 10000000)) - 11644473600;
                                        }
                                    }
                                },
                                5 => {
                                    e.redir_type = @intCast(r.get());
                                    _ = r.get();
                                    const l: usize = @intCast(r.get());
                                    if (!r.bad and r.p + l <= r.b.len) e.redir = r.b[r.p .. r.p + l];
                                },
                                else => {},
                            }
                            x.p = rstart + rs;
                        }
                    }
                    rc.addSeg(&e, .{ .fd = fd, .off = data_off, .len = data_size, .enc = cipher });
                    rc.addEntry(&a.entries, e);
                }
            },
            5 => {
                const ef = h.get();
                pf.more = ef & 1 != 0;
                return;
            },
            else => {},
        }
        pos = data_off + data_size;
    }
}

fn dosAttrDir(e: *const Entry) bool {
    return e.attr & 0x10 != 0;
}
fn isUnixHost(e: *const Entry, ver: u8) bool {
    return if (ver == 5) e.host == 1 else e.host == 3;
}

// ---- multi-volume sets ----
const VolStyle = enum { single, part, old };
const VolPlan = struct { style: VolStyle, stem: []const u8, n0: u32 = 1, width: usize = 1, ext: []const u8 = ".rar", first: []const u8 };

fn isDigits(x: []const u8) bool {
    if (x.len == 0) return false;
    for (x) |c| if (c < '0' or c > '9') return false;
    return true;
}

fn planVolumes(path: []const u8) VolPlan {
    var plan = VolPlan{ .style = .single, .stem = path, .first = path };
    if (path.len > 4 and std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".rar")) {
        const base = path[0 .. path.len - 4];
        plan.ext = path[path.len - 4 ..];
        // NAME.partN.rar
        var k = base.len;
        while (k > 0 and base[k - 1] >= '0' and base[k - 1] <= '9') k -= 1;
        if (k < base.len and k >= 5 and std.ascii.eqlIgnoreCase(base[k - 5 .. k], ".part")) {
            plan.style = .part;
            plan.stem = base[0 .. k - 5];
            plan.width = base.len - k;
            plan.n0 = std.fmt.parseInt(u32, base[k..], 10) catch 1;
            if (plan.n0 > 1) {
                const f1 = volumePathN(blk: { var q = plan; q.n0 = plan.n0 - 1; break :blk q; }, 0);
                if (u.stat(f1, true) != null) plan.n0 = 1;
            }
            plan.first = volumePathN(plan, 0);
        } else {
            plan.style = .old;
            plan.stem = base;
        }
    } else if (path.len > 4 and path[path.len - 4] == '.' and std.ascii.isAlphabetic(path[path.len - 3]) and isDigits(path[path.len - 2 ..])) {
        // NAME.r00 / .r01 ...: start from NAME.rar
        const rar = std.fmt.allocPrint(u.alloc, "{s}.rar", .{path[0 .. path.len - 4]}) catch return plan;
        if (u.stat(rar, true) != null) {
            plan.style = .old;
            plan.stem = path[0 .. path.len - 4];
            plan.first = rar;
        }
    }
    return plan;
}

fn volumePathN(plan: VolPlan, i: usize) []const u8 {
    switch (plan.style) {
        .single => return plan.first,
        .part => return std.fmt.allocPrint(u.alloc, "{s}.part{d:0>[3]}{s}", .{ plan.stem, plan.n0 + @as(u32, @intCast(i)), plan.ext, plan.width }) catch plan.first,
        .old => {
            if (i == 0) return std.fmt.allocPrint(u.alloc, "{s}{s}", .{ plan.stem, plan.ext }) catch plan.first;
            const k = i - 1;
            const letter: u8 = 'r' + @as(u8, @intCast(@min(k / 100, 8)));
            return std.fmt.allocPrint(u.alloc, "{s}.{c}{d:0>2}", .{ plan.stem, letter, k % 100 }) catch plan.first;
        },
    }
}

var last_fail: u8 = 3;

fn parseArchive(path: []const u8, charset: cs.Charset) ?Archive {
    var tries: u32 = 0;
    while (true) {
        var plan = planVolumes(path);
        if (plan.style == .part and plan.n0 == 1) plan.first = volumePathN(plan, 0);
        var a = Archive{ .fd = -1, .size = 0, .ver = 0, .entries = u.Vec(Entry).init(u.alloc) };
        var pf = rar3.ParseFlags{};
        var vi: usize = 0;
        while (vi < 4000) {
            const vp = if (plan.style == .single) path else if (vi == 0) plan.first else volumePathN(plan, vi);
            const f = u.File.open(vp, .{ .ACCMODE = .RDONLY }, 0) orelse {
                if (vi == 0) return null;
                u.errf("unrar: cannot find volume {s}\n", .{vp});
                break;
            };
            const vsize: u64 = f.size();
            const sig = readSig(f.fd) orelse {
                if (vi == 0) {
                    u.errf("unrar: {s}: not a RAR archive\n", .{vp});
                    return null;
                }
                u.errf("unrar: {s}: not a RAR volume\n", .{vp});
                break;
            };
            if (vi == 0) {
                a.fd = f.fd;
                a.size = vsize;
                a.ver = sig.ver;
            }
            pf.more = false;
            if (sig.ver == 5) parseRar5(&a, f.fd, vsize, sig.off, &pf) else rar3.parse(&a.entries, f.fd, vsize, sig.off, charset, &pf);
            if (pf.need_pw or pf.bad_pw) break;
            if (vi == 0) {
                a.solid = pf.solid;
                a.multivolume = pf.multi;
            }
            vi += 1;
            const open_tail = a.entries.items.len > 0 and a.entries.items[a.entries.items.len - 1].split_after;
            if (plan.style == .single or (!pf.more and !open_tail)) break;
        }
        if (pf.need_pw) {
            u.errf("unrar: {s}: the archive headers are encrypted; a password is required (-p<password>)\n", .{path});
            last_fail = 11;
            return null;
        }
        if (pf.bad_pw) {
            if (!rc.pw_given and tries < 2) {
                u.err("unrar: the specified password is incorrect\n");
                rc.forgetPassword();
                tries += 1;
                continue;
            }
            u.errf("unrar: {s}: the specified password is incorrect\n", .{path});
            last_fail = 11;
            return null;
        }
        return a;
    }
}

// ---------------------------------------------------------------
// CLI
// ---------------------------------------------------------------
const Cmd = enum { list, list_bare, verbose, test_, extract, extract_flat, print };

const Opts = struct {
    cmd: Cmd = .extract,
    overwrite: enum { ask, yes, no } = .ask,
    junk: bool = false,
    quiet: bool = false,
    charset: cs.Charset = .auto,
    dir: []const u8 = "",
};

fn usage() u8 {
    u.err("Usage: unrar <x|e|l|lb|v|t|p> [-o+|-o-] [-y] [-ep] [-inul] [-O CHARSET] ARCHIVE.rar [FILE...] [DEST/]\n" ++
        "  x  extract with full paths       e  extract without paths\n" ++
        "  l  list   lb  bare list   v  verbose list   t  test   p  print file to stdout\n" ++
        "  -o+ overwrite  -o- never overwrite  -y assume yes  -ep exclude paths  -inul quiet\n" ++
        "  -O CHARSET / --charset=CHARSET   encoding of OEM file names in RAR 2.x-4.x archives:\n" ++
        "       auto (default), utf-8, cp932/sjis, euc-jp, cp437, latin1\n" ++
        "  -p<password> / -hp<password>  decrypt (asked on the terminal when omitted)\n" ++
        "  Supports RAR 5/7 and RAR 2.9-4.x archives (LZ, PPMd, filters), AES encryption and multi-volume sets\n" ++
        "  (NAME.part1.rar ... or NAME.rar NAME.r00 ...; all volumes must be present).\n");
    return 7;
}

pub fn run(args: []const []const u8) u8 {
    var o = Opts{};
    var pos = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    var got_cmd = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--charset=")) {
            o.charset = cs.parse(a[10..]) orelse {
                u.errf("unrar: unknown charset '{s}'\n", .{a[10..]});
                return 7;
            };
        } else if (std.mem.eql(u8, a, "-O")) {
            i += 1;
            if (i >= args.len) return usage();
            o.charset = cs.parse(args[i]) orelse {
                u.errf("unrar: unknown charset '{s}'\n", .{args[i]});
                return 7;
            };
        } else if (a.len > 1 and a[0] == '-') {
            if (std.mem.eql(u8, a, "-o+")) o.overwrite = .yes else if (std.mem.eql(u8, a, "-o-")) o.overwrite = .no else if (std.mem.eql(u8, a, "-y")) o.overwrite = .yes else if (std.mem.eql(u8, a, "-ep")) o.junk = true else if (std.mem.eql(u8, a, "-inul") or std.mem.eql(u8, a, "-idq")) o.quiet = true else if ((std.mem.startsWith(u8, a, "-p") or std.mem.startsWith(u8, a, "-hp")) and !std.mem.eql(u8, a, "-p-")) {
                const pw = if (a[1] == 'h') a[3..] else a[2..];
                if (pw.len > 0) {
                    rc.password = pw;
                    rc.pw_given = true;
                }
            } else if (std.mem.eql(u8, a, "-p-") or std.mem.eql(u8, a, "-r") or std.mem.eql(u8, a, "-kb") or std.mem.eql(u8, a, "--")) {} else if (std.mem.startsWith(u8, a, "-")) {} // other switches are ignored
        } else if (!got_cmd) {
            got_cmd = true;
            const c = a;
            if (std.mem.eql(u8, c, "x")) o.cmd = .extract else if (std.mem.eql(u8, c, "e")) {
                o.cmd = .extract_flat;
                o.junk = true;
            } else if (std.mem.eql(u8, c, "l")) o.cmd = .list else if (std.mem.eql(u8, c, "lb")) o.cmd = .list_bare else if (std.mem.eql(u8, c, "v") or std.mem.eql(u8, c, "vt")) o.cmd = .verbose else if (std.mem.eql(u8, c, "t")) o.cmd = .test_ else if (std.mem.eql(u8, c, "p")) o.cmd = .print else return usage();
        } else pos.push(a);
    }
    if (!got_cmd or pos.items.len == 0) return usage();
    var path = pos.items[0];
    var a = parseArchive(path, o.charset) orelse {
        if (u.stat(path, true) == null) {
            const alt = std.fmt.allocPrint(u.alloc, "{s}.rar", .{path}) catch return 1;
            if (u.stat(alt, true) != null) {
                path = alt;
                return runArchive(alt, &o, pos.items[1..]);
            }
            u.errf("unrar: cannot open {s}\n", .{path});
            return 10;
        }
        return last_fail;
    };
    return runLoaded(&a, path, &o, pos.items[1..]);
}

fn runArchive(path: []const u8, o: *const Opts, rest: []const []const u8) u8 {
    var a = parseArchive(path, o.charset) orelse return 3;
    return runLoaded(&a, path, o, rest);
}

fn matches(name: []const u8, pats: []const []const u8) bool {
    if (pats.len == 0) return true;
    for (pats) |p| {
        if (std.mem.eql(u8, p, name) or u.matchPat(p, name)) return true;
        // directory prefix
        if (name.len > p.len and std.mem.startsWith(u8, name, p) and name[p.len] == '/') return true;
    }
    return false;
}

fn fmtMode(e: *const Entry, ver: u8, buf: *[11]u8) []const u8 {
    if (isUnixHost(e, ver)) {
        const m = e.attr;
        buf[0] = switch (m & linux.S.IFMT) {
            linux.S.IFDIR => 'd',
            linux.S.IFLNK => 'l',
            else => '-',
        };
        const rwx = "rwxrwxrwx";
        for (0..9) |k| buf[1 + k] = if (m & (@as(u32, 1) << @intCast(8 - k)) != 0) rwx[k] else '-';
        buf[10] = ' ';
        return buf[0..10];
    }
    buf[0] = if (e.is_dir) 'd' else '.';
    buf[1] = if (e.attr & 1 != 0) 'R' else '.';
    buf[2] = if (e.attr & 2 != 0) 'H' else '.';
    buf[3] = if (e.attr & 4 != 0) 'S' else '.';
    buf[4] = 'A';
    return buf[0..5];
}

fn runLoaded(a: *Archive, path: []const u8, o: *const Opts, rest: []const []const u8) u8 {
    var pats = u.Vec([]const u8).init(u.alloc);
    var dest: []const u8 = o.dir;
    for (rest) |r| {
        if (r.len > 0 and r[r.len - 1] == '/' and (o.cmd == .extract or o.cmd == .extract_flat)) dest = std.mem.trimEnd(u8, r, "/") else pats.push(r);
    }
    // names
    for (a.entries.items) |*e| rc.finishName(e, a.ver, o.charset);
    switch (o.cmd) {
        .list, .verbose => return list(a, path, o, pats.items),
        .list_bare => {
            for (a.entries.items) |*e| if (matches(e.uname, pats.items)) u.outf("{s}\n", .{e.uname});
            return 0;
        },
        else => {},
    }
    return extract(a, path, o, pats.items, dest);
}

fn list(a: *Archive, path: []const u8, o: *const Opts, pats: []const []const u8) u8 {
    u.outf("Archive: {s}\nDetails: RAR {s}\n\n", .{ path, if (a.ver == 5) "5" else "4" });
    u.out(" Attributes      Size    Packed Ratio    Date    Time   Checksum  Name\n----------- ---------  -------- ----- ---------- -----  --------  ----\n");
    var tot: u64 = 0;
    var totp: u64 = 0;
    var n: usize = 0;
    var tb: [32]u8 = undefined;
    var mb: [11]u8 = undefined;
    for (a.entries.items) |*e| {
        if (!matches(e.uname, pats)) continue;
        const attrs = fmtMode(e, a.ver, &mb);
        const ratio: u64 = if (e.usize == 0) 0 else (e.psize * 100) / e.usize;
        const when = if (e.mtime == 0) "                " else au.fmtLocal(e.mtime, &tb);
        u.outf("{s: >11} {d: >9}  {d: >8} {d: >4}% {s}  {x:0>8}  {s}\n", .{ attrs, e.usize, e.psize, ratio, when, e.crc, e.uname });
        _ = o;
        tot += e.usize;
        totp += e.psize;
        n += 1;
    }
    const ratio: u64 = if (tot == 0) 0 else (totp * 100) / tot;
    u.outf("----------- ---------  -------- ----- ---------- -----  --------  ----\n            {d: >9}  {d: >8} {d: >4}%                                {d}\n", .{ tot, totp, ratio, n });
    return 0;
}

fn extract(a: *Archive, path: []const u8, o: *const Opts, pats: []const []const u8, dest: []const u8) u8 {
    const testing = o.cmd == .test_;
    const printing = o.cmd == .print;
    if (!o.quiet and !printing) u.outf("\n{s} {s}\n\n", .{ if (testing) "Testing archive" else "Extracting from", path });
    if (dest.len > 0 and !testing and !printing) _ = au.mkdirp("", dest, true);
    var dec = rc.Decoder.init(a.fd, a.solid);
    var rcode: u8 = 0;
    var any = false;
    var files: usize = 0;
    var bad: usize = 0;
    for (a.entries.items) |*e| {
        const want = matches(e.uname, pats);
        if (want) any = true;
        if (e.split_before or e.split_after) {
            if (want) {
                u.errf("unrar: {s}: volume missing (the file continues in another volume)\n", .{e.uname});
                rcode = 1;
            }
            dec.broken = true;
            continue;
        }
        const cip: ?rc.Cipher = if (e.segs.len > 0 and !e.is_dir and e.redir_type == 0) e.segs[0].enc else null;
        if (cip != null and (want or e.solid or a.solid)) {
            switch (rc.ensurePassword(cip.?)) {
                .ok => {},
                .none => {
                    if (want) u.errf("unrar: {s}: encrypted file; a password is required (-p<password>)\n", .{e.uname});
                    rcode = 11;
                    dec.broken = true;
                    continue;
                },
                .wrong => {
                    if (want) u.errf("unrar: {s}: the specified password is incorrect\n", .{e.uname});
                    rcode = 11;
                    dec.broken = true;
                    continue;
                },
            }
        }
        // redirections (symlinks, hardlinks) carry no data
        if (e.redir_type != 0) {
            if (want and !testing and !printing) makeLink(e, dest, o);
            continue;
        }
        if (e.is_dir) {
            if (want and !testing and !printing and !o.junk) {
                const rel = au.safePath(e.uname, false) orelse continue;
                if (!au.mkdirp(dest, rel, true)) rcode = 1 else if (!o.quiet) u.outf("Creating    {s}  OK\n", .{rel});
            }
            continue;
        }
        // decide the target before decoding; unwanted files in solid archives are still decoded
        var out_fd: i32 = -1;
        var dest_path: []const u8 = "";
        var created = false;
        if (want and !testing and !printing) {
            const rel = au.safePath(e.uname, o.junk) orelse {
                u.errf("unrar: skipping unsafe path: {s}\n", .{e.uname});
                rcode = 1;
                continue_decode_only(&dec, a, e);
                continue;
            };
            dest_path = au.joinPath(dest, rel);
            if (!au.mkdirp(dest, rel, false)) {
                u.errf("unrar: cannot create directory for {s}\n", .{dest_path});
                rcode = 1;
                continue_decode_only(&dec, a, e);
                continue;
            }
            var skip = false;
            if (u.stat(dest_path, false) != null) {
                if (o.overwrite == .no) skip = true else if (o.overwrite == .ask and !au.confirmOverwrite(dest_path)) skip = true else _ = linux.unlink(u.zstr(dest_path));
            }
            if (skip) {
                continue_decode_only(&dec, a, e);
                continue;
            }
            const mode: u32 = if (isUnixHost(e, a.ver)) (e.attr & 0o777) else 0o644;
            const f = u.File.open(dest_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, if (mode == 0) 0o644 else mode) orelse {
                u.errf("unrar: cannot create {s}\n", .{dest_path});
                rcode = 1;
                continue_decode_only(&dec, a, e);
                continue;
            };
            out_fd = f.fd;
            created = true;
        } else if (want and printing) out_fd = 1;
        const res = dec.unpack(e, a.ver, out_fd, want and (testing or printing or created));
        if (created) _ = linux.close(out_fd);
        if (!want) continue;
        files += 1;
        switch (res) {
            .ok => {
                if (created and e.mtime != 0) au.setMtime(dest_path, e.mtime, false);
                if (!o.quiet and !printing) u.outf("{s: <11} {s}  OK\n", .{ if (testing) "Testing" else "Extracting", e.uname });
            },
            else => {
                bad += 1;
                rcode = if (res == .unsupported) 10 else 3;
                const hint: []const u8 = if (e.segs.len > 0 and e.segs[0].enc != null and res == .crc) " (wrong password?)" else "";
                u.errf("{s: <11} {s}  {s}{s}\n", .{ if (testing) "Testing" else "Extracting", e.uname, rc.resultMsg(res), hint });
                if (created and res != .crc) _ = linux.unlink(u.zstr(dest_path));
            },
        }
    }
    if (!any and pats.len > 0) {
        u.err("unrar: no files to extract\n");
        return 10;
    }
    if (!o.quiet and !printing) {
        if (bad == 0) u.outf("All OK\n", .{}) else u.outf("Total errors: {d}\n", .{bad});
    }
    return rcode;
}

fn continue_decode_only(dec: *rc.Decoder, a: *Archive, e: *Entry) void {
    if (a.solid or e.solid) _ = dec.unpack(e, a.ver, -1, false);
}

fn makeLink(e: *const Entry, dest: []const u8, o: *const Opts) void {
    const rel = au.safePath(e.uname, o.junk) orelse return;
    const target = e.redir orelse return;
    const dp = au.joinPath(dest, rel);
    if (!au.mkdirp(dest, rel, false)) return;
    if (u.stat(dp, false) != null) {
        if (o.overwrite == .no) return;
        _ = linux.unlink(u.zstr(dp));
    }
    switch (e.redir_type) {
        1 => {
            var tmp = u.Vec(u8).init(u.alloc);
            tmp.pushSlice(target);
            if (!au.safeLinkTarget(tmp.items)) {
                u.errf("unrar: skipping symlink with unsafe target: {s}\n", .{e.uname});
                return;
            }
            if (!u.ok(linux.symlink(u.zstr(target), u.zstr(dp)))) u.errf("unrar: cannot create symlink {s}\n", .{dp});
        },
        4, 5 => {
            const tr = au.safePath(target, false) orelse return;
            if (!u.ok(linux.link(u.zstr(au.joinPath(dest, tr)), u.zstr(dp)))) u.errf("unrar: cannot link {s}\n", .{dp});
        },
        else => {},
    }
}
