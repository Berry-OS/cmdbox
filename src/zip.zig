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
const Crc32 = @import("crc32.zig").Crc32;
const au = @import("arcutil.zig");
const cs = @import("charset.zig");
const linux = std.os.linux;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const Deflate = @import("deflate.zig").Deflate;
const Inflate = @import("inflate.zig").Inflate;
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
        if (up.len > 5 and up[0] == 1 and rd32(up, 1) == Crc32.hash(raw) and cs.validUtf8(up[5..])) {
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
            const vp = u.allocPrint(u.alloc, "{s}.z{d:0>2}", .{ stem, di + 1 }) catch return error.Corrupt;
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
    const msg = u.bufPrint(&pb, "[{s}] password: ", .{entry_name}) catch "password: ";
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
    var crc = Crc32.init();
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
        const engine = u.alloc.create(Inflate) catch return .corrupt;
        defer u.alloc.destroy(engine);
        engine.init(&src.reader);
        while (engine.next() catch return .corrupt) |bytes| {
            crc.update(bytes);
            if (!emit(ctx, bytes)) return .write;
            total += bytes.len;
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
    update: bool = false,
    freshen: bool = false,
    junk: bool = false,
    no_times: bool = false,
    names_only: bool = false,
    text: u8 = 0, // -a: line ends of text files, -aa: of all files
    lower: u8 = 0,
    comment: bool = false,
    with_names: bool = false,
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

fn lowered(list: []const []const u8) []const []const u8 {
    var out = u.Vec([]const u8).init(u.alloc);
    for (list) |x| out.push(std.ascii.allocLowerString(u.alloc, x) catch x);
    return out.items;
}
/// Unpack into a file; with -a as text of this system.
fn unpackTo(z: *Zip, e: *Entry, o: *const UOpts, fd: i32) Fail {
    if (o.text == 0 or o.text == 1 and e.int_attr & 1 == 0) return inflateEntry(z, e, FdSink{ .fd = fd }, fdEmit);
    const m = linux.memfd_create("unzip", 0);
    if (!u.ok(m)) return .write;
    const whole = u.File{ .fd = @intCast(m) };
    defer whole.close();
    const f = inflateEntry(z, e, FdSink{ .fd = whole.fd }, fdEmit);
    if (f != .ok) return f;
    _ = u.seek(whole.fd, 0, std.posix.SEEK.SET);
    const t = converted(whole, false) orelse return .write;
    defer t.close();
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = t.read(&buf);
        if (n == 0) return .ok;
        if (!(u.File{ .fd = fd }).write(buf[0..n])) return .write;
    }
}
var any_case = false; // unzip -C
fn selected(name_in: []const u8, inc_in: []const []const u8, exc_in: []const []const u8) bool {
    var name = name_in;
    var inc = inc_in;
    var exc = exc_in;
    if (any_case) {
        name = std.ascii.allocLowerString(u.alloc, name) catch return false;
        inc = lowered(inc);
        exc = lowered(exc);
    }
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

const version_text = "UnZip 6.00 compatible (cmdbox unzip): Zip64, split archives, ZipCrypto and AES, methods store, deflate, bzip2, LZMA and zstd\n";

/// zipinfo: one line for each entry, in the short (-s), medium (-m) or long (-l) form of Info-ZIP.
pub fn zipinfo(args: []const []const u8) u8 {
    var form: u8 = 's';
    var head: ?bool = null;
    var tail: ?bool = null;
    var decimal = false;
    var comment = false;
    var in_exc = false;
    var file: ?[]const u8 = null;
    var inc = u.Vec([]const u8).init(u.alloc);
    var exc = u.Vec([]const u8).init(u.alloc);
    for (args) |a| {
        if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                '1', '2', 's', 'm', 'l' => form = ch,
                'v' => form = 'l',
                'h' => head = true,
                't' => tail = true,
                'T' => decimal = true,
                'z' => comment = true,
                'x' => in_exc = true,
                'C', 'M', 'q', 'U' => {},
                else => {
                    u.err("Usage: zipinfo [-12smlvhtTz] FILE[.zip] [PATTERN...] [-x PATTERN...]\n");
                    return 10;
                },
            };
        } else if (file == null) file = a else if (in_exc) exc.push(a) else inc.push(a);
    }
    const name = file orelse {
        u.err("Usage: zipinfo [-12smlvhtTz] FILE[.zip] [PATTERN...] [-x PATTERN...]\n");
        return 10;
    };
    const path = if (u.stat(name, true) != null) name else u.allocPrint(u.alloc, "{s}.zip", .{name}) catch return 4;
    const z = openZip(path, (UOpts{}).charset) catch {
        u.errf("zipinfo:  cannot find or open {s}, {s}.zip.\n", .{ name, name });
        return 9;
    };
    // the head and the tail alone if they are asked for, no head and tail around chosen entries
    const only = (head != null or tail != null) and form == 's';
    const frame = inc.items.len == 0 and !only and form != '1' and form != '2';
    if (head orelse frame) u.outf("Archive:  {s}\nZip file size: {d} bytes, number of entries: {d}\n", .{ path, z.size, z.entries.items.len });
    if (comment and z.comment.len > 0) u.outf("{s}\n", .{z.comment});
    var n: usize = 0;
    var plain: u64 = 0;
    var stored: u64 = 0;
    for (z.entries.items) |*e| {
        if (!selected(e.name, inc.items, exc.items)) continue;
        n += 1;
        plain += e.usize;
        stored += e.csize;
        if (only) continue;
        if (form == '1' or form == '2') {
            u.outf("{s}\n", .{e.name});
            continue;
        }
        var perm = "?---------".*;
        const mode = e.unixMode();
        if (mode != 0) {
            perm[0] = switch (mode & linux.S.IFMT) {
                linux.S.IFDIR => 'd',
                linux.S.IFLNK => 'l',
                linux.S.IFREG => '-',
                else => '?',
            };
            for (perm[1..], 0..) |*ch, i| if (mode >> @intCast(8 - i) & 1 != 0) {
                ch.* = "rwx"[i % 3];
            };
        } else {
            perm = "-rw----   ".*;
            if (e.is_dir) perm[0] = 'd';
            if (e.ext_attr & 1 != 0) perm[2] = '-';
            if (e.ext_attr & 0x20 != 0) perm[4] = 'a';
        }
        const os = switch (e.made_by >> 8) {
            0 => "fat",
            3 => "unx",
            10 => "ntf",
            19 => "osx",
            else => "???",
        };
        const text: u8 = if (e.int_attr & 1 != 0) 't' else 'b';
        const more: u8 = if (e.flags & 8 != 0) (if (e.extra.len > 0) 'X' else 'l') else if (e.extra.len > 0) 'x' else '-';
        var method: [4]u8 = switch (e.method) {
            0 => "stor".*,
            8 => "defN".*,
            9 => "d64N".*,
            12 => "bzp2".*,
            14 => "lzma".*,
            else => "u000".*,
        };
        if (e.method == 8) method[3] = "NXFS"[e.flags >> 1 & 3];
        if (method[0] == 'u') _ = u.bufPrint(method[1..], "{d:0>3}", .{@min(e.method, 999)}) catch {};
        u.outf("{s}  {d}.{d} {s} {d:>8} {c}{c}", .{ perm, (e.made_by & 0xff) / 10, (e.made_by & 0xff) % 10, os, e.usize, if (e.flags & 1 != 0) std.ascii.toUpper(text) else text, more });
        const saved: f64 = if (e.usize == 0) 0 else 100 - @as(f64, @floatFromInt(e.csize)) * 100 / @as(f64, @floatFromInt(e.usize));
        if (form == 'm') u.outf(" {d:>2.0}%", .{saved});
        if (form == 'l') u.outf(" {d:>8}", .{e.csize});
        const y = 1980 + (e.dos_date >> 9);
        const mon: usize = @min(@max(e.dos_date >> 5 & 15, 1), 12);
        const day = e.dos_date & 31;
        const t = .{ e.dos_time >> 11, e.dos_time >> 5 & 63, (e.dos_time & 31) * 2 };
        if (decimal) u.outf(" {s} {d}{d:0>2}{d:0>2}.{d:0>2}{d:0>2}{d:0>2} {s}\n", .{ method, y, mon, day } ++ t ++ .{e.name}) else u.outf(" {s} {d:0>2}-{s}-{d:0>2} {d:0>2}:{d:0>2} {s}\n", .{ method, y % 100, "JanFebMarAprMayJunJulAugSepOctNovDec"[(mon - 1) * 3 ..][0..3], day, t[0], t[1], e.name });
    }
    if (n == 0 and inc.items.len > 0) {
        u.errf("caution: filename not matched:  {s}\n", .{inc.items[0]});
        return 11;
    }
    if (tail orelse frame) {
        const saved: f64 = if (plain == 0) 0 else 100 - @as(f64, @floatFromInt(stored)) * 100 / @as(f64, @floatFromInt(plain));
        u.outf("{d} file{s}, {d} bytes uncompressed, {d} bytes compressed:  {d:.1}%\n", .{ n, if (n == 1) "" else "s", plain, stored, saved });
    }
    return 0;
}

