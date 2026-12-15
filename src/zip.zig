// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// zip.zig - unzip and zip applets (ZIP / ZIP64, store + deflate)
//
// File names inside ZIP archives written on Japanese Windows are usually CP932
// (Shift_JIS) without the UTF-8 flag. unzip therefore decodes names as:
//   1. UTF-8 when general purpose bit 11 is set,
//   2. the Info-ZIP Unicode Path extra field (0x7075) when present and valid,
//   3. the charset given with -O / -I / --charset (or "auto"),
//   4. auto: UTF-8 if valid, else CP932, else EUC-JP, else CP437.
// Names are always written to the file system as UTF-8.
const std = @import("std");
const u = @import("util.zig");
const au = @import("arcutil.zig");
const cs = @import("charset.zig");
const linux = std.os.linux;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const flate = std.compress.flate;
const ac = @import("arccrypt.zig");

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn rd64(b: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, b[o..][0..8], .little);
}
fn wr16(v: *u.Vec(u8), x: u16) void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, x, .little);
    v.pushSlice(&b);
}
fn wr32(v: *u.Vec(u8), x: u32) void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, x, .little);
    v.pushSlice(&b);
}
fn wr64(v: *u.Vec(u8), x: u64) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, x, .little);
    v.pushSlice(&b);
}

// ===================================================================
// archive reading
// ===================================================================
const Entry = struct {
    raw_name: []const u8,
    name: []const u8, // UTF-8
    extra: []const u8,
    comment: []const u8,
    made_by: u16,
    flags: u16,
    method: u16,
    dos_time: u16,
    dos_date: u16,
    crc: u32,
    csize: u64,
    usize: u64,
    lho: u64,
    disk: u32 = 0,
    int_attr: u16,
    ext_attr: u32,
    mtime: i64, // unix seconds
    is_dir: bool,

    fn unixMode(self: *const Entry) u32 {
        return if (self.made_by >> 8 == 3) self.ext_attr >> 16 else 0;
    }
    fn isSymlink(self: *const Entry) bool {
        return self.unixMode() & linux.S.IFMT == linux.S.IFLNK;
    }
};

const Vol = struct { fd: i32, size: u64, start: u64 };

const Zip = struct {
    fd: i32,
    size: u64,
    vols: u.Vec(Vol),
    split: bool = false,
    base: u64 = 0, // bytes prepended to the archive (self-extractors)
    entries: u.Vec(Entry),
    comment: []const u8 = "",
};

const ZipError = error{ NotZip, Corrupt };

/// read from the logical archive (all disks of a split archive concatenated)
fn readAt(z: *const Zip, buf: []u8, off: u64) bool {
    var done: usize = 0;
    var pos = off;
    while (done < buf.len) {
        var found = false;
        for (z.vols.items) |v| {
            if (pos >= v.start and pos < v.start + v.size) {
                const n: usize = @intCast(@min(@as(u64, buf.len - done), v.start + v.size - pos));
                if (!au.preadAll(v.fd, buf[done..][0..n], pos - v.start)) return false;
                done += n;
                pos += n;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn findExtra(extra: []const u8, id: u16) ?[]const u8 {
    var i: usize = 0;
    while (i + 4 <= extra.len) {
        const eid = rd16(extra, i);
        const sz = rd16(extra, i + 2);
        if (i + 4 + sz > extra.len) return null;
        if (eid == id) return extra[i + 4 .. i + 4 + sz];
        i += 4 + sz;
    }
    return null;
}

fn decodeName(raw: []const u8, flags: u16, extra: []const u8, charset: cs.Charset) []const u8 {
    var out = u.Vec(u8).init(u.alloc);
    if (flags & 0x800 != 0) {
        cs.toUtf8(.utf8, raw, &out);
        return out.items;
    }
    if (findExtra(extra, 0x7075)) |up| {
        if (up.len > 5 and up[0] == 1 and rd32(up, 1) == std.hash.Crc32.hash(raw) and cs.validUtf8(up[5..])) {
            return up[5..];
        }
    }
    cs.toUtf8(charset, raw, &out);
    return out.items;
}

fn openZip(path: []const u8, charset: cs.Charset) ZipError!Zip {
    const f = u.File.open(path, .{ .ACCMODE = .RDONLY }, 0) orelse return error.NotZip;
    var z = Zip{ .fd = f.fd, .size = f.size(), .vols = u.Vec(Vol).init(u.alloc), .entries = u.Vec(Entry).init(u.alloc) };
    if (z.size < 22) return error.NotZip;
    // locate the end of central directory record
    const tail_len: usize = @intCast(@min(z.size, 65535 + 22 + 20));
    const tail = u.alloc.alloc(u8, tail_len) catch return error.Corrupt;
    defer u.alloc.free(tail);
    const tail_off = z.size - tail_len;
    if (!au.preadAll(z.fd, tail, tail_off)) return error.Corrupt;
    var p: usize = tail_len - 22 + 1;
    var eocd: ?usize = null;
    while (p > 0) {
        p -= 1;
        if (rd32(tail, p) == 0x06054b50 and p + 22 + rd16(tail, p + 20) <= tail_len) {
            eocd = p;
            break;
        }
    }
    const e = eocd orelse return error.NotZip;
    const eocd_pos = tail_off + e;
    var this_disk: u32 = rd16(tail, e + 4);
    var cd_disk: u32 = rd16(tail, e + 6);
    var total: u64 = rd16(tail, e + 10);
    var cd_size: u64 = rd32(tail, e + 12);
    var cd_off: u64 = rd32(tail, e + 16);
    z.comment = u.alloc.dupe(u8, tail[e + 22 .. e + 22 + rd16(tail, e + 20)]) catch return error.Corrupt;
    var end_of_cd: u64 = eocd_pos;
    if (e >= 20 and rd32(tail, e - 20) == 0x07064b50) {
        const e64_off = rd64(tail, e - 20 + 8);
        var h: [56]u8 = undefined;
        var real = e64_off;
        // account for prepended data: the zip64 record sits right before its locator
        if (eocd_pos >= 20 + 56 and au.preadAll(z.fd, &h, eocd_pos - 20 - 56) and rd32(&h, 0) == 0x06064b50 and e64_off + 56 != eocd_pos - 20) real = eocd_pos - 20 - 56;
        if (au.preadAll(z.fd, &h, real) and rd32(&h, 0) == 0x06064b50) {
            this_disk = rd32(&h, 16);
            cd_disk = rd32(&h, 20);
            total = rd64(&h, 32);
            cd_size = rd64(&h, 40);
            cd_off = rd64(&h, 48);
            end_of_cd = real;
        }
    }
    if (cd_size > end_of_cd) return error.Corrupt;
    // base offset (self-extracting archives)
    if (this_disk == 0 and end_of_cd >= cd_size + cd_off) z.base = end_of_cd - cd_size - cd_off;
    if (this_disk > 0) {
        // split archive: NAME.z01 ... NAME.zNN precede NAME.zip
        z.split = true;
        const stem = if (path.len > 4 and std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".zip")) path[0 .. path.len - 4] else path;
        var start: u64 = 0;
        var di: u32 = 0;
        while (di < this_disk) : (di += 1) {
            const vp = std.fmt.allocPrint(u.alloc, "{s}.z{d:0>2}", .{ stem, di + 1 }) catch return error.Corrupt;
            const vf = u.File.open(vp, .{ .ACCMODE = .RDONLY }, 0) orelse {
                u.errf("unzip: cannot open split volume {s}\n", .{vp});
                return error.Corrupt;
            };
            const vs: u64 = vf.size();
            z.vols.push(.{ .fd = vf.fd, .size = vs, .start = start });
            start += vs;
        }
        z.vols.push(.{ .fd = f.fd, .size = z.size, .start = start });
    } else z.vols.push(.{ .fd = f.fd, .size = z.size, .start = 0 });
    const cd_start: u64 = if (cd_disk < z.vols.items.len) z.vols.items[cd_disk].start + cd_off + z.base else return error.Corrupt;
    if (cd_size > (1 << 30)) return error.Corrupt;
    const cd = u.alloc.alloc(u8, @intCast(cd_size)) catch return error.Corrupt;
    if (!readAt(&z, cd, cd_start)) return error.Corrupt;
    var o: usize = 0;
    var count: u64 = 0;
    while (o + 46 <= cd.len and rd32(cd, o) == 0x02014b50) : (count += 1) {
        const nl = rd16(cd, o + 28);
        const xl = rd16(cd, o + 30);
        const cl = rd16(cd, o + 32);
        if (o + 46 + nl + xl + cl > cd.len) return error.Corrupt;
        var en = Entry{
            .raw_name = cd[o + 46 ..][0..nl],
            .name = "",
            .extra = cd[o + 46 + nl ..][0..xl],
            .comment = cd[o + 46 + nl + xl ..][0..cl],
            .made_by = rd16(cd, o + 4),
            .flags = rd16(cd, o + 8),
            .method = rd16(cd, o + 10),
            .dos_time = rd16(cd, o + 12),
            .dos_date = rd16(cd, o + 14),
            .crc = rd32(cd, o + 16),
            .csize = rd32(cd, o + 20),
            .usize = rd32(cd, o + 24),
            .lho = rd32(cd, o + 42),
            .disk = rd16(cd, o + 34),
            .int_attr = rd16(cd, o + 36),
            .ext_attr = rd32(cd, o + 38),
            .mtime = 0,
            .is_dir = false,
        };
        if (findExtra(en.extra, 0x0001)) |z64| {
            var q: usize = 0;
            if (en.usize == 0xffffffff and q + 8 <= z64.len) {
                en.usize = rd64(z64, q);
                q += 8;
            }
            if (en.csize == 0xffffffff and q + 8 <= z64.len) {
                en.csize = rd64(z64, q);
                q += 8;
            }
            if (en.lho == 0xffffffff and q + 8 <= z64.len) {
                en.lho = rd64(z64, q);
                q += 8;
            }
            if (en.disk == 0xffff and q + 4 <= z64.len) en.disk = @intCast(rd32(z64, q));
        }
        if (en.disk != 0) {
            if (en.disk >= z.vols.items.len) return error.Corrupt;
            en.lho += z.vols.items[en.disk].start;
        }
        en.name = decodeName(en.raw_name, en.flags, en.extra, charset);
        en.mtime = au.dosToUnix(en.dos_date, en.dos_time);
        if (findExtra(en.extra, 0x5455)) |ut| {
            if (ut.len >= 5 and ut[0] & 1 != 0) en.mtime = @as(i32, @bitCast(rd32(ut, 1)));
        }
        const um = en.unixMode();
        en.is_dir = (en.name.len > 0 and en.name[en.name.len - 1] == '/') or (um & linux.S.IFMT == linux.S.IFDIR) or (en.made_by >> 8 != 3 and en.ext_attr & 0x10 != 0 and en.usize == 0);
        z.entries.push(en);
        o += 46 + nl + xl + cl;
    }
    if (count == 0 and total != 0) return error.Corrupt;
    return z;
}

// ---- data access ----
/// per-entry decryption state
const Dec = union(enum) {
    none,
    zc: ac.ZipCrypto,
    aes: ac.WzAes,
    fn apply(self: *Dec, buf: []u8) void {
        switch (self.*) {
            .none => {},
            .zc => |*c| c.decrypt(buf),
            .aes => |*c| c.decrypt(buf),
        }
    }
};

const Range = struct {
    reader: Reader,
    z: *const Zip,
    dec: *Dec,
    pos: u64,
    remaining: u64,
    fn init(z: *const Zip, dec: *Dec, pos: u64, len: u64, buffer: []u8) Range {
        return .{ .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 }, .z = z, .dec = dec, .pos = pos, .remaining = len };
    }
    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Range = @alignCast(@fieldParentPtr("reader", r));
        if (self.remaining == 0) return error.EndOfStream;
        var buf: [16384]u8 = undefined;
        const want: usize = @intCast(@min(@as(u64, limit.minInt(buf.len)), self.remaining));
        if (want == 0) return 0;
        if (!readAt(self.z, buf[0..want], self.pos)) return error.ReadFailed;
        self.dec.apply(buf[0..want]);
        self.pos += want;
        self.remaining -= want;
        try w.writeAll(buf[0..want]);
        return want;
    }
    /// run the rest of the ciphertext through the decryptor (authentication code coverage)
    fn drain(self: *Range) bool {
        var buf: [16384]u8 = undefined;
        while (self.remaining > 0) {
            const n: usize = @intCast(@min(@as(u64, buf.len), self.remaining));
            if (!readAt(self.z, buf[0..n], self.pos)) return false;
            self.dec.apply(buf[0..n]);
            self.pos += n;
            self.remaining -= n;
        }
        return true;
    }
};

fn dataStart(z: *const Zip, e: *const Entry) ?u64 {
    var h: [30]u8 = undefined;
    const off = e.lho + z.base;
    if (!readAt(z, &h, off) or rd32(&h, 0) != 0x04034b50) return null;
    return off + 30 + rd16(&h, 26) + rd16(&h, 28);
}

const Fail = enum { ok, unsupported, encrypted, badpass, corrupt, crc, write };

// ---- passwords ----
var password: ?[]const u8 = null;
var password_given = false; // supplied with -P: never prompt again
var prompt_tries: u32 = 0;
var prompt_denied = false;

fn needPassword(entry_name: []const u8, retry: bool) ?[]const u8 {
    if (password != null and !retry) return password;
    if (password_given or prompt_denied) return null;
    if (prompt_tries >= 3) return null;
    prompt_tries += 1;
    var pb: [600]u8 = undefined;
    const msg = std.fmt.bufPrint(&pb, "[{s}] password: ", .{entry_name}) catch "password: ";
    const pw = ac.askPassword(msg) orelse {
        prompt_denied = true;
        return null;
    };
    password = pw;
    return pw;
}

fn hasAesExtra(e: *const Entry) ?struct { strength: u8, method: u16, ae2: bool } {
    const x = findExtra(e.extra, 0x9901) orelse return null;
    if (x.len < 7) return null;
    return .{ .strength = x[4], .method = rd16(x, 5), .ae2 = rd16(x, 0) == 2 };
}

/// Stream the decompressed contents of `e` to `sink` (a callback). Verifies CRC.
fn inflateEntry(z: *const Zip, e: *const Entry, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8) bool) Fail {
    var retry = false;
    while (true) {
        const f = inflateOnce(z, e, ctx, emit, retry);
        if (f == .badpass and !password_given and !prompt_denied and prompt_tries < 3) {
            u.err("unzip: incorrect password\n");
            retry = true;
            continue;
        }
        return f;
    }
}