/// funzip: the first entry of an archive, or a gzip file, to the standard output.
pub fn funzip(args: []const []const u8) u8 {
    var path: ?[]const u8 = null;
    for (args) |a| if (a.len > 1 and a[0] == '-') {
        password = a[1..];
        password_given = true;
    } else {
        path = a;
    };
    var fd: i32 = 0;
    if (path) |p| fd = (u.File.open(p, .{ .ACCMODE = .RDONLY }, 0) orelse {
        u.errf("funzip error: cannot open input file {s}\n", .{p});
        return 2;
    }).fd;
    // openZip needs a file it can seek in
    const m = linux.memfd_create("funzip", 0);
    if (!u.ok(m)) return 4;
    const copy = u.File{ .fd = @intCast(m) };
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = (u.File{ .fd = fd }).read(&buf);
        if (n == 0) break;
        if (!copy.write(buf[0..n])) return 4;
    }
    const name = u.allocPrint(u.alloc, "/proc/self/fd/{d}", .{copy.fd}) catch return 4;
    var magic: [2]u8 = undefined;
    if (au.preadAll(copy.fd, &magic, 0) and magic[0] == 0x1f and magic[1] == 0x8b) return @import("gzip.zig").gzip(&.{ "-dcf", name });
    const z = openZip(name, (UOpts{}).charset) catch {
        u.err("funzip error: input not a zip or gzip file\n");
        return 3;
    };
    if (z.entries.items.len == 0) return 3;
    const f = inflateEntry(&z, &z.entries.items[0], FdSink{ .fd = 1 }, fdEmit);
    if (f != .ok) {
        u.errf("funzip error: {s}\n", .{failMsg(f)});
        return 2;
    }
    if (z.entries.items.len > 1) u.err("funzip warning: zipfile has more than one entry--rest ignored\n");
    return 0;
}