fn inflateOnce(z: *const Zip, e: *const Entry, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8) bool, retry: bool) Fail {
    var method = e.method;
    var start = dataStart(z, e) orelse return .corrupt;
    var clen = e.csize;
    var dec: Dec = .none;
    var aes_ae2 = false;
    var aes_mac_at: u64 = 0;
    if (e.flags & 1 != 0) {
        const pw = needPassword(e.name, retry) orelse return .encrypted;
        if (e.method == 99) {
            const ax = hasAesExtra(e) orelse return .unsupported;
            const sl = ac.WzAes.saltLen(ax.strength);
            if (sl == 0) return .unsupported;
            if (clen < sl + 2 + 10) return .corrupt;
            var hdr: [18]u8 = undefined;
            if (!readAt(z, hdr[0 .. sl + 2], start)) return .corrupt;
            var w = ac.WzAes.init(pw, hdr[0..sl], ax.strength) orelse return .unsupported;
            if (!std.mem.eql(u8, &w.pwv, hdr[sl .. sl + 2])) return .badpass;
            dec = .{ .aes = w };
            start += sl + 2;
            clen -= sl + 2 + 10;
            aes_mac_at = start + clen;
            aes_ae2 = ax.ae2;
            method = ax.method;
        } else {
            if (clen < 12) return .corrupt;
            var hdr: [12]u8 = undefined;
            if (!readAt(z, &hdr, start)) return .corrupt;
            var c = ac.ZipCrypto.init(pw);
            c.decrypt(&hdr);
            const check: u8 = if (e.flags & 8 != 0) @truncate(e.dos_time >> 8) else @truncate(e.crc >> 24);
            if (hdr[11] != check) return .badpass;
            dec = .{ .zc = c };
            start += 12;
            clen -= 12;
        }
    }
    if (method != 0 and method != 8) return .unsupported;
    if (start + clen > z.vols.items[z.vols.items.len - 1].start + z.size) return .corrupt;
    var crc = std.hash.Crc32.init();
    var total: u64 = 0;
    var buf: [32768]u8 = undefined;
    if (method == 0) {
        var pos = start;
        var left = clen;
        while (left > 0) {
            const n: usize = @intCast(@min(left, buf.len));
            if (!readAt(z, buf[0..n], pos)) return .corrupt;
            dec.apply(buf[0..n]);
            crc.update(buf[0..n]);
            if (!emit(ctx, buf[0..n])) return .write;
            pos += n;
            left -= n;
            total += n;
        }
    } else {
        var rbuf: [16384]u8 = undefined;
        var src = Range.init(z, &dec, start, clen, &rbuf);
        const window = u.alloc.alloc(u8, flate.max_window_len) catch return .corrupt;
        defer u.alloc.free(window);
        var eng = flate.Decompress.init(&src.reader, .raw, window);
        while (true) {
            const n = eng.reader.readSliceShort(&buf) catch return .corrupt;
            if (n == 0) break;
            crc.update(buf[0..n]);
            if (!emit(ctx, buf[0..n])) return .write;
            total += n;
        }
        if (!src.drain()) return .corrupt;
    }
    if (dec == .aes) {
        var mac: [10]u8 = undefined;
        if (!readAt(z, &mac, aes_mac_at)) return .corrupt;
        const want = dec.aes.finalMac();
        if (!std.mem.eql(u8, &want, &mac)) return .crc;
    }
    if (total != e.usize) return .crc;
    if (!(aes_ae2 and dec == .aes) and crc.final() != e.crc) return .crc;
    return .ok;
}

// ===================================================================
// unzip
// ===================================================================
const UOpts = struct {
    list: bool = false,
    verbose: bool = false,
    test_only: bool = false,
    pipe: bool = false,
    quiet: u8 = 0,
    overwrite: bool = false,
    never: bool = false,
    junk: bool = false,
    no_times: bool = false,
    names_only: bool = false,
    dir: []const u8 = "",
    charset: cs.Charset = .auto,
};

const FdSink = struct { fd: i32 };
fn fdEmit(s: FdSink, data: []const u8) bool {
    if (s.fd < 0) return true;
    return (u.File{ .fd = s.fd }).write(data);
}
const MemSink = struct { v: *u.Vec(u8) };
fn memEmit(s: MemSink, data: []const u8) bool {
    if (s.v.items.len + data.len > 65536) return false;
    s.v.pushSlice(data);
    return true;
}

fn selected(name: []const u8, inc: []const []const u8, exc: []const []const u8) bool {
    var ok = inc.len == 0;
    for (inc) |p| if (std.mem.eql(u8, p, name) or u.matchPat(p, name)) {
        ok = true;
        break;
    };
    if (!ok) return false;
    for (exc) |p| if (std.mem.eql(u8, p, name) or u.matchPat(p, name)) return false;
    return true;
}

fn failMsg(f: Fail) []const u8 {
    return switch (f) {
        .ok => "ok",
        .unsupported => "unsupported compression method",
        .encrypted => "encrypted (password required)",
        .badpass => "incorrect password",
        .corrupt => "corrupt data",
        .crc => "bad CRC",
        .write => "write error",
    };
}

fn fixedMode(e: *const Entry) u32 {
    const m = e.unixMode() & 0o777;
    return if (m == 0) 0o666 else m;
}

fn unzipUsage() u8 {
    u.err("Usage: unzip [-lvtpcqonjDZ] [-O CHARSET] [-d DIR] FILE[.zip] [PATTERN...] [-x PATTERN...]\n" ++
        "  -l list  -v verbose list  -t test  -p extract to stdout  -q quiet  -o overwrite\n" ++
        "  -n never overwrite  -j junk paths  -D do not restore times  -d DIR extract into DIR\n" ++
        "  -O/-I CHARSET  charset of undeclared file names: auto (default), utf-8, cp932/sjis,\n" ++
        "                 euc-jp, cp437, latin1\n" ++
        "  -P PASSWORD  decrypt (ZipCrypto and WinZip AES-128/256); without -P the password is asked on the terminal\n" ++
        "  -Z1  list names only. Split archives (NAME.z01 .. NAME.zip) are read when all parts are present.\n");
    return 10;
}

pub fn unzip(args: []const []const u8) u8 {
    var o = UOpts{};
    var zipfile: ?[]const u8 = null;
    var inc = u.Vec([]const u8).init(u.alloc);
    var exc = u.Vec([]const u8).init(u.alloc);
    var in_exc = false;
    var i: usize = 0;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!opts_done and std.mem.eql(u8, a, "--")) {
            opts_done = true;
            continue;
        }
        if (!opts_done and std.mem.startsWith(u8, a, "--charset=")) {
            o.charset = cs.parse(a[10..]) orelse {
                u.errf("unzip: unknown charset '{s}'\n", .{a[10..]});
                return 10;
            };
            continue;
        }
        if (!opts_done and a.len > 1 and a[0] == '-') {
            var k: usize = 1;
            while (k < a.len) : (k += 1) {
                switch (a[k]) {
                    'l' => o.list = true,
                    'v' => o.verbose = true,
                    't' => o.test_only = true,
                    'p', 'c' => o.pipe = true,
                    'q' => o.quiet += 1,
                    'o' => o.overwrite = true,
                    'n' => o.never = true,
                    'j' => o.junk = true,
                    'D' => o.no_times = true,
                    'a', 'b', 'L', 'U', 'X', 'K', 'M', 'C', 'S', 'V', 'T', 'W', 'u', 'f' => {},
                    'Z' => {
                        if (k + 1 < a.len and a[k + 1] == '1') {
                            o.names_only = true;
                            k += 1;
                        } else o.list = true;
                    },
                    'x' => {
                        in_exc = true;
                        break;
                    },
                    'P' => {
                        const val: []const u8 = if (k + 1 < a.len) a[k + 1 ..] else blk: {
                            i += 1;
                            if (i >= args.len) return unzipUsage();
                            break :blk args[i];
                        };
                        password = val;
                        password_given = true;
                        break;
                    },
                    'd', 'O', 'I' => {
                        const opt = a[k];
                        const val: []const u8 = if (k + 1 < a.len) a[k + 1 ..] else blk: {
                            i += 1;
                            if (i >= args.len) return unzipUsage();
                            break :blk args[i];
                        };
                        if (opt == 'd') o.dir = val else o.charset = cs.parse(val) orelse {
                            u.errf("unzip: unknown charset '{s}'\n", .{val});
                            return 10;
                        };
                        break;
                    },
                    'h' => return unzipUsage(),
                    else => {
                        u.errf("unzip: invalid option -{c}\n", .{a[k]});
                        return unzipUsage();
                    },
                }
            }
            continue;
        }
        if (zipfile == null) zipfile = a else if (in_exc) exc.push(a) else inc.push(a);
    }
    const zf = zipfile orelse return unzipUsage();
    var path = zf;
    if (u.stat(path, true) == null) {
        const alt = std.fmt.allocPrint(u.alloc, "{s}.zip", .{zf}) catch return 4;
        if (u.stat(alt, true) != null) path = alt else {
            u.errf("unzip:  cannot find or open {s}, {s}.zip.\n", .{ zf, zf });
            return 9;
        }
    }
    var z = openZip(path, o.charset) catch |e| {
        u.errf("unzip:  cannot find zipfile directory in {s}{s}\n", .{ path, if (e == error.Corrupt) " (corrupt)" else "" });
        return 9;
    };
    if (o.names_only) {
        var any = false;
        for (z.entries.items) |*e| if (selected(e.name, inc.items, exc.items)) {
            u.outf("{s}\n", .{e.name});
            any = true;
        };
        return if (any or inc.items.len == 0) 0 else 11;
    }
    if (o.list or o.verbose) return listZip(&z, path, &o, inc.items, exc.items);
    return extractZip(&z, path, &o, inc.items, exc.items);
}

fn listZip(z: *Zip, path: []const u8, o: *const UOpts, inc: []const []const u8, exc: []const []const u8) u8 {
    if (o.quiet < 2) u.outf("Archive:  {s}\n", .{path});
    if (o.verbose) {
        u.out(" Length   Method    Size  Cmpr    Date    Time   CRC-32   Name\n--------  ------  ------- ---- ---------- ----- --------  ----\n");
    } else u.out("  Length      Date    Time    Name\n---------  ---------- -----   ----\n");
    var tot: u64 = 0;
    var tot_c: u64 = 0;
    var n: usize = 0;
    var dt: [32]u8 = undefined;
    for (z.entries.items) |*e| {
        if (!selected(e.name, inc, exc)) continue;
        const when = au.fmtDos(e.dos_date, e.dos_time, &dt);
        if (o.verbose) {
            const meth = switch (e.method) {
                0 => "Stored",
                8 => "Defl:N",
                9 => "Defl:S",
                12 => "BZip2",
                14 => "LZMA",
                93 => "Zstd",
                else => "Other",
            };
            const pct: u64 = if (e.usize == 0) 0 else 100 -| @divTrunc(e.csize * 100, e.usize);
            u.outf("{d:>8}  {s:<6} {d:>8} {d:>3}% {s} {x:0>8}  {s}\n", .{ e.usize, meth, e.csize, pct, when, e.crc, e.name });
        } else u.outf("{d:>9}  {s}   {s}\n", .{ e.usize, when, e.name });
        tot += e.usize;
        tot_c += e.csize;
        n += 1;
    }
    if (o.verbose) {
        const pct: u64 = if (tot == 0) 0 else 100 -| @divTrunc(tot_c * 100, tot);
        u.outf("--------          -------  ---                            -------\n{d:>8}         {d:>8} {d:>3}%                            {d} file{s}\n", .{ tot, tot_c, pct, n, if (n == 1) "" else "s" });
    } else u.outf("---------                     -------\n{d:>9}                     {d} file{s}\n", .{ tot, n, if (n == 1) "" else "s" });
    return if (n == 0 and inc.len > 0) 11 else 0;
}

fn extractZip(z: *Zip, path: []const u8, o: *const UOpts, inc: []const []const u8, exc: []const []const u8) u8 {
    if (o.quiet == 0 and !o.pipe) u.outf("Archive:  {s}\n", .{path});
    var rc: u8 = 0;
    var matched: usize = 0;
    var errors: usize = 0;
    var badpw = false;
    const base = o.dir;
    if (base.len > 0 and !o.test_only and !o.pipe) _ = au.mkdirp("", base, true);
    for (z.entries.items) |*e| {
        if (!selected(e.name, inc, exc)) continue;
        matched += 1;
        if (o.pipe) {
            if (e.is_dir) continue;
            const f = inflateEntry(z, e, FdSink{ .fd = 1 }, fdEmit);
            if (f != .ok) {
                u.errf("unzip: {s}: {s}\n", .{ e.name, failMsg(f) });
                rc = 2;
                if (f == .badpass or f == .encrypted) badpw = true;
            }
            continue;
        }
        if (o.test_only) {
            if (e.is_dir) continue;
            const f = inflateEntry(z, e, FdSink{ .fd = -1 }, fdEmit);
            if (f == .ok) {
                if (o.quiet == 0) u.outf("    testing: {s: <20}   OK\n", .{e.name});
            } else {
                u.outf("    testing: {s: <20}   {s}\n", .{ e.name, failMsg(f) });
                errors += 1;
                if (f == .badpass or f == .encrypted) badpw = true;
            }
            continue;
        }
        var raw = e.name;
        if (e.made_by >> 8 == 0 or e.made_by >> 8 == 10) {
            const tmp = u.alloc.dupe(u8, raw) catch return 4;
            std.mem.replaceScalar(u8, tmp, '\\', '/');
            raw = tmp;
        }
        const rel = au.safePath(raw, o.junk and !e.is_dir) orelse {
            if (e.is_dir and (raw.len == 0 or o.junk)) continue;
            u.errf("unzip: skipping unsafe path: {s}\n", .{e.name});
            rc = 1;
            continue;
        };
        const dest = au.joinPath(base, rel);
        if (e.is_dir) {
            if (o.junk) continue;
            if (!au.mkdirp(base, rel, true)) {
                u.errf("unzip: cannot create directory {s}\n", .{dest});
                rc = 1;
                continue;
            }
            if (o.quiet == 0) u.outf("   creating: {s}/\n", .{rel});
            continue;
        }
        if (!au.mkdirp(base, rel, false)) {
            u.errf("unzip: cannot create parent directory of {s}\n", .{dest});
            rc = 1;
            continue;
        }
        if (u.stat(dest, false) != null) {
            if (o.never) continue;
            if (!o.overwrite and !au.confirmOverwrite(dest)) continue;
            _ = linux.unlink(u.zstr(dest));
        }
        if (e.isSymlink()) {
            var tgt = u.Vec(u8).init(u.alloc);
            const f = inflateEntry(z, e, MemSink{ .v = &tgt }, memEmit);
            if (f != .ok or !au.safeLinkTarget(tgt.items)) {
                u.errf("unzip: skipping symlink {s}: {s}\n", .{ rel, if (f != .ok) failMsg(f) else "unsafe target" });
                rc = 1;
                continue;
            }
            if (!u.ok(linux.symlink(u.zstr(tgt.items), u.zstr(dest)))) {
                u.errf("unzip: cannot create symlink {s}\n", .{dest});
                rc = 1;
            } else if (o.quiet == 0) u.outf("    linking: {s}  -> {s}\n", .{ rel, tgt.items });
            continue;
        }
        const out = u.File.open(dest, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, fixedMode(e)) orelse {
            u.errf("unzip: cannot create {s}\n", .{dest});
            rc = 1;
            continue;
        };
        const f = inflateEntry(z, e, FdSink{ .fd = out.fd }, fdEmit);
        out.close();
        if (f != .ok) {
            u.errf("unzip: {s}: {s}\n", .{ rel, failMsg(f) });
            if (f != .crc) _ = linux.unlink(u.zstr(dest));
            errors += 1;
            if (f == .badpass or f == .encrypted) badpw = true;
            continue;
        }
        if (!o.no_times) au.setMtime(dest, e.mtime, false);
        if (o.quiet == 0) u.outf("{s}: {s}\n", .{ if (e.method == 0) " extracting" else "  inflating", rel });
    }
    if (matched == 0 and inc.len > 0) {
        u.errf("unzip: caution: filename not matched:  {s}\n", .{inc[0]});
        return 11;
    }
    if (o.test_only) {
        if (errors == 0) {
            if (o.quiet < 2) u.outf("No errors detected in compressed data of {s}.\n", .{path});
        } else u.outf("At least one error was detected in {s}.\n", .{path});
    }
    if (badpw) return 82;
    if (errors > 0) return 2;
    return rc;
}