pub fn unzip(args: []const []const u8) u8 {
    if (args.len == 1 and (std.mem.eql(u8, args[0], "-v") or std.mem.eql(u8, args[0], "--version"))) {
        u.out(version_text);
        return 0;
    }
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
                    'p' => o.pipe = true,
                    'c' => {
                        o.pipe = true;
                        o.with_names = true;
                    },
                    'a' => o.text += 1,
                    'L' => o.lower += 1,
                    'C' => any_case = true,
                    'z' => o.comment = true,
                    'q' => o.quiet += 1,
                    'o' => o.overwrite = true,
                    'n' => o.never = true,
                    'j' => o.junk = true,
                    'D' => o.no_times = true,
                    'u' => o.update = true,
                    'f' => o.freshen = true,
                    'b' => o.text = 0,
                    'U', 'X', 'K', 'M', 'S', 'V', 'T', 'W' => {},
                    'Z' => {
                        if (k + 1 < a.len and a[k + 1] == '1') {
                            o.names_only = true;
                            k += 1;
                        } else {
                            // the rest is for zipinfo
                            var left = u.Vec([]const u8).init(u.alloc);
                            if (k + 1 < a.len) left.push(u.allocPrint(u.alloc, "-{s}", .{a[k + 1 ..]}) catch return 4);
                            left.pushSlice(args[i + 1 ..]);
                            return zipinfo(left.items);
                        }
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
        const alt = u.allocPrint(u.alloc, "{s}.zip", .{zf}) catch return 4;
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
    if (o.comment) {
        if (o.quiet == 0) u.outf("Archive:  {s}\n", .{path});
        if (z.comment.len > 0) u.outf("{s}\n", .{z.comment});
        return 0;
    }
    if (o.list or o.verbose) return listZip(&z, path, &o, inc.items, exc.items);
    return extractZip(&z, path, &o, inc.items, exc.items);
}

fn listZip(z: *Zip, path: []const u8, o: *const UOpts, inc: []const []const u8, exc: []const []const u8) u8 {
    if (o.quiet < 2) u.outf("Archive:  {s}\n", .{path});
    if (o.quiet == 0 and z.comment.len > 0) u.outf("{s}\n", .{z.comment});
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
    if (o.quiet == 0 and (!o.pipe or o.with_names)) {
        u.outf("Archive:  {s}\n", .{path});
        if (z.comment.len > 0) u.outf("{s}\n", .{z.comment});
    }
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
            if (o.with_names and o.quiet == 0) u.outf("{s}: {s: <22}  \n", .{ if (e.method == 0) " extracting" else "  inflating", e.name });
            u.flush();
            const f = unpackTo(z, e, o, 1);
            if (o.with_names and o.quiet == 0) u.out("\n");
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
        if (o.lower > 1 or o.lower == 1 and e.made_by >> 8 == 0) raw = std.ascii.allocLowerString(u.alloc, raw) catch raw;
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
            // -u, -f: only what is newer in the archive (its times count two seconds)
            if ((o.update or o.freshen) and u.stat(dest, true).?.mtime + 1 >= e.mtime) continue;
            if (!o.overwrite and !au.confirmOverwrite(dest)) continue;
            _ = linux.unlink(u.zstr(dest));
        } else if (o.freshen) continue;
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
        const f = unpackTo(z, e, o, out.fd);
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
    no_extra: bool = false,
    freshen: bool = false,
    move: bool = false,
    delete: bool = false,
    charset: cs.Charset = .utf8,
    pw: ?[]const u8 = null,
    aes: u8 = 0, // 0 = ZipCrypto, 1 = AES-128, 3 = AES-256 (WinZip AE-2)
    patterns: bool = false, // -R
    lines: enum { as_is, to_crlf, from_crlf } = .as_is,
    stored: ?[]const u8 = null, // -n: suffixes of what is not compressed
    since: ?i64 = null,
    before: ?i64 = null,
    sync: bool = false,
    test_it: bool = false,
    latest: bool = false,
    ask_comment: bool = false,
    ask_comments: bool = false,
    only_list: bool = false,
    fix: u8 = 0,
    adjust: bool = false,
    junk_prefix: bool = false,
    verbose: bool = false,
    say: i32 = 1,
    to: ?[]const u8 = null,
    inc: u.Vec([]const u8),
    exc: u.Vec([]const u8),
};