// ===================================================================
// zip
// ===================================================================
const Out = struct {
    name: []const u8, // raw bytes as stored
    utf8: []const u8,
    flags: u16,
    method: u16,
    dos_time: u16,
    dos_date: u16,
    crc: u32,
    csize: u64,
    usize: u64,
    offset: u64,
    ext_attr: u32,
    int_attr: u16,
    made_by: u16,
    extra: []const u8, // everything except zip64
    comment: []const u8,
    mtime: i64,
    z64: bool, // local header carries zip64 sizes
};

const CountSink = struct {
    writer: Writer,
    fd: i32,
    count: u64 = 0,
    failed: bool = false,
    fn init(fd: i32, buffer: []u8) CountSink {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .fd = fd };
    }
    fn put(self: *CountSink, data: []const u8) bool {
        if (data.len == 0) return true;
        if (!(u.File{ .fd = self.fd }).write(data)) {
            self.failed = true;
            return false;
        }
        self.count += data.len;
        return true;
    }
    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *CountSink = @alignCast(@fieldParentPtr("writer", w));
        if (!self.put(w.buffer[0..w.end])) return error.WriteFailed;
        w.end = 0;
        var used: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            if (!self.put(part)) return error.WriteFailed;
            used += part.len;
        }
        for (0..splat) |_| {
            const part = data[data.len - 1];
            if (!self.put(part)) return error.WriteFailed;
            used += part.len;
        }
        return used;
    }
};

fn localHeader(e: *const Out) []const u8 {
    var v = u.Vec(u8).init(u.alloc);
    wr32(&v, 0x04034b50);
    wr16(&v, if (e.z64) 45 else if (e.method == 0) 10 else 20);
    wr16(&v, e.flags & ~@as(u16, 8));
    wr16(&v, e.method);
    wr16(&v, e.dos_time);
    wr16(&v, e.dos_date);
    wr32(&v, e.crc);
    wr32(&v, if (e.z64) 0xffffffff else @intCast(e.csize));
    wr32(&v, if (e.z64) 0xffffffff else @intCast(e.usize));
    wr16(&v, @intCast(e.name.len));
    wr16(&v, @intCast(e.extra.len + (if (e.z64) @as(usize, 20) else 0)));
    v.pushSlice(e.name);
    if (e.z64) {
        wr16(&v, 1);
        wr16(&v, 16);
        wr64(&v, e.usize);
        wr64(&v, e.csize);
    }
    v.pushSlice(e.extra);
    return v.items;
}

fn centralRecord(v: *u.Vec(u8), e: *const Out) void {
    const big_off = e.offset >= 0xffffffff;
    const big_sz = e.z64;
    var z64extra = u.Vec(u8).init(u.alloc);
    if (big_sz or big_off) {
        wr16(&z64extra, 1);
        const len_pos = z64extra.items.len;
        wr16(&z64extra, 0);
        if (big_sz) {
            wr64(&z64extra, e.usize);
            wr64(&z64extra, e.csize);
        }
        if (big_off) wr64(&z64extra, e.offset);
        std.mem.writeInt(u16, z64extra.items[len_pos..][0..2], @intCast(z64extra.items.len - 4), .little);
    }
    wr32(v, 0x02014b50);
    wr16(v, e.made_by);
    wr16(v, if (big_sz or big_off) 45 else if (e.method == 0) 10 else 20);
    wr16(v, e.flags & ~@as(u16, 8));
    wr16(v, e.method);
    wr16(v, e.dos_time);
    wr16(v, e.dos_date);
    wr32(v, e.crc);
    wr32(v, if (big_sz) 0xffffffff else @intCast(e.csize));
    wr32(v, if (big_sz) 0xffffffff else @intCast(e.usize));
    wr16(v, @intCast(e.name.len));
    wr16(v, @intCast(e.extra.len + z64extra.items.len));
    wr16(v, @intCast(e.comment.len));
    wr16(v, 0);
    wr16(v, e.int_attr);
    wr32(v, e.ext_attr);
    wr32(v, if (big_off) 0xffffffff else @intCast(e.offset));
    v.pushSlice(e.name);
    v.pushSlice(z64extra.items);
    v.pushSlice(e.extra);
    v.pushSlice(e.comment);
}

const ZOpts = struct {
    level: usize = 6,
    recurse: bool = false,
    junk: bool = false,
    quiet: bool = false,
    store_links: bool = false,
    no_dirs: bool = false,
    update: bool = false,
    freshen: bool = false,
    move: bool = false,
    delete: bool = false,
    charset: cs.Charset = .utf8,
    pw: ?[]const u8 = null,
    aes: u8 = 0, // 0 = ZipCrypto, 1 = AES-128, 3 = AES-256 (WinZip AE-2)
    inc: u.Vec([]const u8),
    exc: u.Vec([]const u8),
};

fn zipUsage() u8 {
    u.err("Usage: zip [-rjqyXDumd0-9e] [-P PASSWORD] [--aes256|--aes128] [-x PATTERN...] [-i PATTERN...] [--charset NAME] [-@] ZIPFILE [FILE...]\n" ++
        "  -P PASSWORD / -e  encrypt (ZipCrypto; --aes256/--aes128 select WinZip AES instead)\n" ++
        "  -r recurse into directories   -j junk directory names   -0..-9 compression level\n" ++
        "  -y store symlinks as links    -D no directory entries   -u update   -f freshen\n" ++
        "  -d delete entries             -m move files into archive  -q quiet\n" ++
        "  --charset NAME  (alias -UN=NAME)  encoding of stored names: utf-8 (default),\n" ++
        "                  cp932/sjis, cp437, latin1   (non-UTF-8 names also get a Unicode Path field)\n");
    return 16;
}

fn makeExtra(utf8: []const u8, raw: []const u8, mtime: i64, with_unicode: bool) []const u8 {
    var v = u.Vec(u8).init(u.alloc);
    wr16(&v, 0x5455);
    wr16(&v, 5);
    v.push(1);
    wr32(&v, @bitCast(@as(i32, @truncate(mtime))));
    if (with_unicode) {
        wr16(&v, 0x7075);
        wr16(&v, @intCast(5 + utf8.len));
        v.push(1);
        wr32(&v, std.hash.Crc32.hash(raw));
        v.pushSlice(utf8);
    }
    return v.items;
}

fn encodeName(utf8: []const u8, charset: cs.Charset) ?struct { raw: []const u8, flags: u16, uni: bool } {
    var ascii = true;
    for (utf8) |ch| if (ch >= 0x80) {
        ascii = false;
    };
    if (ascii) return .{ .raw = utf8, .flags = 0, .uni = false };
    if (charset == .utf8 or charset == .auto) return .{ .raw = utf8, .flags = 0x800, .uni = false };
    var v = u.Vec(u8).init(u.alloc);
    if (!cs.fromUtf8(charset, utf8, &v)) return null;
    return .{ .raw = v.items, .flags = 0, .uni = true };
}

fn copyRaw(src: i32, off: u64, len: u64, out: *CountSink) bool {
    var buf: [65536]u8 = undefined;
    var pos = off;
    var left = len;
    while (left > 0) {
        const n: usize = @intCast(@min(left, buf.len));
        if (!au.preadAll(src, buf[0..n], pos)) return false;
        if (!out.put(buf[0..n])) return false;
        pos += n;
        left -= n;
    }
    return true;
}

const AddResult = struct { ok: bool, stored: bool = false, pct: i64 = 0 };

fn withAesExtra(o: *const ZOpts, base: []const u8) []const u8 {
    if (o.aes == 0) return base;
    var v = u.Vec(u8).init(u.alloc);
    v.pushSlice(base);
    wr16(&v, 0x9901);
    wr16(&v, 7);
    wr16(&v, 2); // AE-2
    v.push('A');
    v.push('E');
    v.push(o.aes);
    wr16(&v, 0); // compression method, patched once known
    return v.items;
}

/// encrypt the (already compressed) data in place: ZipCrypto adds a 12 byte header,
/// WinZip AES adds salt + verifier in front and a 10 byte authentication code behind
fn encryptEntry(o: *const ZOpts, out: *CountSink, e: *Out, data_start: u64, pw: []const u8) bool {
    const dlen = e.csize;
    var prefix: [18]u8 = undefined;
    var plen: usize = 12;
    var wz: ?ac.WzAes = null;
    if (o.aes != 0) {
        const sl = ac.WzAes.saltLen(o.aes);
        ac.randomBytes(prefix[0..sl]);
        wz = ac.WzAes.init(pw, prefix[0..sl], o.aes) orelse return false;
        @memcpy(prefix[sl .. sl + 2], &wz.?.pwv);
        plen = sl + 2;
    } else {
        ac.randomBytes(prefix[0..11]);
        prefix[11] = @truncate(e.crc >> 24);
    }
    var buf: [65536]u8 = undefined;
    // make room for the prefix
    var off = dlen;
    while (off > 0) {
        const n: usize = @intCast(@min(off, buf.len));
        off -= n;
        if (!au.preadAll(out.fd, buf[0..n], data_start + off) or !au.pwriteAll(out.fd, buf[0..n], data_start + plen + off)) return false;
    }
    if (!au.pwriteAll(out.fd, prefix[0..plen], data_start)) return false;
    if (wz) |*w| {
        var pos: u64 = data_start + plen;
        var left = dlen;
        while (left > 0) {
            const n: usize = @intCast(@min(left, buf.len));
            if (!au.preadAll(out.fd, buf[0..n], pos)) return false;
            w.encrypt(buf[0..n]);
            if (!au.pwriteAll(out.fd, buf[0..n], pos)) return false;
            pos += n;
            left -= n;
        }
        const mac = w.finalMac();
        if (!au.pwriteAll(out.fd, &mac, pos)) return false;
        e.csize = dlen + plen + 10;
        out.count = data_start + e.csize;
        // the real method goes into the AES extra field (always its last record)
        const x = @constCast(e.extra);
        std.mem.writeInt(u16, x[x.len - 2 ..][0..2], e.method, .little);
        e.method = 99;
        e.crc = 0;
    } else {
        var c = ac.ZipCrypto.init(pw);
        var pos: u64 = data_start;
        var left = dlen + plen;
        while (left > 0) {
            const n: usize = @intCast(@min(left, buf.len));
            if (!au.preadAll(out.fd, buf[0..n], pos)) return false;
            c.encrypt(buf[0..n]);
            if (!au.pwriteAll(out.fd, buf[0..n], pos)) return false;
            pos += n;
            left -= n;
        }
        e.csize = dlen + plen;
        out.count = data_start + e.csize;
    }
    _ = u.seek(out.fd, @intCast(out.count), std.posix.SEEK.SET);
    return true;
}

fn addFile(o: *const ZOpts, out: *CountSink, disk: []const u8, st: u.Stat, name: []const u8, entries: *u.Vec(Out), is_link: bool, link_target: []const u8) AddResult {
    const enc = encodeName(name, o.charset) orelse {
        u.errf("zip warning: cannot represent name in selected charset: {s}\n", .{name});
        return .{ .ok = false };
    };
    const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
    const dos = au.unixToDos(st.mtime);
    const z64 = !is_dir and !is_link and st.size >= 0xffff0000;
    var e = Out{
        .name = enc.raw,
        .utf8 = name,
        .flags = enc.flags | (if (o.pw != null and !is_dir and !is_link) @as(u16, 1) else 0),
        .method = 0,
        .dos_time = dos.time,
        .dos_date = dos.date,
        .crc = 0,
        .csize = 0,
        .usize = 0,
        .offset = out.count,
        .ext_attr = (st.mode << 16) | (if (is_dir) @as(u32, 0x10) else 0),
        .int_attr = 0,
        .made_by = (3 << 8) | 30,
        .extra = if (o.pw != null and !is_dir and !is_link) withAesExtra(o, makeExtra(name, enc.raw, st.mtime, enc.uni)) else makeExtra(name, enc.raw, st.mtime, enc.uni),
        .comment = "",
        .mtime = st.mtime,
        .z64 = z64,
    };
    const hdr_start = out.count;
    var hdr = localHeader(&e);
    if (!out.put(hdr)) return .{ .ok = false };
    if (is_dir) {
        entries.push(e);
        return .{ .ok = true, .stored = true };
    }
    if (is_link) {
        e.crc = std.hash.Crc32.hash(link_target);
        e.usize = link_target.len;
        e.csize = link_target.len;
        _ = out.put(link_target);
        hdr = localHeader(&e);
        if (!au.pwriteAll(out.fd, hdr, hdr_start)) return .{ .ok = false };
        entries.push(e);
        return .{ .ok = true, .stored = true };
    }
    const f = u.File.open(disk, .{ .ACCMODE = .RDONLY }, 0) orelse {
        u.errf("zip warning: could not open for reading: {s}\n", .{disk});
        _ = linux.ftruncate(out.fd, @intCast(hdr_start));
        _ = u.seek(out.fd, @intCast(hdr_start), std.posix.SEEK.SET);
        out.count = hdr_start;
        return .{ .ok = false };
    };
    defer f.close();
    const data_start = out.count;
    var crc = std.hash.Crc32.init();
    var total: u64 = 0;
    var buf: [32768]u8 = undefined;
    var deflated = false;
    if (o.level > 0 and st.size > 0) {
        const levels = [_]flate.Compress.Options{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
        const window = u.alloc.alloc(u8, flate.max_window_len) catch return .{ .ok = false };
        defer u.alloc.free(window);
        const eng = u.alloc.create(flate.Compress) catch return .{ .ok = false };
        defer u.alloc.destroy(eng);
        eng.* = flate.Compress.init(&out.writer, window, .raw, levels[o.level - 1]) catch return .{ .ok = false };
        while (true) {
            const rc = linux.read(f.fd, &buf, buf.len);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) return .{ .ok = false };
            if (rc == 0) break;
            crc.update(buf[0..rc]);
            total += rc;
            eng.writer.writeAll(buf[0..rc]) catch return .{ .ok = false };
        }
        eng.finish() catch return .{ .ok = false };
        out.writer.flush() catch return .{ .ok = false };
        deflated = out.count - data_start < total;
        e.crc = crc.final();
        e.usize = total;
    }
    if (deflated) {
        e.method = 8;
        e.csize = out.count - data_start;
    } else {
        // store: discard any deflate output and copy the file as is
        _ = linux.ftruncate(out.fd, @intCast(data_start));
        _ = u.seek(out.fd, @intCast(data_start), std.posix.SEEK.SET);
        out.count = data_start;
        _ = u.seek(f.fd, 0, std.posix.SEEK.SET);
        crc = std.hash.Crc32.init();
        total = 0;
        while (true) {
            const rc = linux.read(f.fd, &buf, buf.len);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) return .{ .ok = false };
            if (rc == 0) break;
            crc.update(buf[0..rc]);
            total += rc;
            if (!out.put(buf[0..rc])) return .{ .ok = false };
        }
        e.method = 0;
        e.crc = crc.final();
        e.usize = total;
        e.csize = total;
    }
    if (total >= 0xffffffff and !e.z64) {
        u.errf("zip error: {s} grew beyond 4 GiB while being read\n", .{disk});
        return .{ .ok = false };
    }
    if (o.pw) |pw| {
        if (!encryptEntry(o, out, &e, data_start, pw)) {
            u.errf("zip error: could not encrypt {s}\n", .{disk});
            return .{ .ok = false };
        }
    }
    hdr = localHeader(&e);
    if (!au.pwriteAll(out.fd, hdr, hdr_start)) return .{ .ok = false };
    entries.push(e);
    const pct: i64 = if (e.usize == 0) 0 else @max(0, @as(i64, @intCast(@divTrunc((e.usize -| e.csize) * 100, e.usize))));
    return .{ .ok = true, .stored = e.method == 0, .pct = pct };
}