fn zipUsage() u8 {
    u.err(u.helpText("zip"));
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
        wr32(&v, Crc32.hash(raw));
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

const AddResult = struct { ok: bool, stored: bool = false, pct: i64 = 0, in: u64 = 0, out: u64 = 0 };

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
        .extra = if (o.pw != null and !is_dir and !is_link) withAesExtra(o, makeExtra(name, enc.raw, st.mtime, enc.uni)) else if (o.no_extra and !enc.uni) "" else makeExtra(name, enc.raw, st.mtime, enc.uni),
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
        e.crc = Crc32.hash(link_target);
        e.usize = link_target.len;
        e.csize = link_target.len;
        _ = out.put(link_target);
        hdr = localHeader(&e);
        if (!au.pwriteAll(out.fd, hdr, hdr_start)) return .{ .ok = false };
        entries.push(e);
        return .{ .ok = true, .stored = true };
    }
    var f = u.File.open(disk, .{ .ACCMODE = .RDONLY }, 0) orelse {
        u.errf("zip warning: could not open for reading: {s}\n", .{disk});
        _ = linux.ftruncate(out.fd, @intCast(hdr_start));
        _ = u.seek(out.fd, @intCast(hdr_start), std.posix.SEEK.SET);
        out.count = hdr_start;
        return .{ .ok = false };
    };
    defer f.close();
    const data_start = out.count;
    {
        // text or not, as zipinfo shows it: no control characters but white space
        var first: [4096]u8 = undefined;
        const n = linux.pread(f.fd, &first, first.len, 0);
        if (u.ok(n) and n > 0) {
            const odd = for (first[0..n]) |ch| {
                if (ch < 7 or ch > 13 and ch < 32 and ch != 26 and ch != 27) break true;
            } else false;
            if (!odd) e.int_attr = 1;
        }
    }
    if (o.lines != .as_is and e.int_attr == 1) if (converted(f, o.lines == .to_crlf)) |t| {
        f.close();
        f = t;
    };
    if (o.level == 0) e.int_attr = 0;
    const as_is = if (o.stored) |list| suffix: {
        var it = std.mem.tokenizeAny(u8, list, ":,");
        while (it.next()) |x| if (std.ascii.endsWithIgnoreCase(name, x)) break :suffix true;
        break :suffix false;
    } else false;
    var crc = Crc32.init();
    var total: u64 = 0;
    var buf: [32768]u8 = undefined;
    var deflated = false;
    if (o.level > 0 and st.size > 0 and !as_is) {
        const eng = u.alloc.create(Deflate) catch return .{ .ok = false };
        defer u.alloc.destroy(eng);
        eng.init(&out.writer, o.level);
        while (true) {
            const rc = linux.read(f.fd, &buf, buf.len);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) return .{ .ok = false };
            if (rc == 0) break;
            crc.update(buf[0..rc]);
            total += rc;
            eng.write(buf[0..rc]) catch return .{ .ok = false };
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
        crc = Crc32.init();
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
    const pct: i64 = if (e.usize == 0) 0 else @max(0, @as(i64, @intCast(@divTrunc((e.usize -| e.csize) * 200 + e.usize, e.usize * 2))));
    return .{ .ok = true, .stored = e.method == 0, .pct = pct, .in = e.usize, .out = e.csize };
}

const Job = struct { disk: []const u8, name: []const u8, st: ?u.Stat = null };