const Job = struct { disk: []const u8, name: []const u8 };

fn zipName(path: []const u8, junk: bool) ?[]const u8 {
    return au.safePath(path, junk);
}

fn collect(o: *const ZOpts, path: []const u8, jobs: *u.Vec(Job), top: bool) bool {
    const st = u.stat(path, false) orelse {
        u.errf("zip warning: name not matched: {s}\n", .{path});
        return false;
    };
    const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
    const nm = zipName(path, o.junk) orelse {
        u.errf("zip warning: skipping unsafe name: {s}\n", .{path});
        return false;
    };
    const lname = if (is_dir) std.fmt.allocPrint(u.alloc, "{s}/", .{nm}) catch return false else nm;
    if (!(top and o.junk and is_dir)) {
        if (passes(o, lname)) {
            if (!(is_dir and o.no_dirs)) jobs.push(.{ .disk = path, .name = lname });
        }
    }
    if (is_dir and (o.recurse or false)) {
        var ents = u.Vec(u.DirEnt).init(u.alloc);
        if (!u.listDir(path, &ents)) return true;
        for (ents.items) |en| {
            const child = std.fmt.allocPrint(u.alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), en.name }) catch return false;
            _ = collect(o, child, jobs, false);
        }
    }
    return true;
}

fn passes(o: *const ZOpts, name: []const u8) bool {
    const bare = std.mem.trimEnd(u8, name, "/");
    if (o.inc.items.len > 0) {
        var ok = false;
        for (o.inc.items) |p| if (u.matchPat(p, bare)) {
            ok = true;
        };
        if (!ok) return false;
    }
    for (o.exc.items) |p| if (u.matchPat(p, bare) or u.matchPat(p, name)) return false;
    return true;
}

pub fn zip(args: []const []const u8) u8 {
    var o = ZOpts{ .inc = u.Vec([]const u8).init(u.alloc), .exc = u.Vec([]const u8).init(u.alloc) };
    var pos = u.Vec([]const u8).init(u.alloc);
    var from_stdin = false;
    var want_prompt = false;
    var mode_list: enum { files, exc, inc } = .files;
    var i: usize = 0;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!opts_done and std.mem.eql(u8, a, "--")) {
            opts_done = true;
            continue;
        }
        if (!opts_done and (std.mem.startsWith(u8, a, "--charset=") or std.mem.startsWith(u8, a, "-UN="))) {
            const v = a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..];
            o.charset = cs.parse(v) orelse {
                u.errf("zip error: unknown charset '{s}'\n", .{v});
                return 16;
            };
            continue;
        }
        if (!opts_done and (std.mem.eql(u8, a, "--aes256") or std.mem.eql(u8, a, "--aes128"))) {
            o.aes = if (a[5] == '2') 3 else 1;
            continue;
        }
        if (!opts_done and std.mem.eql(u8, a, "--charset")) {
            i += 1;
            if (i >= args.len) return zipUsage();
            o.charset = cs.parse(args[i]) orelse {
                u.errf("zip error: unknown charset '{s}'\n", .{args[i]});
                return 16;
            };
            continue;
        }
        if (!opts_done and a.len > 1 and a[0] == '-') {
            mode_list = .files;
            var k: usize = 1;
            while (k < a.len) : (k += 1) {
                switch (a[k]) {
                    'r' => o.recurse = true,
                    'j' => o.junk = true,
                    'q' => o.quiet = true,
                    'y' => o.store_links = true,
                    'D' => o.no_dirs = true,
                    'u' => o.update = true,
                    'f' => o.freshen = true,
                    'm' => o.move = true,
                    'd' => o.delete = true,
                    'X', 'g', 'v', 'T' => {},
                    'P' => {
                        i += 1;
                        if (i >= args.len) return zipUsage();
                        o.pw = args[i];
                    },
                    'e' => want_prompt = true,
                    '0'...'9' => o.level = a[k] - '0',
                    '@' => from_stdin = true,
                    'x' => mode_list = .exc,
                    'i' => mode_list = .inc,
                    else => {
                        u.errf("zip error: invalid option -{c}\n", .{a[k]});
                        return zipUsage();
                    },
                }
            }
            continue;
        }
        switch (mode_list) {
            .files => pos.push(a),
            .exc => o.exc.push(a),
            .inc => o.inc.push(a),
        }
    }
    if (pos.items.len == 0) return zipUsage();
    if (want_prompt and o.pw == null) {
        const p1 = ac.askPassword("Enter password: ") orelse {
            u.err("zip error: cannot read a password from the terminal (use -P)\n");
            return 16;
        };
        const p2 = ac.askPassword("Verify password: ") orelse return 16;
        if (!std.mem.eql(u8, p1, p2)) {
            u.err("zip error: passwords do not match\n");
            return 16;
        }
        o.pw = p1;
    }
    if (o.pw != null and o.pw.?.len == 0) o.pw = null;
    if (o.aes != 0 and o.pw == null) {
        u.err("zip error: --aes128/--aes256 need a password (-P or -e)\n");
        return 16;
    }
    var archive = pos.items[0];
    if (u.stat(archive, true) == null and std.mem.indexOfScalar(u8, u.basename(archive), '.') == null) {
        archive = std.fmt.allocPrint(u.alloc, "{s}.zip", .{archive}) catch return 4;
    }
    var names = u.Vec([]const u8).init(u.alloc);
    for (pos.items[1..]) |n| names.push(n);
    if (from_stdin) {
        var all = u.Vec(u8).init(u.alloc);
        var b: [4096]u8 = undefined;
        while (true) {
            const n = (u.File{ .fd = 0 }).read(&b);
            if (n == 0) break;
            all.pushSlice(b[0..n]);
        }
        var it = std.mem.tokenizeScalar(u8, all.items, '\n');
        while (it.next()) |l| names.push(l);
    }

    var existing: ?Zip = null;
    if (u.stat(archive, true) != null) {
        existing = openZip(archive, o.charset) catch {
            u.errf("zip error: Zip file structure invalid ({s})\n", .{archive});
            return 3;
        };
    }
    if (names.items.len == 0 and existing == null) {
        u.err("zip error: Nothing to do!\n");
        return 12;
    }
    if (names.items.len == 0 and !o.delete) {
        u.err("zip error: Nothing to do!\n");
        return 12;
    }

    // existing entries survive unless replaced / deleted
    var keep = u.Vec(bool).init(u.alloc);
    if (existing) |*z| for (z.entries.items) |_| keep.push(true);

    var jobs = u.Vec(Job).init(u.alloc);
    var missing = false;
    if (o.delete) {
        const z = if (existing) |*zz| zz else {
            u.err("zip error: Nothing to do!\n");
            return 12;
        };
        var hit = false;
        for (z.entries.items, 0..) |*e, idx| {
            for (names.items) |p| if (std.mem.eql(u8, p, e.name) or u.matchPat(p, e.name) or u.matchPat(p, std.mem.trimEnd(u8, e.name, "/"))) {
                if (keep.items[idx]) {
                    keep.items[idx] = false;
                    if (!o.quiet) u.outf("deleting: {s}\n", .{e.name});
                    hit = true;
                }
            };
        }
        if (!hit) {
            u.err("zip error: Nothing to do!\n");
            return 12;
        }
    } else for (names.items) |n| {
        if (!collect(&o, n, &jobs, true)) missing = true;
    }

    const tmp_path = std.fmt.allocPrint(u.alloc, "{s}.tmp{d}", .{ archive, linux.getpid() }) catch return 4;
    const ofile = u.File.open(tmp_path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o666) orelse {
        u.errf("zip error: could not create output file {s}\n", .{tmp_path});
        return 15;
    };
    var obuf: [65536]u8 = undefined;
    var out = CountSink.init(ofile.fd, &obuf);
    var final = u.Vec(Out).init(u.alloc);
    var failed = false;
    var added: usize = 0;

    // decide which existing entries are replaced by new jobs
    if (existing) |*z| {
        for (jobs.items, 0..) |j, ji| {
            _ = ji;
            for (z.entries.items, 0..) |*e, idx| {
                if (!std.mem.eql(u8, e.name, j.name)) continue;
                keep.items[idx] = false;
            }
        }
        // -u / -f: keep the old entry unless the file on disk is newer
        if (o.update or o.freshen) {
            var njobs = u.Vec(Job).init(u.alloc);
            for (jobs.items) |j| {
                var old: ?*const Entry = null;
                for (z.entries.items) |*e| if (std.mem.eql(u8, e.name, j.name)) {
                    old = e;
                };
                const st = u.stat(j.disk, false);
                if (old) |oe| {
                    if (st != null and st.?.mtime > oe.mtime + (if (findExtra(oe.extra, 0x5455) != null) @as(i64, 0) else 1)) njobs.push(j) else for (z.entries.items, 0..) |*e, idx| if (e == oe) {
                        keep.items[idx] = true;
                    };
                } else if (!o.freshen) njobs.push(j);
            }
            jobs = njobs;
        }
        for (z.entries.items, 0..) |*e, idx| {
            if (!keep.items[idx]) continue;
            const start = dataStart(z, e) orelse {
                u.errf("zip error: bad local header for {s}\n", .{e.name});
                failed = true;
                break;
            };
            // drop the zip64 field (regenerated as needed) from the preserved extra data
            var ex = u.Vec(u8).init(u.alloc);
            var q: usize = 0;
            while (q + 4 <= e.extra.len) {
                const id = rd16(e.extra, q);
                const sz = rd16(e.extra, q + 2);
                if (q + 4 + sz > e.extra.len) break;
                if (id != 1) ex.pushSlice(e.extra[q .. q + 4 + sz]);
                q += 4 + sz;
            }
            const oe = Out{ .name = e.raw_name, .utf8 = e.name, .flags = e.flags, .method = e.method, .dos_time = e.dos_time, .dos_date = e.dos_date, .crc = e.crc, .csize = e.csize, .usize = e.usize, .offset = out.count, .ext_attr = e.ext_attr, .int_attr = e.int_attr, .made_by = e.made_by, .extra = ex.items, .comment = e.comment, .mtime = e.mtime, .z64 = e.usize >= 0xffffffff or e.csize >= 0xffffffff };
            if (!out.put(localHeader(&oe)) or !copyRaw(z.fd, start, e.csize, &out)) {
                failed = true;
                break;
            }
            final.push(oe);
        }
    }

    var moved = u.Vec([]const u8).init(u.alloc);
    if (!failed) for (jobs.items) |j| {
        const st = u.stat(j.disk, false) orelse continue;
        const is_link = st.mode & linux.S.IFMT == linux.S.IFLNK;
        var target: []const u8 = "";
        var use = st;
        var link = false;
        if (is_link) {
            if (o.store_links) {
                var lb: [4096]u8 = undefined;
                const n = linux.readlink(u.zstr(j.disk), &lb, lb.len);
                if (u.ok(n)) {
                    target = u.alloc.dupe(u8, lb[0..n]) catch "";
                    link = true;
                }
            } else use = u.stat(j.disk, true) orelse continue;
        }
        const fmt_ok = use.mode & linux.S.IFMT == linux.S.IFDIR or use.mode & linux.S.IFMT == linux.S.IFREG or link;
        if (!fmt_ok) {
            u.errf("zip warning: skipping special file: {s}\n", .{j.disk});
            continue;
        }
        const r = addFile(&o, &out, j.disk, use, j.name, &final, link, target);
        if (!r.ok) {
            if (out.failed) {
                failed = true;
                break;
            }
            missing = true;
            continue;
        }
        added += 1;
        if (!o.quiet) {
            if (r.stored) u.outf("  adding: {s} (stored {d}%)\n", .{ j.name, r.pct }) else u.outf("  adding: {s} (deflated {d}%)\n", .{ j.name, r.pct });
        }
        if (o.move) moved.push(j.disk);
    };

    if (failed or out.failed) {
        ofile.close();
        _ = linux.unlink(u.zstr(tmp_path));
        u.err("zip error: output file write failure\n");
        return 14;
    }
    if (final.items.len == 0 and added == 0 and !o.delete) {
        ofile.close();
        _ = linux.unlink(u.zstr(tmp_path));
        u.err("zip error: Nothing to do!\n");
        return 12;
    }
    // central directory
    const cd_off = out.count;
    var cd = u.Vec(u8).init(u.alloc);
    for (final.items) |*e| centralRecord(&cd, e);
    const cd_size = cd.items.len;
    if (!out.put(cd.items)) {
        ofile.close();
        _ = linux.unlink(u.zstr(tmp_path));
        return 14;
    }
    const n_ent = final.items.len;
    var tail = u.Vec(u8).init(u.alloc);
    const need64 = n_ent >= 0xffff or cd_off >= 0xffffffff or cd_size >= 0xffffffff;
    if (need64) {
        const rec_off = out.count + tail.items.len;
        wr32(&tail, 0x06064b50);
        wr64(&tail, 44);
        wr16(&tail, (3 << 8) | 45);
        wr16(&tail, 45);
        wr32(&tail, 0);
        wr32(&tail, 0);
        wr64(&tail, n_ent);
        wr64(&tail, n_ent);
        wr64(&tail, cd_size);
        wr64(&tail, cd_off);
        wr32(&tail, 0x07064b50);
        wr32(&tail, 0);
        wr64(&tail, rec_off);
        wr32(&tail, 1);
    }
    const zcomment: []const u8 = if (existing) |z| z.comment else "";
    wr32(&tail, 0x06054b50);
    wr16(&tail, 0);
    wr16(&tail, 0);
    wr16(&tail, if (need64) 0xffff else @intCast(n_ent));
    wr16(&tail, if (need64) 0xffff else @intCast(n_ent));
    wr32(&tail, if (need64) 0xffffffff else @intCast(cd_size));
    wr32(&tail, if (need64) 0xffffffff else @intCast(cd_off));
    wr16(&tail, @intCast(zcomment.len));
    tail.pushSlice(zcomment);
    if (!out.put(tail.items)) {
        ofile.close();
        _ = linux.unlink(u.zstr(tmp_path));
        return 14;
    }
    ofile.close();
    if (existing) |z| {
        // keep the permissions of the archive being updated
        if (u.stat(archive, true)) |st| _ = linux.chmod(u.zstr(tmp_path), st.mode & 0o7777);
        _ = linux.close(z.fd);
    }
    if (!u.ok(linux.rename(u.zstr(tmp_path), u.zstr(archive)))) {
        _ = linux.unlink(u.zstr(tmp_path));
        u.errf("zip error: could not replace {s}\n", .{archive});
        return 15;
    }
    if (o.move) {
        var idx = moved.items.len;
        while (idx > 0) {
            idx -= 1;
            const st = u.stat(moved.items[idx], false) orelse continue;
            if (st.mode & linux.S.IFMT == linux.S.IFDIR) _ = linux.rmdir(u.zstr(moved.items[idx])) else _ = linux.unlink(u.zstr(moved.items[idx]));
        }
    }
    if (missing and added == 0 and !o.delete) return 12;
    return 0;
}