/// The standard input as a file with a name of its own.
fn stdinJob() ?Job {
    const m = linux.memfd_create("zip", 0);
    if (!u.ok(m)) return null;
    const f = u.File{ .fd = @intCast(m) };
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = (u.File{ .fd = 0 }).read(&buf);
        if (n == 0) break;
        if (!f.write(buf[0..n])) return null;
    }
    var st = u.statFd(f.fd) orelse return null;
    const from = u.statFd(0);
    st.mode = linux.S.IFREG | if (from) |x| x.mode & 0o777 else 0o600;
    st.mtime = if (from) |x| (if (x.mode & linux.S.IFMT == linux.S.IFREG) x.mtime else u.nowSecs()) else u.nowSecs();
    return .{ .disk = u.allocPrint(u.alloc, "/proc/self/fd/{d}", .{f.fd}) catch return null, .name = "-", .st = st };
}
/// -l and -ll: the text with other line ends, in a file of its own.
fn converted(f: u.File, to_crlf: bool) ?u.File {
    const m = linux.memfd_create("zip-text", 0);
    if (!u.ok(m)) return null;
    const out = u.File{ .fd = @intCast(m) };
    var buf: [32768]u8 = undefined;
    var t = u.Vec(u8).init(u.alloc);
    defer t.deinit();
    var held = false; // a carriage return that may belong to a line end
    while (true) {
        const n = f.read(&buf);
        t.items.len = 0;
        for (buf[0..n]) |ch| {
            if (to_crlf) {
                if (ch == '\n') t.push('\r');
            } else {
                if (held and ch != '\n') t.push('\r');
                held = ch == '\r';
                if (held) continue;
            }
            t.push(ch);
        }
        if (n == 0 and held) t.push('\r');
        if (!out.write(t.items)) return null;
        if (n == 0) break;
    }
    _ = u.seek(out.fd, 0, std.posix.SEEK.SET);
    return out;
}
/// mmddyyyy or yyyy-mm-dd
fn optionDate(t: []const u8) ?i64 {
    var y: []const u8 = undefined;
    var m: []const u8 = undefined;
    var d: []const u8 = undefined;
    if (t.len == 10 and t[4] == '-' and t[7] == '-') {
        y = t[0..4];
        m = t[5..7];
        d = t[8..10];
    } else if (t.len == 8) {
        m = t[0..2];
        d = t[2..4];
        y = t[4..8];
    } else return null;
    const yy = std.fmt.parseInt(u16, y, 10) catch return null;
    const mm = std.fmt.parseInt(u16, m, 10) catch return null;
    const dd = std.fmt.parseInt(u16, d, 10) catch return null;
    if (yy < 1980 or yy > 2107 or mm < 1 or mm > 12 or dd < 1 or dd > 31) return null;
    return au.dosToUnix((yy - 1980) << 9 | mm << 5 | dd, 0);
}
const long_names = [_][2][]const u8{
    .{ "recurse-paths", "r" },    .{ "recurse-patterns", "R" }, .{ "junk-paths", "j" },     .{ "quiet", "q" },
    .{ "symlinks", "y" },         .{ "no-dir-entries", "D" },   .{ "update", "u" },         .{ "freshen", "f" },
    .{ "move", "m" },             .{ "delete", "d" },           .{ "strip-extra", "X" },    .{ "grow", "g" },
    .{ "verbose", "v" },          .{ "test", "T" },             .{ "password", "P" },       .{ "encrypt", "e" },
    .{ "names-stdin", "@" },      .{ "exclude", "x" },          .{ "include", "i" },        .{ "to-crlf", "l" },
    .{ "from-crlf", "ll" },       .{ "suffixes", "n" },         .{ "temp-path", "b" },      .{ "latest-time", "o" },
    .{ "from-date", "t" },        .{ "before-date", "tt" },     .{ "archive-comment", "z" }, .{ "filesync", "FS" },
    .{ "output-file", "O" },      .{ "out", "O" },              .{ "show-files", "sf" },    .{ "fix", "F" },
    .{ "fixfix", "FF" },          .{ "adjust-sfx", "A" },       .{ "junk-sfx", "J" },       .{ "entry-comments", "c" },
    .{ "compression-method", "Z" }, .{ "store", "0" },          .{ "compress-1", "1" },     .{ "compress-9", "9" },
};
/// The arguments with the long names replaced by the letters, and @FILE after -x and -i by its lines.
fn plainArgs(args: []const []const u8) ?[]const []const u8 {
    var out = u.Vec([]const u8).init(u.alloc);
    var lists = false;
    next: for (args, 0..) |a, at| {
        if (std.mem.eql(u8, a, "--")) {
            out.pushSlice(args[at..]);
            break;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=') orelse a.len;
            for (long_names) |l| if (std.mem.eql(u8, l[0], a[2..eq])) {
                out.push(u.allocPrint(u.alloc, "-{s}", .{l[1]}) catch return null);
                if (eq < a.len) out.push(a[eq + 1 ..]);
                lists = l[1][0] == 'x' or l[1][0] == 'i';
                continue :next;
            };
            out.push(a);
            continue;
        }
        if (a.len > 1 and a[0] == '-') lists = std.mem.indexOfAny(u8, a[1..], "xi") != null;
        if (lists and std.mem.eql(u8, a, "@")) { // the end of the list
            out.pushSlice(&.{ "-b", "" });
            lists = false;
            continue;
        }
        const file: ?[]const u8 = if (lists and a.len > 1 and a[0] == '@') a[1..] else if (a.len > 3 and (std.mem.startsWith(u8, a, "-x@") or std.mem.startsWith(u8, a, "-i@"))) a[3..] else null;
        if (file) |name| {
            if (a[0] == '-') out.push(a[0..2]);
            const text = @import("input.zig").read(name, true) orelse {
                u.errf("\nzip error: File not found or no read permission ({s})\n", .{name});
                return null;
            };
            var it = std.mem.tokenizeAny(u8, text, "\r\n");
            while (it.next()) |l| out.push(l);
        } else if (lists and a.len > 2 and (std.mem.startsWith(u8, a, "-x") or std.mem.startsWith(u8, a, "-i")) and a[2] != 'q') {
            out.push(a[0..2]);
            out.push(a[2..]);
        } else out.push(a);
    }
    return out.items;
}
/// -FF: the entries of a damaged archive, from their local headers.
fn salvage(path: []const u8, charset: cs.Charset) ?Zip {
    const f = u.File.open(path, .{ .ACCMODE = .RDONLY }, 0) orelse return null;
    var z = Zip{ .fd = f.fd, .size = f.size(), .vols = u.Vec(Vol).init(u.alloc), .entries = u.Vec(Entry).init(u.alloc) };
    z.vols.push(.{ .fd = f.fd, .size = z.size, .start = 0 });
    var text = @import("bulk.zig").Text.open(f.fd, 0);
    var at: u64 = 0;
    scan: while (at + 30 <= z.size) {
        const part = text.get(at, 30);
        if (part.len < 30) break;
        if (rd32(part, 0) != 0x04034b50) {
            const p = std.mem.indexOfScalarPos(u8, part, 1, 'P') orelse part.len;
            at += @max(1, @min(p, part.len));
            continue;
        }
        const nl = rd16(part, 26);
        const xl = rd16(part, 28);
        const whole = text.slice(at, @intCast(@min(z.size - at, 30 + @as(u64, nl) + xl)));
        if (whole.len < 30 + @as(usize, nl) + xl) break;
        const h = u.alloc.dupe(u8, whole) catch return null;
        var e = Entry{ .raw_name = h[30..][0..nl], .name = "", .extra = h[30 + @as(usize, nl) ..], .comment = "", .made_by = 3 << 8 | 30, .flags = rd16(h, 6), .method = rd16(h, 8), .dos_time = rd16(h, 10), .dos_date = rd16(h, 12), .crc = rd32(h, 14), .csize = rd32(h, 18), .usize = rd32(h, 22), .lho = at, .int_attr = 0, .ext_attr = 0, .mtime = 0, .is_dir = false };
        const data = at + h.len;
        if (findExtra(e.extra, 1)) |x| if (x.len >= 16 and e.csize == 0xffffffff) {
            e.usize = rd64(x, 0);
            e.csize = rd64(x, 8);
        };
        var after = data;
        if (e.flags & 8 != 0 and e.csize == 0) {
            // the sizes follow the data
            var q = data;
            while (q + 16 <= z.size) {
                const d = text.get(q, 16);
                if (d.len < 16) break;
                if (rd32(d, 0) == 0x08074b50 and rd32(d, 8) == q - data) {
                    e.crc = rd32(d, 4);
                    e.csize = rd32(d, 8);
                    e.usize = rd32(d, 12);
                    break;
                }
                q += @max(1, @min(std.mem.indexOfScalarPos(u8, d, 1, 'P') orelse d.len, d.len));
            } else break :scan;
            after = q + 16;
            e.flags &= ~@as(u16, 8);
        }
        if (data + e.csize > z.size) {
            at += 4;
            continue;
        }
        if (after == data) after = data + e.csize;
        e.name = decodeName(e.raw_name, e.flags, e.extra, charset);
        e.is_dir = std.mem.endsWith(u8, e.name, "/");
        e.ext_attr = if (e.is_dir) @as(u32, linux.S.IFDIR | 0o755) << 16 | 0x10 else @as(u32, linux.S.IFREG | 0o644) << 16;
        e.mtime = au.dosToUnix(e.dos_date, e.dos_time);
        z.entries.push(e);
        at = after;
    }
    return z;
}

fn zipName(path: []const u8, junk: bool) ?[]const u8 {
    return au.safePath(path, junk);
}

var above = u.Vec(u.Stat).init(u.alloc);
fn collect(o: *const ZOpts, path: []const u8, jobs: *u.Vec(Job), top: bool) bool {
    const link = u.stat(path, false);
    // a link to a directory is followed too, unless -y; one that leads back up is left out
    const st = (if (o.store_links) link else u.stat(path, true) orelse link) orelse {
        if (!o.quiet) note(o.say, "\tzip warning: name not matched: {s}\n", .{path});
        return false;
    };
    const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
    if (is_dir) for (above.items) |x| if (x.dev == st.dev and x.ino == st.ino) {
        note(o.say, "\tzip warning: {s} leads back to a directory above it, not followed\n", .{path});
        return true;
    };
    const nm = zipName(path, o.junk) orelse {
        u.errf("zip warning: skipping unsafe name: {s}\n", .{path});
        return false;
    };
    const lname = if (is_dir) u.allocPrint(u.alloc, "{s}/", .{nm}) catch return false else nm;
    if (!(top and o.junk and is_dir)) {
        if (passes(o, lname)) {
            if (!(is_dir and o.no_dirs)) jobs.push(.{ .disk = path, .name = lname });
        }
    }
    if (is_dir and (o.recurse or false)) {
        above.push(st);
        defer above.items.len -= 1;
        var ents = u.Vec(u.DirEnt).init(u.alloc);
        if (!u.listDir(path, &ents)) return true;
        for (ents.items) |en| {
            const child = u.allocPrint(u.alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), en.name }) catch return false;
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
    if (args.len == 1 and (std.mem.eql(u8, args[0], "-v") or std.mem.eql(u8, args[0], "--version"))) {
        u.out("This is Zip 3.0 compatible (cmdbox zip): Zip64, Unicode names, ZipCrypto and AES, methods store and deflate\n");
        return 0;
    }
    return if (plainArgs(args)) |a| zipMain(a) else 18;
}
fn note(fd: i32, comptime fmt: []const u8, args: anytype) void {
    if (fd == 1) u.outf(fmt, args) else u.errf(fmt, args);
}
/// A line of the standard input, without what ends it.
fn inputLine() ?[]const u8 {
    var t = u.Vec(u8).init(u.alloc);
    var ch: [1]u8 = undefined;
    while ((u.File{ .fd = 0 }).read(&ch) == 1) {
        if (ch[0] == '\n') return std.mem.trimEnd(u8, t.items, "\r");
        t.push(ch[0]);
    }
    return if (t.items.len > 0) t.items else null;
}
fn zipMain(args: []const []const u8) u8 {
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
                const two = a[k..@min(k + 2, a.len)];
                const pairs = [_][]const u8{ "ll", "tt", "FS", "FF", "sf", "ds", "lf", "la", "nw", "ic", "TT", "MM" };
                const pair = for (pairs) |p| {
                    if (std.mem.eql(u8, p, two)) break true;
                } else false;
                if (pair) {
                    k += 1;
                    if (std.mem.eql(u8, two, "ll")) o.lines = .from_crlf else if (std.mem.eql(u8, two, "FS")) o.sync = true else if (std.mem.eql(u8, two, "FF")) o.fix = 2 else if (std.mem.eql(u8, two, "sf")) o.only_list = true else if (std.mem.eql(u8, two, "tt")) {
                        i += 1;
                        o.before = optionDate(if (i < args.len) args[i] else "") orelse {
                            u.err("\nzip error: Invalid command arguments (invalid date entered for -tt option - use mmddyyyy or yyyy-mm-dd)\n");
                            return 16;
                        };
                    } else {
                        u.errf("zip error: option -{s} is not supported\n", .{two});
                        return 16;
                    }
                    continue;
                }
                switch (a[k]) {
                    'R' => {
                        o.recurse = true;
                        o.patterns = true;
                    },
                    'l' => o.lines = .to_crlf,
                    'o' => o.latest = true,
                    'z' => o.ask_comment = true,
                    'c' => o.ask_comments = true,
                    'F' => o.fix = 1,
                    'A' => o.adjust = true,
                    'J' => o.junk_prefix = true,
                    'n', 'b', 't', 'O', 'Z' => {
                        const value = if (k + 1 < a.len) a[k + 1 ..] else blk: {
                            i += 1;
                            break :blk if (i < args.len) args[i] else return zipUsage();
                        };
                        switch (a[k]) {
                            'n' => o.stored = value,
                            'O' => o.to = value,
                            't' => o.since = optionDate(value) orelse {
                                u.err("\nzip error: Invalid command arguments (invalid date entered for -t option - use mmddyyyy or yyyy-mm-dd)\n");
                                return 16;
                            },
                            'Z' => if (std.ascii.startsWithIgnoreCase(value, "store")) {
                                o.level = 0;
                            } else if (!std.ascii.startsWithIgnoreCase(value, "deflate")) {
                                u.errf("\nzip error: Invalid command arguments (compression method {s} is not supported)\n", .{value});
                                return 16;
                            },
                            else => {},
                        }
                        break;
                    },
                    'r' => o.recurse = true,
                    'j' => o.junk = true,
                    'q' => o.quiet = true,
                    'y' => o.store_links = true,
                    'D' => o.no_dirs = true,
                    'u' => o.update = true,
                    'f' => o.freshen = true,
                    'm' => o.move = true,
                    'd' => o.delete = true,
                    'X' => o.no_extra = true,
                    'g' => {},
                    'v' => o.verbose = true,
                    'T' => o.test_it = true,
                    'P' => {
                        if (k + 1 < a.len) o.pw = a[k + 1 ..] else {
                            i += 1;
                            if (i >= args.len) return zipUsage();
                            o.pw = args[i];
                        }
                        break;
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
    if (pos.items.len == 0) {
        if (u.isTty(0) or u.isTty(1)) return zipUsage();
        pos.pushSlice(&.{ "-", "-" }); // a filter
    }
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
    const to_stdout = std.mem.eql(u8, archive, "-");
    const say: i32 = if (to_stdout) 2 else 1; // where the messages go
    o.say = say;
    if (to_stdout and u.isTty(1)) {
        u.err("\nzip error: Invalid command arguments (cannot write zip file to terminal)\n");
        return 16;
    }
    if (!to_stdout and u.stat(archive, true) == null and std.mem.indexOfScalar(u8, u.basename(archive), '.') == null) {
        archive = u.allocPrint(u.alloc, "{s}.zip", .{archive}) catch return 4;
    }
    var names = u.Vec([]const u8).init(u.alloc);
    names.pushSlice(pos.items[1..]);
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
    if (o.patterns) {
        for (names.items) |n| o.inc.push(n);
        names.items.len = 0;
        var here = u.Vec(u.DirEnt).init(u.alloc);
        _ = u.listDir(".", &here);
        for (here.items) |e| names.push(e.name);
    }
    const no_work = !o.ask_comment and !o.ask_comments and !o.latest and !o.test_it and !o.only_list and o.fix == 0 and !o.adjust and !o.junk_prefix and o.to == null;

    var existing: ?Zip = null;
    if (!to_stdout) if (u.stat(archive, true)) |st| if (st.size > 0) {
        existing = openZip(archive, o.charset) catch blk: {
            if (o.fix == 2) break :blk salvage(archive, o.charset) orelse return 3;
            u.errf("zip error: Zip file structure invalid ({s})\n", .{archive});
            return 3;
        };
    };
    if (names.items.len == 0 and existing == null) {
        note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
        return 12;
    }
    if (names.items.len == 0 and !o.delete and no_work) {
        note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
        return 12;
    }

    // existing entries survive unless replaced / deleted
    var keep = u.Vec(bool).init(u.alloc);
    if (existing) |*z| for (z.entries.items) |_| keep.push(true);

    var jobs = u.Vec(Job).init(u.alloc);
    var missing = false;
    if (o.delete) {
        const z = if (existing) |*zz| zz else {
            note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
            return 12;
        };
        var hit = false;
        var used = u.Vec(bool).init(u.alloc);
        for (names.items) |_| used.push(false);
        for (z.entries.items, 0..) |*e, idx| {
            for (names.items, 0..) |p, pi| if (std.mem.eql(u8, p, e.name) or u.matchPat(p, e.name) or u.matchPat(p, std.mem.trimEnd(u8, e.name, "/"))) {
                used.items[pi] = true;
                if (keep.items[idx]) {
                    keep.items[idx] = false;
                    if (!o.quiet and !o.only_list) note(say, "deleting: {s}\n", .{e.name});
                    hit = true;
                }
            };
        }
        for (names.items, 0..) |n, k| if (!used.items[k]) note(say, "\tzip warning: name not matched: {s}\n", .{n});
        if (hit and !o.only_list) for (keep.items) |k| {
            if (k) break;
        } else note(say, "\tzip warning: zip file empty\n", .{});
        if (!hit) {
            note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
            return 12;
        }
    } else for (names.items) |n| {
        if (std.mem.eql(u8, n, "-")) {
            jobs.push(stdinJob() orelse return 18);
        } else if (!collect(&o, n, &jobs, true)) missing = true;
    }
    if (o.since != null or o.before != null) {
        var kept = u.Vec(Job).init(u.alloc);
        for (jobs.items) |j| {
            const st: u.Stat = j.st orelse u.stat(j.disk, true) orelse continue;
            const t = st.mtime;
            if (o.since) |x| if (t < x) continue;
            if (o.before) |x| if (t >= x) continue;
            kept.push(j);
        }
        jobs = kept;
    }
    if (o.only_list) {
        var n: usize = 0;
        var total: u64 = 0;
        if (jobs.items.len > 0) {
            u.out(if (existing == null) "Would Add/Update:\n" else "Would Add/Update:\n");
            for (jobs.items) |j| {
                u.outf("  {s}\n", .{j.name});
                n += 1;
                const st: u.Stat = j.st orelse u.stat(j.disk, true) orelse continue;
                if (st.mode & linux.S.IFMT == linux.S.IFREG) total += st.size;
            }
        } else if (existing) |*z| {
            u.out(if (o.delete) "Would Delete:\n" else "Archive contains:\n");
            for (z.entries.items, 0..) |*e, k| if (!o.delete or !keep.items[k]) {
                u.outf("  {s}\n", .{e.name});
                n += 1;
                total += e.usize;
            };
        }
        u.outf("Total {d} entries ({d} bytes)\n", .{ n, total });
        return 0;
    }
    if (jobs.items.len == 0 and names.items.len > 0 and !o.delete and !o.sync) {
        note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
        return 12;
    }

    if (o.to) |t| archive = t;
    const tmp_path = if (to_stdout) (u.allocPrint(u.alloc, "{s}/zip.tmp{d}", .{ u.getEnv("TMPDIR") orelse "/tmp", linux.getpid() }) catch return 4) else u.allocPrint(u.alloc, "{s}.tmp{d}", .{ archive, linux.getpid() }) catch return 4;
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
        // what is in front of the archive (a self-extractor) stays
        if (z.base > 0 and !o.junk_prefix and !copyRaw(z.fd, 0, z.base, &out)) failed = true;
        if (o.sync) {
            var changed = u.Vec(Job).init(u.alloc);
            for (z.entries.items, 0..) |*e, idx| {
                for (jobs.items) |j| {
                    if (std.mem.eql(u8, e.name, j.name)) break;
                } else {
                    keep.items[idx] = false;
                    if (!o.quiet) note(say, "deleting: {s}\n", .{e.name});
                }
            }
            sync: for (jobs.items) |j| {
                for (z.entries.items) |*e| if (std.mem.eql(u8, e.name, j.name)) {
                    const st: u.Stat = j.st orelse u.stat(j.disk, !o.store_links) orelse continue :sync;
                    const step: i64 = if (findExtra(e.extra, 0x5455) != null) 0 else 1;
                    if (st.mtime >= e.mtime and st.mtime <= e.mtime + step and (e.is_dir or st.size == e.usize)) continue :sync;
                };
                changed.push(j);
            }
            jobs = changed;
            if (jobs.items.len == 0) for (keep.items) |k| {
                if (!k) break;
            } else {
                if (!o.quiet) u.out("Archive is current\n");
                ofile.close();
                _ = linux.unlink(u.zstr(tmp_path));
                return 0;
            };
        }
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
    if (o.fix > 0 and !o.quiet) for (final.items) |*e| u.outf(" copying: {s}\n", .{e.utf8});
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    if (!failed) for (jobs.items) |j| {
        const st: u.Stat = j.st orelse u.stat(j.disk, false) orelse continue;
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
            var word: []const u8 = "  adding";
            if (existing) |*z| for (z.entries.items) |*e| if (std.mem.eql(u8, e.name, j.name)) {
                word = "updating";
            };
            note(say, "{s}: {s}", .{ word, j.name });
            if (o.verbose) note(say, "\t(in={d}) (out={d})", .{ r.in, r.out });
            note(say, " ({s} {d}%)\n", .{ if (r.stored) "stored" else "deflated", r.pct });
        }
        total_in += r.in;
        total_out += r.out;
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
        note(say, "\nzip error: Nothing to do! ({s})\n", .{archive});
        return 12;
    }
    if (o.verbose and added > 0 and !o.quiet) note(say, "total bytes={d}, compressed={d} -> {d}% savings\n", .{ total_in, total_out, if (total_in == 0) 0 else (total_in -| total_out) * 100 / total_in });
    var zcomment: []const u8 = if (existing) |z| z.comment else "";
    if (o.ask_comments) for (final.items) |*e| {
        if (names.items.len > 0) for (jobs.items) |j| {
            if (std.mem.eql(u8, j.name, e.utf8)) break;
        } else continue;
        u.flush();
        u.errf("Enter comment for {s}:\n", .{e.utf8});
        const l = inputLine() orelse break;
        if (l.len > 0) e.comment = l[0..@min(l.len, 0xffff)];
    };
    if (o.ask_comment) {
        u.flush();
        u.err("enter new zip file comment (end with .):\n");
        var t = u.Vec(u8).init(u.alloc);
        while (inputLine()) |l| {
            if (std.mem.eql(u8, l, ".")) break;
            if (t.items.len > 0) t.pushSlice("\r\n");
            t.pushSlice(l);
        }
        zcomment = t.items[0..@min(t.items.len, 0xffff)];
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
    if (to_stdout) {
        const good = copyRaw(ofile.fd, 0, out.count, @constCast(&CountSink.init(1, &obuf)));
        ofile.close();
        _ = linux.unlink(u.zstr(tmp_path));
        return if (good) 0 else 14;
    }
    ofile.close();
    if (o.test_it) {
        const good = unzip(&(if (o.pw) |pw| [_][]const u8{ "-tqq", "-P", pw, tmp_path } else [_][]const u8{ "-tqq", "-P", "", tmp_path })) == 0;
        if (!good) {
            u.errf("test of {s} FAILED\n\nzip error: Zip file invalid, could not spawn unzip, or wrong unzip (original files unmodified)\n", .{archive});
            _ = linux.unlink(u.zstr(tmp_path));
            return 8;
        }
        if (!o.quiet) u.outf("test of {s} OK\n", .{archive});
    }
    if (o.latest) {
        var newest: i64 = 0;
        for (final.items) |*e| newest = @max(newest, e.mtime);
        const ts = [2]linux.timespec{ .{ .sec = @intCast(newest), .nsec = 0 }, .{ .sec = @intCast(newest), .nsec = 0 } };
        if (newest > 0) _ = linux.utimensat(linux.AT.FDCWD, u.zstr(tmp_path), &ts, 0);
    }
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
