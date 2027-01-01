// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// blkid lsblk findmnt - util-linux compatible. What a file system or partition is called comes out of the device
// itself: there is no cache, and udev is asked only where the device may not be opened.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const g = @import("getopt.zig");
const mnt = @import("mount.zig");
const crc32c = @import("mkfs.zig").crc32c;

const Str = []const u8;
const eql = std.mem.eql;

fn fmt(comptime f: Str, args: anytype) Str {
    return u.allocPrint(u.alloc, f, args) catch "";
}
fn eqlAny(s: Str, list: []const Str) bool {
    for (list) |x| if (eql(u8, x, s)) return true;
    return false;
}

// ---------------------------------------------------------------- tags
const Tag = struct { k: Str, v: Str };
const Tags = struct {
    v: u.Vec(Tag),
    fn init() Tags {
        return .{ .v = u.Vec(Tag).init(u.alloc) };
    }
    fn add(t: *Tags, k: Str, v: Str) void {
        if (v.len > 0) t.v.push(.{ .k = k, .v = v });
    }
    fn num(t: *Tags, k: Str, v: u64) void {
        t.add(k, fmt("{d}", .{v}));
    }
    fn get(t: *const Tags, k: Str) Str {
        for (t.v.items) |x| if (eql(u8, x.k, k)) return x.v;
        return "";
    }
};

// ---------------------------------------------------------------- reading
const Dev = struct {
    fd: i32,
    size: u64,
    base: u64 = 0,
    fn read(d: *const Dev, off: u64, buf: []u8) bool {
        const from = std.math.add(u64, d.base, off) catch return false;
        if (from > std.math.maxInt(i64) - buf.len) return false;
        var got: usize = 0;
        while (got < buf.len) {
            const r = linux.pread(d.fd, buf[got..].ptr, buf.len - got, @intCast(from + got));
            if (!u.ok(r) or r == 0) return false;
            got += r;
        }
        return true;
    }
    fn get(d: *const Dev, off: u64, comptime n: usize) ?[n]u8 {
        var b: [n]u8 = undefined;
        return if (d.read(off, &b)) b else null;
    }
};
fn le(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}
fn be(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .big);
}
fn at(b: []const u8, off: usize, s: Str) bool {
    return b.len >= off + s.len and eql(u8, b[off .. off + s.len], s);
}
fn uuid(b: []const u8) Str {
    for (b[0..16]) |c| {
        if (c != 0) break;
    } else return "";
    return fmt("{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15] });
}
/// The first three fields of a GUID are little-endian.
fn guid(b: []const u8) Str {
    const s = [16]u8{ b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15] };
    return uuid(&s);
}
fn text(b: []const u8) Str {
    return u.alloc.dupe(u8, std.mem.trimEnd(u8, std.mem.sliceTo(b, 0), " ")) catch "";
}
fn utf16(b: []const u8) Str {
    var o = u.Vec(u8).init(u.alloc);
    var i: usize = 0;
    while (i + 2 <= b.len) : (i += 2) {
        var c: u21 = le(u16, b, i);
        if (c == 0) break;
        if (c & 0xfc00 == 0xd800 and i + 4 <= b.len and le(u16, b, i + 2) & 0xfc00 == 0xdc00) {
            c = 0x10000 + ((c & 0x3ff) << 10) + (le(u16, b, i + 2) & 0x3ff);
            i += 2;
        }
        var e: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &e) catch continue;
        o.pushSlice(e[0..n]);
    }
    return std.mem.trimEnd(u8, o.items, " ");
}

// ---------------------------------------------------------------- file systems
fn sized(t: *Tags, fsblock: u64, block: u64, last: u64, size: u64) void {
    t.num("FSBLOCKSIZE", fsblock);
    if (block != 0) t.num("BLOCK_SIZE", block);
    if (last != 0) t.num("FSLASTBLOCK", last);
    t.num("FSSIZE", size);
}
fn kind(t: *Tags, name: Str, usage: Str) bool {
    t.add("TYPE", name);
    t.add("USAGE", usage);
    return true;
}

fn fat(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 512) orelse return false;
    const named = at(&b, 54, "FAT1") or at(&b, 54, "MSDOS") or at(&b, 82, "FAT32   ") or at(&b, 82, "MSWIN");
    if (!named and !at(&b, 510, "\x55\xAA")) return false;
    const ss: u64 = le(u16, &b, 11);
    const spc: u64 = b[13];
    const reserved: u64 = le(u16, &b, 14);
    const fats: u64 = b[16];
    if (ss < 512 or ss > 4096 or !std.math.isPowerOfTwo(ss)) return false;
    if (spc == 0 or !std.math.isPowerOfTwo(spc) or reserved == 0 or fats == 0) return false;
    if (b[21] != 0xf0 and b[21] < 0xf8) return false;
    const entries: u64 = le(u16, &b, 17);
    var sectors: u64 = le(u16, &b, 19);
    if (sectors == 0) sectors = le(u32, &b, 32);
    var per_fat: u64 = le(u16, &b, 22);
    const wide = per_fat == 0;
    if (wide) per_fat = le(u32, &b, 36);
    if (per_fat == 0) return false;
    const root = (reserved + fats * per_fat) * ss;
    const dir_sectors = (entries * 32 + ss - 1) / ss;
    const meta = reserved + fats * per_fat + dir_sectors;
    if (sectors <= meta) return false;
    const clusters = (sectors - meta) / spc;
    // the name in the root folder
    var name: Str = "";
    var found = false;
    var cluster: u64 = if (wide) le(u32, &b, 44) else 0;
    var steps: usize = 0;
    while (!found and steps < 100) : (steps += 1) {
        const from = if (wide) (if (cluster < 2 or cluster >= clusters + 2) break else root + (cluster - 2) * spc * ss) else root;
        const len: usize = @intCast(if (wide) spc * ss else entries * 32);
        const buf = u.alloc.alloc(u8, len) catch break;
        if (!d.read(from, buf)) break;
        var i: usize = 0;
        while (i + 32 <= len) : (i += 32) {
            const e = buf[i..][0..32];
            if (e[0] == 0) break;
            if (e[0] == 0xe5 or e[11] & 0x3f == 0x0f) continue;
            if (e[11] & 0x18 == 0x08 and le(u16, e, 26) == 0 and le(u16, e, 20) == 0) {
                if (e[0] == 0x05) e[0] = 0xe5;
                name = text(e[0..11]);
                found = true;
                break;
            }
        }
        if (!wide) break;
        const next = d.get(reserved * ss + cluster * 4, 4) orelse break;
        cluster = le(u32, &next, 0) & 0x0fffffff;
    }
    const ext: usize = if (wide) 64 else 36;
    const signed = b[ext + 2] == 0x28 or b[ext + 2] == 0x29;
    if (!wide) t.add("SEC_TYPE", "msdos");
    if (signed and !at(&b, ext + 7, "NO NAME    ")) t.add("LABEL_FATBOOT", text(b[ext + 7 ..][0..11]));
    if (!eql(u8, name, "NO NAME")) t.add("LABEL", name);
    if (signed and le(u32, &b, ext + 3) != 0) t.add("UUID", fmt("{X:0>2}{X:0>2}-{X:0>2}{X:0>2}", .{ b[ext + 6], b[ext + 5], b[ext + 4], b[ext + 3] }));
    t.add("VERSION", if (wide) "FAT32" else if (clusters < 4085) "FAT12" else "FAT16");
    sized(t, spc * ss, ss, 0, sectors * ss);
    return kind(t, "vfat", "filesystem");
}

fn ext4(d: *const Dev, t: *Tags) bool {
    const b = d.get(1024, 1024) orelse return false;
    if (!at(&b, 56, "\x53\xEF") or le(u32, &b, 24) > 6) return false;
    const compat = le(u32, &b, 92);
    const incompat = le(u32, &b, 96);
    const ro = le(u32, &b, 100);
    if (ro & 0x400 != 0 and crc32c(~@as(u32, 0), b[0..1020]) != le(u32, &b, 1020)) return false;
    const bs = @as(u64, 1024) << @intCast(le(u32, &b, 24));
    const wide: u64 = if (incompat & 0x80 != 0) le(u32, &b, 0x150) else 0;
    const blocks = le(u32, &b, 4) | wide << 32;
    t.add("LABEL", text(b[120..136]));
    t.add("UUID", uuid(b[104..120]));
    const journal = incompat & 8 != 0;
    if (!journal and compat & 4 != 0) t.add("EXT_JOURNAL", uuid(b[208..224]));
    t.add("VERSION", fmt("{d}.{d}", .{ le(u32, &b, 76), le(u16, &b, 62) }));
    sized(t, bs, bs, blocks, blocks *| bs);
    if (journal) return kind(t, "jbd", "other");
    const later = incompat & ~@as(u32, 0x16) != 0 or ro & ~@as(u32, 7) != 0;
    return kind(t, if (later) "ext4" else if (compat & 4 != 0) "ext3" else "ext2", "filesystem");
}

fn xfs(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 512) orelse return false;
    if (!at(&b, 0, "XFSB")) return false;
    const bs: u64 = be(u32, &b, 4);
    const blocks = be(u64, &b, 8);
    const log: u64 = if (be(u64, &b, 48) != 0) be(u32, &b, 96) else 0;
    t.add("LABEL", text(b[108..120]));
    t.add("UUID", uuid(b[32..48]));
    t.num("FSSIZE", (blocks -| log) *| bs);
    t.num("FSLASTBLOCK", blocks);
    t.num("FSBLOCKSIZE", bs);
    t.num("BLOCK_SIZE", be(u16, &b, 102));
    return kind(t, "xfs", "filesystem");
}

fn btrfs(d: *const Dev, t: *Tags) bool {
    const b = d.get(0x10000, 4096) orelse return false;
    if (!at(&b, 64, "_BHRfS_M")) return false;
    const ss: u64 = le(u32, &b, 0x90);
    const size = le(u64, &b, 0x70);
    if (ss == 0) return false;
    if (le(u16, &b, 0xc4) == 0 and ~crc32c(~@as(u32, 0), b[32..]) != le(u32, &b, 0)) return false;
    t.add("LABEL", text(b[0x12b..0x22b]));
    t.add("UUID", uuid(b[0x20..0x30]));
    t.add("UUID_SUB", uuid(b[0xc9 + 66 ..][0..16]));
    sized(t, ss, ss, size / ss, size);
    return kind(t, "btrfs", "filesystem");
}

fn ntfs(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 512) orelse return false;
    if (!at(&b, 3, "NTFS    ")) return false;
    const ss: u64 = le(u16, &b, 11);
    if (ss < 256 or ss > 4096 or !std.math.isPowerOfTwo(ss)) return false;
    const spc: u64 = if (b[13] <= 128) b[13] else @as(u64, 1) << @intCast(@min(31, 256 - @as(u32, b[13])));
    if (spc == 0) return false;
    const per: i8 = @bitCast(b[64]);
    const rec: u64 = if (per > 0) @as(u64, @intCast(per)) * spc * ss else @as(u64, 1) << @intCast(@min(20, -@as(i32, per)));
    if (rec < 256 or rec > 1 << 16) return false;
    const where = le(u64, &b, 48) *| (spc * ss) +| 3 * rec; // $Volume
    if (u.alloc.alloc(u8, @intCast(rec))) |r| {
        if (d.read(where, r) and at(r, 0, "FILE")) {
            var i: usize = le(u16, r, 20);
            while (i + 24 <= r.len) {
                const typ = le(u32, r, i);
                const len = le(u32, r, i + 4);
                if (typ == 0xffffffff or len < 24 or len > r.len - i) break;
                if (typ == 0x60) {
                    const n = le(u32, r, i + 16);
                    const o = le(u16, r, i + 20);
                    if (@as(u64, o) + n <= len) t.add("LABEL", utf16(r[i + o ..][0..n]));
                    break;
                }
                i += len;
            }
        }
    } else |_| {}
    sized(t, spc * ss, ss, 0, le(u64, &b, 40) *| ss);
    t.add("UUID", fmt("{X:0>16}", .{le(u64, &b, 72)}));
    return kind(t, "ntfs", "filesystem");
}

fn exfat(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 512) orelse return false;
    if (!at(&b, 3, "EXFAT   ") or b[108] < 9 or b[108] > 12 or b[109] > 25 - b[108]) return false;
    const ss = @as(u64, 1) << @intCast(b[108]);
    const cs = ss << @intCast(b[109]);
    // the boot region has a sum of its own in the twelfth sector
    const region = u.alloc.alloc(u8, @intCast(12 * ss)) catch return false;
    if (!d.read(0, region)) return false;
    var sum: u32 = 0;
    for (region[0..@intCast(11 * ss)], 0..) |x, i| if (i != 106 and i != 107 and i != 112) {
        sum = std.math.rotr(u32, sum, 1) +% x;
    };
    if (sum != le(u32, region, @intCast(11 * ss))) return false;
    const clusters: u64 = le(u32, &b, 92);
    var cluster: u64 = le(u32, &b, 96);
    var steps: usize = 0;
    search: while (steps < 10000 and cluster >= 2 and cluster < clusters + 2) : (steps += 1) {
        const from = le(u32, &b, 88) * ss + (cluster - 2) * cs;
        var i: u64 = 0;
        while (i < cs) : (i += 32) {
            const e = d.get(from + i, 32) orelse break :search;
            if (e[0] == 0) break :search;
            if (e[0] == 0x83) {
                t.add("LABEL", utf16(e[2..][0 .. 2 * @as(usize, @min(e[1], 15))]));
                break :search;
            }
        }
        const next = d.get(le(u32, &b, 80) * ss + cluster * 4, 4) orelse break;
        cluster = le(u32, &next, 0);
    }
    t.add("UUID", fmt("{X:0>2}{X:0>2}-{X:0>2}{X:0>2}", .{ b[103], b[102], b[101], b[100] }));
    t.add("VERSION", fmt("{d}.{d}", .{ b[105], b[104] }));
    sized(t, ss, ss, 0, le(u64, &b, 72) *| ss);
    return kind(t, "exfat", "filesystem");
}

fn swap(d: *const Dev, t: *Tags) bool {
    for ([_]u64{ 4096, 8192, 16384, 32768, 65536 }) |ps| {
        const m = d.get(ps - 10, 10) orelse return false;
        if (eql(u8, &m, "S1SUSPEND\x00") or eql(u8, &m, "S2SUSPEND\x00") or eql(u8, &m, "ULSUSPEND\x00")) return kind(t, "swsuspend", "other");
        if (!eql(u8, &m, "SWAPSPACE2") and !eql(u8, &m, "SWAP-SPACE")) continue;
        if (m[4] == 'S') {
            const b = d.get(1024, 48) orelse return false;
            const small = le(u32, &b, 0) == 1;
            if (!small and be(u32, &b, 0) != 1) return false;
            const last: u64 = if (small) le(u32, &b, 4) else be(u32, &b, 4);
            t.add("ENDIANNESS", if (small) "LITTLE" else "BIG");
            t.num("FSBLOCKSIZE", ps);
            t.num("FSSIZE", ps * last);
            t.num("FSLASTBLOCK", last + 1);
            t.add("LABEL", text(b[28..44]));
            t.add("UUID", uuid(b[12..28]));
            t.add("VERSION", "1");
        } else t.add("VERSION", "0");
        return kind(t, "swap", "other");
    }
    return false;
}

fn squashfs(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 96) orelse return false;
    if (!at(&b, 0, "hsqs")) return false;
    t.add("VERSION", fmt("{d}.{d}", .{ le(u16, &b, 28), le(u16, &b, 30) }));
    const bs = le(u32, &b, 12);
    sized(t, bs, bs, 0, le(u64, &b, 40));
    return kind(t, "squashfs", "filesystem");
}

fn iso(d: *const Dev, t: *Tags) bool {
    const b = d.get(0x8000, 2048) orelse return false;
    if (!at(&b, 0, "\x01CD001")) return false;
    const bs: u64 = le(u16, &b, 128);
    sized(t, bs, bs, 0, bs * le(u32, &b, 80));
    // Joliet has the same names with small letters
    var wide: ?[2048]u8 = null;
    var i: u64 = 1;
    while (i < 16 and wide == null) : (i += 1) {
        const s = d.get(0x8000 + i * 2048, 2048) orelse break;
        if (s[0] == 255 or !at(&s, 1, "CD001")) break;
        if (s[0] == 2 and (at(&s, 88, "%/@") or at(&s, 88, "%/C") or at(&s, 88, "%/E"))) wide = s;
    }
    const names = [_]struct { Str, usize, usize }{ .{ "SYSTEM_ID", 8, 32 }, .{ "VOLUME_SET_ID", 190, 128 }, .{ "PUBLISHER_ID", 318, 128 }, .{ "DATA_PREPARER_ID", 446, 128 }, .{ "APPLICATION_ID", 574, 128 } };
    for (names) |n| t.add(n[0], isoName(&b, if (wide) |*w| w else null, n[1], n[2]));
    for ([_]usize{ 830, 813 }) |o| {
        const w = b[o..][0..16];
        if (std.mem.allEqual(u8, w, '0') or std.mem.allEqual(u8, w, 0)) continue;
        t.add("UUID", fmt("{s}-{s}-{s}-{s}-{s}-{s}-{s}", .{ w[0..4], w[4..6], w[6..8], w[8..10], w[10..12], w[12..14], w[14..16] }));
        break;
    }
    if (wide != null) t.add("VERSION", "Joliet Extension");
    t.add("LABEL", isoName(&b, if (wide) |*w| w else null, 40, 32));
    return kind(t, "iso9660", "filesystem");
}
fn isoName(b: []const u8, wide: ?*const [2048]u8, from: usize, len: usize) Str {
    const plain = text(b[from..][0..len]);
    var w: [128]u8 = undefined;
    const s = (wide orelse return plain)[from..][0..len];
    var i: usize = 0;
    while (i < len) : (i += 2) {
        w[i] = s[i + 1];
        w[i + 1] = s[i];
    }
    const long = utf16(w[0..len]);
    if (long.len == 0) return plain;
    // it has room for half as many characters
    return if (plain.len > long.len and std.ascii.startsWithIgnoreCase(plain, long)) fmt("{s}{s}", .{ long, plain[long.len..] }) else long;
}

fn others(d: *const Dev, t: *Tags) bool {
    const b = d.get(0, 4096) orelse return false;
    if (at(&b, 0, "LUKS\xba\xbe")) {
        const v = be(u16, &b, 6);
        t.add("VERSION", fmt("{d}", .{v}));
        if (v == 2) t.add("LABEL", text(b[24..72]));
        if (v == 2) t.add("SUBSYSTEM", text(b[208..256]));
        t.add("UUID", text(b[168..208]));
        return kind(t, "crypto_LUKS", "crypto");
    }
    for (0..4) |i| {
        const s = b[i * 512 ..][0..512];
        if (!at(s, 0, "LABELONE") or !at(s, 24, "LVM2 001")) continue;
        const id = b[i * 512 + 32 ..][0..32];
        t.add("UUID", fmt("{s}-{s}-{s}-{s}-{s}-{s}-{s}", .{ id[0..6], id[6..10], id[10..14], id[14..18], id[18..22], id[22..26], id[26..32] }));
        t.add("VERSION", "LVM2 001");
        return kind(t, "LVM2_member", "raid");
    }
    if (at(&b, 32, "NXSB")) {
        t.add("UUID", uuid(b[72..88]));
        const bs = le(u32, &b, 36);
        t.num("FSBLOCKSIZE", bs);
        t.num("BLOCK_SIZE", bs);
        return kind(t, "apfs", "filesystem");
    }
    if (at(&b, 1024, "\x10\x20\xF5\xF2")) {
        const s = d.get(1024, 1024) orelse return false;
        t.add("LABEL", utf16(s[124..636]));
        t.add("UUID", uuid(s[108..124]));
        t.add("VERSION", fmt("{d}.{d}", .{ le(u16, &s, 4), le(u16, &s, 6) }));
        const bs = @as(u64, 1) << @intCast(le(u32, &s, 16) & 31);
        sized(t, bs, bs, 0, le(u64, &s, 36) *| bs);
        return kind(t, "f2fs", "filesystem");
    }
    if (at(&b, 1024, "\xE2\xE1\xF5\xE0")) {
        const s = b[1024..][0..128];
        const bs = @as(u64, 1) << @intCast(s[12] & 31);
        t.add("LABEL", text(s[64..80]));
        t.add("UUID", uuid(s[48..64]));
        sized(t, bs, bs, 0, le(u32, s, 36) * bs);
        return kind(t, "erofs", "filesystem");
    }
    return false;
}

fn fileSystem(d: *const Dev, t: *Tags) bool {
    inline for (.{ others, swap, xfs, ext4, btrfs, squashfs, iso, ntfs, exfat, fat }) |f| if (f(d, t)) return true;
    return false;
}

// ---------------------------------------------------------------- partition tables
const Part = struct { scheme: Str, name: Str = "", id: Str, typ: Str, flags: Str = "", first: u64, count: u64 };

fn gptHeader(d: *const Dev, ss: u64) ?[512]u8 {
    const h = d.get(ss, 512) orelse return null;
    return if (at(&h, 0, "EFI PART")) h else null;
}
fn dosTable(d: *const Dev) ?[512]u8 {
    const b = d.get(0, 512) orelse return null;
    if (!at(&b, 510, "\x55\xAA")) return null;
    var used = false;
    for (0..4) |i| {
        const e = b[446 + 16 * i ..][0..16];
        if (e[0] != 0 and e[0] != 0x80) return null;
        if (e[4] != 0) used = true;
    }
    return if (used or le(u32, &b, 440) != 0) b else null;
}
fn sectorSize(fd: i32) u64 {
    var ss: c_int = 512;
    if (!u.ok(linux.ioctl(fd, 0x1268, @intFromPtr(&ss))) or ss < 512) return 512;
    return @intCast(ss);
}
fn table(d: *const Dev, t: *Tags) bool {
    const b = dosTable(d) orelse return false;
    if (b[450] == 0xee or b[466] == 0xee or b[482] == 0xee or b[498] == 0xee) {
        const h = gptHeader(d, sectorSize(d.fd)) orelse {
            t.add("PTTYPE", "PMBR");
            return true;
        };
        t.add("PTUUID", guid(h[56..72]));
        t.add("PTTYPE", "gpt");
        return true;
    }
    if (le(u32, &b, 440) != 0) t.add("PTUUID", fmt("{x:0>8}", .{le(u32, &b, 440)}));
    t.add("PTTYPE", "dos");
    return true;
}

/// Partition `n` as the table of its disk has it.
fn partition(d: *const Dev, n: u32) ?Part {
    const ss = sectorSize(d.fd);
    const unit = ss / 512;
    if (n == 0) return null;
    const b = dosTable(d) orelse return null;
    if (gptHeader(d, ss)) |h| {
        const size: u64 = le(u32, &h, 84);
        if (size < 128 or size > 4096 or n > le(u32, &h, 80)) return null;
        const e = d.get(le(u64, &h, 72) *| ss +| (n - 1) * size, 128) orelse return null;
        const flags = le(u64, &e, 48);
        const first = le(u64, &e, 32);
        return .{ .scheme = "gpt", .name = utf16(e[56..128]), .id = guid(e[16..32]), .typ = guid(e[0..16]), .flags = if (flags != 0) fmt("0x{x}", .{flags}) else "", .first = first *| unit, .count = (le(u64, &e, 40) -| first +| 1) *| unit };
    }
    const disk = le(u32, &b, 440);
    const make = struct {
        fn f(e: []const u8, base: u64, id: u32, k: u32, m: u64) Part {
            return .{ .scheme = "dos", .id = if (id != 0) fmt("{x:0>8}-{x:0>2}", .{ id, k }) else "", .typ = fmt("0x{x}", .{e[4]}), .flags = if (e[0] != 0) fmt("0x{x}", .{e[0]}) else "", .first = (base + le(u32, e, 8)) * m, .count = le(u32, e, 12) * m };
        }
    }.f;
    if (n <= 4) {
        const e = b[446 + 16 * (n - 1) ..][0..16];
        return if (e[4] == 0) null else make(e, 0, disk, n, unit);
    }
    for (0..4) |i| {
        const x = b[446 + 16 * i ..][0..16];
        if (x[4] != 5 and x[4] != 0xf and x[4] != 0x85) continue;
        const start: u64 = le(u32, x, 8);
        var here = start;
        var k: u32 = 5;
        var steps: usize = 0;
        while (steps < 256) : (steps += 1) {
            const s = d.get(here * ss, 512) orelse return null;
            if (!at(&s, 510, "\x55\xAA")) return null;
            if (s[450] != 0 and le(u32, &s, 458) != 0) {
                if (k == n) return make(s[446..462], here, disk, n, unit);
                k += 1;
            }
            if (s[466] == 0 or le(u32, &s, 470) == 0) return null;
            here = start + le(u32, &s, 470);
        }
        return null;
    }
    return null;
}

// ---------------------------------------------------------------- devices
fn sysText(path: Str) Str {
    return std.mem.trim(u8, mnt.readFile(path) orelse return "", " \n\x00");
}
fn sysNum(path: Str) ?u64 {
    return std.fmt.parseInt(u64, sysText(path), 10) catch null;
}
fn devMaj(r: u64) u64 {
    return (r >> 8 & 0xfff) | (r >> 32 & ~@as(u64, 0xfff));
}
fn devMin(r: u64) u64 {
    return (r & 0xff) | (r >> 12 & ~@as(u64, 0xff));
}
/// The folder of a device in /sys, and for a partition that of its disk.
const Sys = struct { dir: Str, disk: Str, part: u32 };
fn sysOf(maj: u64, min: u64) ?Sys {
    const dir = mnt.realpath(fmt("/sys/dev/block/{d}:{d}", .{ maj, min })) orelse return null;
    const n = sysNum(fmt("{s}/partition", .{dir})) orelse return .{ .dir = dir, .disk = dir, .part = 0 };
    return .{ .dir = dir, .disk = u.dirname(dir), .part = @intCast(n) };
}
fn devPath(sys_dir: Str) Str {
    const name = sysText(fmt("{s}/dm/name", .{sys_dir}));
    if (name.len > 0) return fmt("/dev/mapper/{s}", .{name});
    const base = u.alloc.dupe(u8, u.basename(sys_dir)) catch return "";
    for (base) |*c| if (c.* == '!') {
        c.* = '/';
    };
    return fmt("/dev/{s}", .{base});
}
fn openDev(path: Str) ?Dev {
    const fd = u.open(u.zstr(path), .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (!u.ok(fd)) return null;
    var size: u64 = 0;
    if (!u.ok(linux.ioctl(@intCast(fd), u.BLKGETSIZE64, @intFromPtr(&size)))) size = if (u.statFd(@intCast(fd))) |s| s.size else 0;
    return .{ .fd = @intCast(fd), .size = size };
}

fn partTags(t: *Tags, s: Sys, low: bool) void {
    if (s.part == 0) return;
    const d = openDev(devPath(s.disk)) orelse return;
    defer _ = linux.close(d.fd);
    const p = partition(&d, s.part) orelse return;
    if (!low) {
        t.add("PARTLABEL", p.name);
        t.add("PARTUUID", p.id);
        t.add("PARTTYPE", p.typ);
        t.add("PARTFLAGS", p.flags);
        return;
    }
    t.add("PART_ENTRY_SCHEME", p.scheme);
    t.add("PART_ENTRY_NAME", p.name);
    t.add("PART_ENTRY_UUID", p.id);
    t.add("PART_ENTRY_TYPE", p.typ);
    t.add("PART_ENTRY_FLAGS", p.flags);
    t.num("PART_ENTRY_NUMBER", s.part);
    t.num("PART_ENTRY_OFFSET", p.first);
    t.num("PART_ENTRY_SIZE", p.count);
    t.add("PART_ENTRY_DISK", sysText(fmt("{s}/dev", .{s.disk})));
}

// ---------------------------------------------------------------- blkid
const plain_tags = [_]Str{ "SEC_TYPE", "LABEL_FATBOOT", "LABEL", "UUID", "UUID_SUB", "EXT_JOURNAL", "BLOCK_SIZE", "TYPE", "PARTLABEL", "PARTUUID", "PTUUID", "PTTYPE" };

/// Characters that are not printable, as cat -v shows them.
fn visible(o: *u.Vec(u8), s: Str, escape: Str) void {
    for (s) |c0| {
        var c = c0;
        if (c >= 128) {
            o.pushSlice("M-");
            c -= 128;
        }
        if (c < 32 or c == 127) {
            o.push('^');
            c ^= 64;
        } else if (std.mem.indexOfScalar(u8, escape, c) != null) o.push('\\');
        o.push(c);
    }
}
fn udevSafe(o: *u.Vec(u8), s: Str, encode: bool) void {
    for (s, 0..) |c, i| {
        if (encode) {
            if (std.ascii.isAlphanumeric(c) or c >= 128 or std.mem.indexOfScalar(u8, "#+-.:=@_/", c) != null) o.push(c) else o.pushSlice(fmt("\\x{x:0>2}", .{c}));
        } else if (std.ascii.isWhitespace(c)) {
            if (i == 0 or !std.ascii.isWhitespace(s[i - 1])) o.push('_');
        } else o.push(if (c < 32 or c == 127) '_' else c);
    }
}

const Style = enum { full, value, device, @"export", udev, json };
var shown: usize = 0;

fn printTags(dev: Str, t: *const Tags, style: Style, only: []const Str, raw: bool, low: bool) bool {
    var o = u.Vec(u8).init(u.alloc);
    var n: usize = 0;
    for (t.v.items) |x| {
        if (only.len > 0 and !eqlAny(x.k, only)) continue;
        n += 1;
        if (style == .device) break;
        switch (style) {
            .full => {
                if (n == 1) o.pushSlice(fmt("{s}:", .{dev}));
                o.pushSlice(fmt(" {s}=\"", .{x.k}));
                if (raw) o.pushSlice(x.v) else visible(&o, x.v, "\"\\");
                o.push('"');
            },
            .value => {
                o.pushSlice(x.v);
                o.push('\n');
            },
            .@"export" => {
                if (n == 1 and shown > 0) o.push('\n');
                if (n == 1) o.pushSlice(fmt("DEVNAME={s}\n", .{dev}));
                o.pushSlice(fmt("{s}=", .{x.k}));
                visible(&o, x.v, "\"\\'$`<> ");
                o.push('\n');
            },
            .udev => {
                if (n == 1 and shown > 0) o.push('\n');
                const pre: Str = if (std.mem.startsWith(u8, x.k, "PART_ENTRY_")) "ID_" else if (std.mem.startsWith(u8, x.k, "PT")) "ID_PART_TABLE_" else "ID_FS_";
                const k = if (std.mem.startsWith(u8, x.k, "PT")) x.k[2..] else x.k;
                o.pushSlice(fmt("{s}{s}=", .{ pre, k }));
                const both = eqlAny(x.k, &.{ "LABEL", "LABEL_FATBOOT", "UUID", "UUID_SUB", "PARTLABEL" });
                if (both) udevSafe(&o, x.v, false) else if (std.mem.endsWith(u8, x.k, "_ID") or eqlAny(x.k, &.{ "VERSION", "PART_ENTRY_NAME" })) udevSafe(&o, x.v, true) else o.pushSlice(x.v);
                o.push('\n');
                if (both) {
                    o.pushSlice(fmt("{s}{s}_ENC=", .{ pre, k }));
                    udevSafe(&o, x.v, true);
                    o.push('\n');
                }
            },
            .json => {
                o.pushSlice(if (n == 1) "{\n   \"" else ",\n   \"");
                for (x.k) |c| o.push(std.ascii.toLower(c));
                o.pushSlice("\": ");
                jsonText(&o, x.v);
            },
            .device => {},
        }
    }
    if (n == 0) {
        if (low and style == .full and t.v.items.len > 0) u.out("\n");
        if (low and style == .json) u.out("{\n\n}\n");
        return false;
    }
    if (style == .full) o.push('\n');
    if (style == .json) o.pushSlice("\n}\n");
    if (style == .device) o.pushSlice(fmt("{s}\n", .{dev}));
    shown += 1;
    u.out(o.items);
    return true;
}

/// Everything about one device. null: it cannot be read.
fn about(path: Str, low: bool, base: u64) ?Tags {
    const st = u.stat(path, true) orelse return null;
    var d = openDev(path) orelse return null;
    defer _ = linux.close(d.fd);
    d.base = base;
    var t = Tags.init();
    const found = fileSystem(&d, &t);
    const block = st.mode & 0o170000 == 0o060000;
    const s = if (block) sysOf(devMaj(st.rdev), devMin(st.rdev)) else null;
    if (!found and (s == null or s.?.part == 0)) _ = table(&d, &t);
    if (s) |x| partTags(&t, x, low);
    return t;
}

/// All devices that may hold something, in the order of the kernel.
fn allDevices() []const Str {
    var list = u.Vec(Str).init(u.alloc);
    for (blockTree()) |n| flatten(&list, n);
    return list.items;
}
fn flatten(list: *u.Vec(Str), n: *Node) void {
    for (list.items) |x| if (eql(u8, x, n.path)) return;
    list.push(n.path);
    for (n.kids.items) |k| flatten(list, k);
}

const blkid_help = "\nUsage:\n blkid --label <label> | --uuid <uuid>\n\n blkid [-dlV] [--output <format>] [--match-tag <tag>] [--match-token <token>] [<dev> ...]\n\n" ++
    " blkid -p [--match-tag <tag>] [--offset <offset>] [--output <format>] <dev> ...\n\nOptions:\n" ++
    " -c, --cache-file <file>    accepted; there is no cache\n -g, --garbage-collect      accepted; there is no cache\n -d, --no-encoding          don't encode non-printing characters\n" ++
    " -o, --output <format>      value, device, export, json or full; (default: full)\n -s, --match-tag <tag>      show specified tag(s) (default show all tags)\n" ++
    " -t, --match-token <token>  find device with a specific token (NAME=value pair)\n -l, --list-one             look up only first device with token specified by -t\n" ++
    " -L, --label <label>        convert LABEL to device name\n -U, --uuid <uuid>          convert UUID to device name\n -p, --probe                low-level superblocks probing\n" ++
    " -O, --offset <offset>      probe at the given offset\n -h, --help                 display this help\n -V, --version              display version\n";

pub fn blkid(args: []const Str) u8 {
    const opts = [_]g.Opt{
        .{ .name = "cache-file", .key = 'c', .arg = .req },  .{ .name = "no-encoding", .key = 'd' },          .{ .name = "garbage-collect", .key = 'g' },
        .{ .name = "output", .key = 'o', .arg = .req },      .{ .name = "match-tag", .key = 's', .arg = .req }, .{ .name = "match-token", .key = 't', .arg = .req },
        .{ .name = "list-one", .key = 'l' },                 .{ .name = "label", .key = 'L', .arg = .req },    .{ .name = "uuid", .key = 'U', .arg = .req },
        .{ .name = "probe", .key = 'p' },                    .{ .name = "offset", .key = 'O', .arg = .req },   .{ .name = "help", .key = 'h' },
        .{ .name = "version", .key = 'V' },                  .{ .name = "no-part-details", .key = 'D' },
    };
    var p = g.Parser.init("blkid", args, &opts);
    p.no_hint = true;
    var style = Style.full;
    var only = u.Vec(Str).init(u.alloc);
    var raw = false;
    var low = false;
    var one = false;
    var details = true;
    var base: u64 = 0;
    var token: ?Tag = null;
    while (p.next() catch return 4) |it| switch (it.key) {
        'd' => raw = true,
        'D' => details = false,
        'l' => one = true,
        'p' => low = true,
        's' => only.push(it.val.?),
        'o' => style = std.meta.stringToEnum(Style, it.val.?) orelse {
            u.errf("blkid: unsupported output format {s}\n", .{it.val.?});
            return 4;
        },
        'O' => base = @import("losetup.zig").parseSize(it.val.?) orelse {
            u.errf("blkid: invalid offset argument: '{s}'\n", .{it.val.?});
            return 4;
        },
        't' => {
            const i = std.mem.indexOfScalar(u8, it.val.?, '=') orelse {
                u.err("blkid: -t needs NAME=value pair\nTry 'blkid --help' for more information.\n");
                return 4;
            };
            token = .{ .k = it.val.?[0..i], .v = std.mem.trim(u8, it.val.?[i + 1 ..], "\"'") };
        },
        'L', 'U' => {
            token = .{ .k = if (it.key == 'L') "LABEL" else "UUID", .v = it.val.? };
            one = true;
            style = .device;
        },
        'h' => {
            u.out(blkid_help);
            return 0;
        },
        'V' => {
            u.out("blkid from util-linux 2.41.5  (libblkid 2.41.5, 16-Jun-2026)\n");
            return 0;
        },
        else => {},
    };
    const names = p.operands.items;
    if (low and names.len == 0) {
        u.err("blkid: The low-level probing mode requires a device\n");
        return 4;
    }
    var any = false;
    for (if (names.len > 0) names else allDevices()) |dev| {
        var t = about(dev, low, base) orelse {
            if (low and u.stat(dev, true) != null) u.errf("blkid: error: {s}: Permission denied\n", .{dev});
            continue;
        };
        if (names.len == 0 and t.get("TYPE").len == 0 and t.get("PARTUUID").len == 0) continue;
        if (token) |x| if (!eql(u8, t.get(x.k), x.v)) continue;
        if (!low or !details) {
            var k: usize = 0;
            for (t.v.items) |x| if (if (low) !std.mem.startsWith(u8, x.k, "PART_ENTRY_") else eqlAny(x.k, &plain_tags)) {
                t.v.items[k] = x;
                k += 1;
            };
            t.v.items.len = k;
        }
        // known, even if nothing of it was asked for
        const known = t.v.items.len > 0;
        _ = printTags(dev, &t, style, only.items, raw, low);
        if (known) any = true;
        if (!known and low) return 2;
        if (any and one) break;
    }
    return if (any) 0 else 2;
}

// ---------------------------------------------------------------- tables, as libsmartcols prints them
const Kind = enum { text, number, boolean, list };
const Col = struct { name: Str, right: bool = false, kind: Kind = .text, min: usize = 0 };
const Line = struct { cells: []const Str, kids: u.Vec(*Line), depth: Str = "" };
const Look = struct { cols: []const Col, tree: ?usize = null, heading: bool = true, mode: enum { table, raw, pairs, json } = .table, ascii: bool = false, shell: bool = false, name: Str = "" };

fn jsonText(o: *u.Vec(u8), s: Str) void {
    o.push('"');
    for (s) |c| switch (c) {
        '"', '\\' => {
            o.push('\\');
            o.push(c);
        },
        '\n' => o.pushSlice("\\n"),
        '\t' => o.pushSlice("\\t"),
        '\r' => o.pushSlice("\\r"),
        0...8, 11, 12, 14...31 => o.pushSlice(fmt("\\u{x:0>4}", .{c})),
        else => o.push(c),
    };
    o.push('"');
}
fn jsonLines(o: *u.Vec(u8), look: *const Look, lines: []const *Line, pad: usize) void {
    o.pushN(' ', pad);
    for (lines, 0..) |l, i| {
        if (i > 0) o.push(',');
        o.pushSlice("{\n");
        for (look.cols, 0..) |c, k| {
            if (k > 0) o.pushSlice(",\n");
            o.pushN(' ', pad + 3);
            o.push('"');
            for (c.name) |x| o.push(std.ascii.toLower(x));
            o.pushSlice("\": ");
            const v = std.mem.trim(u8, l.cells[k], if (c.kind == .list) "" else " ");
            switch (c.kind) {
                .list => if (v.len == 0) o.pushSlice("[]") else {
                    o.pushSlice("[\n");
                    o.pushN(' ', pad + 7);
                    var it = std.mem.splitScalar(u8, v, '\n');
                    var first = true;
                    while (it.next()) |x| {
                        if (!first) o.pushSlice(", ");
                        first = false;
                        if (x.len == 0) o.pushSlice("null") else jsonText(o, x);
                    }
                    o.push('\n');
                    o.pushN(' ', pad + 3);
                    o.push(']');
                },
                .boolean => o.pushSlice(if (v.len == 0 or v[0] == '0') "false" else "true"),
                .number => o.pushSlice(if (v.len == 0) "null" else v),
                .text => if (v.len == 0) o.pushSlice("null") else jsonText(o, v),
            }
        }
        if (l.kids.items.len > 0) {
            o.pushSlice(",\n");
            o.pushN(' ', pad + 3);
            o.pushSlice("\"children\": [\n");
            jsonLines(o, look, l.kids.items, pad + 6);
            o.push('\n');
            o.pushN(' ', pad + 3);
            o.push(']');
        }
        o.push('\n');
        o.pushN(' ', pad);
        o.push('}');
    }
}
fn width(s: Str) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const k = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const c: u21 = if (i + k <= s.len) std.unicode.utf8Decode(s[i .. i + k]) catch s[i] else s[i];
        n += if (c >= 0x1100 and (c <= 0x115f or (c >= 0x2e80 and c <= 0xa4cf) or (c >= 0xac00 and c <= 0xd7a3) or (c >= 0xf900 and c <= 0xfaff) or (c >= 0xfe30 and c <= 0xfe6f) or (c >= 0xff00 and c <= 0xff60) or c >= 0x1f300)) 2 else 1;
        i += k;
    }
    return n;
}
const Row = struct { line: *const Line, lead: Str, more: Str };
fn rowsOf(rows: *u.Vec(Row), look: *const Look, lines: []const *Line, before: Str, top: bool) void {
    for (lines, 0..) |l, i| {
        const last = i + 1 == lines.len;
        const a: Str = if (look.ascii) (if (last) "`-" else "|-") else (if (last) "└─" else "├─");
        const b: Str = if (last) "  " else if (look.ascii) "| " else "│ ";
        const on: Str = if (top or look.tree == null) "" else fmt("{s}{s}", .{ before, b });
        const kid: Str = if (l.kids.items.len == 0) "  " else if (look.ascii) "| " else "│ ";
        rows.push(.{ .line = l, .lead = if (top or look.tree == null) "" else fmt("{s}{s}", .{ before, a }), .more = fmt("{s}{s}", .{ on, kid }) });
        rowsOf(rows, look, l.kids.items, on, false);
    }
}
fn show(look: *const Look, lines: []const *Line) void {
    var o = u.Vec(u8).init(u.alloc);
    if (look.mode == .json) {
        if (lines.len > 0) {
            o.pushSlice(fmt("{{\n   \"{s}\": [\n", .{look.name}));
            jsonLines(&o, look, lines, 6);
            o.pushSlice("\n   ]\n}\n");
        } else o.pushSlice(fmt("{{\n   \"{s}\": [\n\n   ]\n}}\n", .{look.name}));
        return u.out(o.items);
    }
    if (lines.len == 0) return;
    var rows = u.Vec(Row).init(u.alloc);
    rowsOf(&rows, look, lines, "", true);
    var heads = u.Vec(Str).init(u.alloc);
    for (look.cols) |c| {
        const h = u.alloc.dupe(u8, c.name) catch "";
        if (look.shell) {
            for (@constCast(h)) |*x| {
                if (x.* == '%') x.* = 'P' else if (!std.ascii.isAlphanumeric(x.*)) x.* = '_';
            }
            heads.push(if (std.mem.endsWith(u8, c.name, "%")) fmt("{s}CT", .{h}) else h);
        } else heads.push(h);
    }
    if (look.mode != .table) {
        if (look.mode == .raw and look.heading) {
            for (heads.items, 0..) |h, k| {
                if (k > 0) o.push(' ');
                o.pushSlice(h);
            }
            o.push('\n');
        }
        for (rows.items) |r| {
            for (r.line.cells, 0..) |c0, k| {
                if (k > 0) o.push(' ');
                const c = if (eql(u8, look.cols[k].name, "MAJ:MIN")) std.mem.trim(u8, c0, " ") else c0;
                if (look.mode == .pairs) o.pushSlice(fmt("{s}=\"", .{heads.items[k]}));
                for (c) |x| {
                    const odd = x < 32 or x == 127 or x == '\\' or (if (look.mode == .raw) x == ' ' else x == '"' or x == '$' or x == '`');
                    if (odd) o.pushSlice(fmt("\\x{x:0>2}", .{x})) else o.push(x);
                }
                if (look.mode == .pairs) o.push('"');
            }
            o.push('\n');
        }
        return u.out(o.items);
    }
    const w = u.alloc.alloc(usize, look.cols.len) catch return;
    for (w, 0..) |*x, k| {
        x.* = 0;
        for (rows.items) |r| {
            var it = std.mem.splitScalar(u8, r.line.cells[k], '\n');
            while (it.next()) |c| x.* = @max(x.*, width(c) + if (look.tree == k) width(r.lead) else 0);
        }
        const head = if (look.heading) width(heads.items[k]) else 0;
        const least = look.cols[k].min;
        if (x.* < head) x.* = head else if (x.* > 0 and x.* < least and head < least) x.* = least;
    }
    const put = struct {
        fn f(out: *u.Vec(u8), c: Str, room: usize, right: bool, last: bool) void {
            const n = if (last and c.len == 0) 0 else room - @min(room, width(c));
            if (right) out.pushN(' ', n);
            out.pushSlice(c);
            if (!right and !last) out.pushN(' ', n);
            out.push(if (last) '\n' else ' ');
        }
    }.f;
    if (look.heading) for (heads.items, 0..) |h, k| put(&o, h, w[k], look.cols[k].right, k + 1 == w.len);
    for (rows.items) |r| {
        var high: usize = 1;
        for (r.line.cells) |c| high = @max(high, std.mem.count(u8, c, "\n") + 1);
        for (0..high) |y| for (r.line.cells, 0..) |cell, k| {
            var it = std.mem.splitScalar(u8, cell, '\n');
            for (0..y) |_| _ = it.next();
            var c: Str = it.next() orelse "";
            if (look.tree == k) c = if (y == 0) fmt("{s}{s}", .{ r.lead, c }) else r.more;
            put(&o, c, w[k], look.cols[k].right, k + 1 == w.len);
        };
    }
    u.out(o.items);
}
fn newLine(cells: []const Str) *Line {
    const l = u.alloc.create(Line) catch @panic("oom");
    l.* = .{ .cells = cells, .kids = u.Vec(*Line).init(u.alloc) };
    return l;
}
/// 1.5G, 200M: one digit after the point, rounded, as the tools of util-linux write it.
fn human(n: u64) Str {
    var e: u6 = 0;
    while (e < 60 and n >> e >= 1024) e += 10;
    var whole = n >> e;
    const rest = if (e == 0) 0 else n & ((@as(u64, 1) << e) - 1);
    var tenth = if (rest == 0) 0 else (@as(u64, @intCast(@as(u128, rest) * 1000 >> e)) + 50) / 100;
    if (tenth == 10) {
        whole += 1;
        tenth = 0;
    }
    const c = "BKMGTPE"[e / 10];
    return if (tenth == 0) fmt("{d}{c}", .{ whole, c }) else fmt("{d}.{d}{c}", .{ whole, tenth, c });
}
fn pickCols(tool: Str, known: []const Col, list: Str, defaults: Str) ?[]const Col {
    var out = u.Vec(Col).init(u.alloc);
    const plus = list.len > 0 and list[0] == '+';
    for ([_]Str{ if (plus) defaults else "", if (plus) list[1..] else list }) |part| {
        var it = std.mem.tokenizeScalar(u8, part, ',');
        next: while (it.next()) |n| {
            for (known) |c| if (std.ascii.eqlIgnoreCase(c.name, n)) {
                out.push(c);
                continue :next;
            };
            u.errf("{s}: unknown column: {s}\n", .{ tool, n });
            return null;
        }
    }
    return out.items;
}
fn colAt(cols: []const Col, name: Str) ?usize {
    for (cols, 0..) |c, k| if (eql(u8, c.name, name)) return k;
    return null;
}

// ---------------------------------------------------------------- lsblk
const Node = struct {
    sys: Str,
    disk: Str,
    part: u32,
    maj: u64,
    min: u64,
    path: Str,
    size: u64,
    parent: ?*Node = null,
    kids: u.Vec(*Node),
    tags: ?Tags = null,
};
var nodes: u.Vec(*Node) = undefined;

fn nodeAt(dir: Str) ?*Node {
    const sys = mnt.realpath(dir) orelse return null;
    for (nodes.items) |n| if (eql(u8, n.sys, sys)) return n;
    const dev = sysText(fmt("{s}/dev", .{sys}));
    const i = std.mem.indexOfScalar(u8, dev, ':') orelse return null;
    const part = sysNum(fmt("{s}/partition", .{sys}));
    const n = u.alloc.create(Node) catch return null;
    n.* = .{
        .sys = sys,
        .disk = if (part != null) u.dirname(sys) else sys,
        .part = @intCast(part orelse 0),
        .maj = std.fmt.parseInt(u64, dev[0..i], 10) catch 0,
        .min = std.fmt.parseInt(u64, dev[i + 1 ..], 10) catch 0,
        .path = devPath(sys),
        .size = (sysNum(fmt("{s}/size", .{sys})) orelse 0) *| 512,
        .kids = u.Vec(*Node).init(u.alloc),
    };
    nodes.push(n);
    return n;
}
fn byNumber(_: void, a: *Node, b: *Node) bool {
    return if (a.maj != b.maj) a.maj < b.maj else a.min < b.min;
}
fn adopt(n: *Node, dir: Str) void {
    const k = nodeAt(dir) orelse return;
    if (k == n) return;
    for (n.kids.items) |x| if (x == k) return;
    k.parent = k.parent orelse n;
    n.kids.push(k);
}
/// Disks with their partitions, and what lies on those.
fn blockTree() []*Node {
    nodes = u.Vec(*Node).init(u.alloc);
    var ents = u.Vec(u.DirEnt).init(u.alloc);
    _ = u.listDir("/sys/block", &ents);
    for (ents.items) |e| _ = nodeAt(fmt("/sys/block/{s}", .{e.name}));
    var i: usize = 0;
    while (i < nodes.items.len) : (i += 1) { // grows
        const n = nodes.items[i];
        if (n.part == 0) {
            var in = u.Vec(u.DirEnt).init(u.alloc);
            _ = u.listDir(n.sys, &in);
            for (in.items) |e| if (std.mem.startsWith(u8, e.name, u.basename(n.sys))) adopt(n, fmt("{s}/{s}", .{ n.sys, e.name }));
        }
        var on = u.Vec(u.DirEnt).init(u.alloc);
        _ = u.listDir(fmt("{s}/holders", .{n.sys}), &on);
        for (on.items) |e| if (e.name[0] != '.') adopt(n, fmt("{s}/holders/{s}", .{ n.sys, e.name }));
    }
    var top = u.Vec(*Node).init(u.alloc);
    for (nodes.items) |n| {
        u.sort(*Node, n.kids.items, {}, byNumber);
        if (n.parent == null) top.push(n);
    }
    u.sort(*Node, top.items, {}, byNumber);
    return top.items;
}

const lsblk_cols = [_]Col{
    .{ .name = "NAME" },                                       .{ .name = "KNAME" },
    .{ .name = "PATH" },                                       .{ .name = "PKNAME" },
    .{ .name = "MAJ:MIN" },                                    .{ .name = "MAJ", .min = 3 },
    .{ .name = "MIN", .min = 3 },                         .{ .name = "RM", .right = true, .kind = .boolean },
    .{ .name = "HOTPLUG", .right = true, .kind = .boolean },   .{ .name = "RO", .right = true, .kind = .boolean },
    .{ .name = "ROTA", .right = true, .kind = .boolean },      .{ .name = "SIZE", .right = true, .min = 5 },
    .{ .name = "START", .right = true, .kind = .number, .min = 5 },      .{ .name = "TYPE" },
    .{ .name = "MOUNTPOINT" },                                 .{ .name = "MOUNTPOINTS", .kind = .list },
    .{ .name = "FSTYPE" },                                     .{ .name = "FSVER" },
    .{ .name = "LABEL" },                                      .{ .name = "UUID", .min = 36 },
    .{ .name = "FSSIZE", .right = true, .min = 5 },                      .{ .name = "FSUSED", .right = true, .min = 5 },
    .{ .name = "FSAVAIL", .right = true, .min = 5 },                     .{ .name = "FSUSE%", .right = true },
    .{ .name = "PTUUID", .min = 36 },                                     .{ .name = "PTTYPE" },
    .{ .name = "PARTN", .right = true, .kind = .number, .min = 2 },      .{ .name = "PARTTYPE", .min = 36 },
    .{ .name = "PARTLABEL" },                                  .{ .name = "PARTUUID", .min = 36 },
    .{ .name = "PARTFLAGS", .min = 36 },                                  .{ .name = "MODEL" },
    .{ .name = "SERIAL" },                                     .{ .name = "VENDOR" },
    .{ .name = "REV", .right = true, .min = 4 },                         .{ .name = "TRAN", .min = 6 },
    .{ .name = "STATE", .min = 7 },                                      .{ .name = "LOG-SEC", .right = true, .kind = .number },
    .{ .name = "PHY-SEC", .right = true, .kind = .number },
};
const lsblk_default = "NAME,MAJ:MIN,RM,SIZE,RO,TYPE,MOUNTPOINTS";

var use_bytes = false;
var use_paths = false;
var bare_zero = false;
fn amount(n: u64) Str {
    if (bare_zero and n == 0) return "0";
    return if (use_bytes) fmt("{d}", .{n}) else human(n);
}

/// What udev found out, for those who may not read the device.
fn udevTags(n: *Node) Tags {
    var t = Tags.init();
    const d = mnt.readFile(fmt("/run/udev/data/b{d}:{d}", .{ n.maj, n.min })) orelse return t;
    const map = [_][2]Str{
        .{ "ID_FS_TYPE", "TYPE" },            .{ "ID_FS_VERSION", "VERSION" },        .{ "ID_FS_LABEL_ENC", "LABEL" },
        .{ "ID_FS_UUID_ENC", "UUID" },        .{ "ID_PART_TABLE_UUID", "PTUUID" },    .{ "ID_PART_TABLE_TYPE", "PTTYPE" },
        .{ "ID_PART_ENTRY_NAME", "PARTLABEL" }, .{ "ID_PART_ENTRY_UUID", "PARTUUID" }, .{ "ID_PART_ENTRY_TYPE", "PARTTYPE" },
        .{ "ID_PART_ENTRY_FLAGS", "PARTFLAGS" },
    };
    var it = std.mem.splitScalar(u8, d, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "E:")) continue;
        const i = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        for (map) |m| if (eql(u8, l[2..i], m[0])) t.add(m[1], mnt.unescapeX(l[i + 1 ..]));
    }
    return t;
}
fn udevValue(n: *Node, key: Str) ?Str {
    const d = mnt.readFile(fmt("/run/udev/data/b{d}:{d}", .{ n.maj, n.min })) orelse return null;
    const k = fmt("\nE:{s}=", .{key});
    const i = std.mem.indexOf(u8, d, k) orelse return null;
    return std.mem.sliceTo(d[i + k.len ..], '\n');
}
fn tagsOf(n: *Node) *const Tags {
    if (n.tags == null) {
        n.tags = about(n.path, false, 0) orelse udevTags(n);
        // the table of its disk, for a partition
        if (n.part != 0 and n.tags.?.get("PTTYPE").len == 0) {
            if (openDev(devPath(n.disk))) |d| {
                _ = table(&d, &n.tags.?);
                _ = linux.close(d.fd);
            }
        }
    }
    return &n.tags.?;
}
fn mountsOf(n: *Node) []const Str {
    var out = u.Vec(Str).init(u.alloc);
    const all = mounts();
    var i = all.len;
    while (i > 0) { // the newest first
        i -= 1;
        if (all[i].maj == n.maj and all[i].min == n.min) out.push(all[i].target);
    }
    if (mnt.readFile("/proc/swaps")) |d| {
        var it = std.mem.splitScalar(u8, d, '\n');
        while (it.next()) |l| {
            const name = std.mem.sliceTo(l, ' ');
            if (eql(u8, name, n.path) or eql(u8, name, fmt("/dev/{s}", .{u.basename(n.sys)}))) out.push("[SWAP]");
        }
    }
    return out.items;
}
fn nodeType(n: *Node) Str {
    if (n.part != 0) return "part";
    const base = u.basename(n.sys);
    if (std.mem.startsWith(u8, base, "dm-")) {
        const id = sysText(fmt("{s}/dm/uuid", .{n.sys}));
        const i = std.mem.indexOfScalar(u8, id, '-') orelse return "dm";
        const low = u.alloc.dupe(u8, id[0..i]) catch return "dm";
        for (low) |*c| c.* = std.ascii.toLower(c.*);
        return if (std.mem.startsWith(u8, low, "part")) "part" else low;
    }
    if (std.mem.startsWith(u8, base, "loop")) return "loop";
    if (std.mem.startsWith(u8, base, "md")) {
        const l = sysText(fmt("{s}/md/level", .{n.sys}));
        return if (l.len > 0) l else "md";
    }
    return switch (sysNum(fmt("{s}/device/type", .{n.sys})) orelse 0) {
        1 => "tape",
        4 => "worm",
        5 => "rom",
        7 => "mo-disk",
        else => "disk",
    };
}
/// Whether the port it is on says so ("removable"; the 0 or 1 of the disk itself is the column RM).
fn hotplug(n: *Node) bool {
    var dir: Str = n.disk;
    while (dir.len > "/sys/devices".len) : (dir = u.dirname(dir)) {
        if (eql(u8, sysText(fmt("{s}/removable", .{dir})), "removable")) return true;
    }
    return false;
}
fn lsblkCell(n: *Node, c: Str, parent: ?*Node, trim: bool) Str {
    const base = u.basename(n.path);
    if (eql(u8, c, "NAME")) return if (use_paths) n.path else base;
    if (eql(u8, c, "KNAME")) return if (use_paths) fmt("/dev/{s}", .{u.basename(n.sys)}) else u.basename(n.sys);
    if (eql(u8, c, "PATH")) return n.path;
    if (eql(u8, c, "PKNAME")) {
        const p = if (parent) |x| x.sys else if (n.part != 0) n.disk else return "";
        return if (use_paths) fmt("/dev/{s}", .{u.basename(p)}) else u.basename(p);
    }
    if (eql(u8, c, "MAJ:MIN")) return if (trim) fmt("{d}:{d}", .{ n.maj, n.min }) else fmt("{d: >3}:{d: <3}", .{ n.maj, n.min });
    if (eql(u8, c, "MAJ")) return fmt("{d}", .{n.maj});
    if (eql(u8, c, "MIN")) return fmt("{d}", .{n.min});
    if (eql(u8, c, "RM")) return if (sysNum(fmt("{s}/removable", .{n.disk})) == 1) "1" else "0";
    if (eql(u8, c, "HOTPLUG")) return if (hotplug(n)) "1" else "0";
    if (eql(u8, c, "RO")) return if (sysNum(fmt("{s}/ro", .{n.sys})) == 1) "1" else "0";
    if (eql(u8, c, "ROTA")) return sysText(fmt("{s}/queue/rotational", .{n.disk}));
    if (eql(u8, c, "SIZE")) return amount(n.size);
    if (eql(u8, c, "START")) return if (n.part != 0) sysText(fmt("{s}/start", .{n.sys})) else "";
    if (eql(u8, c, "TYPE")) return nodeType(n);
    if (eql(u8, c, "LOG-SEC")) return sysText(fmt("{s}/queue/logical_block_size", .{n.disk}));
    if (eql(u8, c, "PHY-SEC")) return sysText(fmt("{s}/queue/physical_block_size", .{n.disk}));
    if (eql(u8, c, "PARTN")) return if (n.part != 0) fmt("{d}", .{n.part}) else "";
    if (std.mem.startsWith(u8, c, "MOUNTPOINT")) {
        const m = mountsOf(n);
        if (m.len == 0) return "";
        if (c.len == 10) {
            for (m) |x| for (mounts()) |y| if (eql(u8, x, y.target) and y.maj == n.maj and y.min == n.min and eql(u8, y.root, "/")) return x;
            return m[0];
        }
        return std.mem.join(u.alloc, "\n", m) catch "";
    }
    if (std.mem.startsWith(u8, c, "FS") and !eqlAny(c, &.{ "FSTYPE", "FSVER" })) {
        const m = mountsOf(n);
        if (m.len == 0 or m[0][0] != '/') return "";
        return fsCell(m[0], if (eql(u8, c, "FSUSE%")) "USE%" else c[2..]);
    }
    if (n.part == 0) {
        for ([_]struct { Str, Str, []const Str }{
            .{ "MODEL", "model", &.{"ID_MODEL_ENC"} }, .{ "VENDOR", "vendor", &.{"ID_VENDOR_ENC"} }, .{ "REV", "rev", &.{"ID_REVISION"} },
            .{ "SERIAL", "serial", &.{ "ID_SCSI_SERIAL", "ID_SERIAL_SHORT" } }, .{ "STATE", "state", &.{} },
        }) |x| if (eql(u8, c, x[0])) {
            for (x[2]) |k| if (udevValue(n, k)) |v| return std.mem.trim(u8, mnt.unescapeX(v), " ");
            return sysText(fmt("{s}/device/{s}", .{ n.sys, x[1] }));
        };
        if (eql(u8, c, "TRAN")) {
            if (std.mem.startsWith(u8, base, "nvme")) return "nvme";
            if (std.mem.startsWith(u8, base, "mmcblk")) return "mmc";
            if (std.mem.indexOf(u8, n.sys, "/usb") != null) return "usb";
            if (std.mem.indexOf(u8, n.sys, "/ata") != null) return "sata";
            if (std.mem.indexOf(u8, n.sys, "/virtio") != null) return "virtio";
            return "";
        }
    }
    const t = tagsOf(n);
    if (eql(u8, c, "FSTYPE")) return t.get("TYPE");
    if (eql(u8, c, "FSVER")) return t.get("VERSION");
    if (eqlAny(c, &.{ "MODEL", "VENDOR", "REV", "STATE", "SERIAL", "TRAN" })) return "";
    return t.get(c);
}
fn lsblkLine(n: *Node, cols: []const Col, parent: ?*Node, deep: bool, flat: ?*u.Vec(*Line), trim: bool) *Line {
    const cells = u.alloc.alloc(Str, cols.len) catch @panic("oom");
    for (cols, 0..) |c, k| cells[k] = lsblkCell(n, c.name, parent, trim);
    const l = newLine(cells);
    if (flat) |f| f.push(l);
    if (deep) for (n.kids.items) |k| {
        const x = lsblkLine(k, cols, n, true, flat, trim);
        if (flat == null) l.kids.push(x);
    };
    return l;
}

const lsblk_help = "\nUsage:\n lsblk [options] [<device> ...]\n\nList information about block devices.\n\nOptions:\n" ++
    " -A, --noempty        don't print empty devices\n -J, --json           use JSON output format\n -P, --pairs          use key=\"value\" output format\n" ++
    " -T, --tree           use tree format output\n -a, --all            print all devices\n -b, --bytes          print SIZE in bytes instead of a human-readable format\n" ++
    " -d, --nodeps         don't print slaves or holders\n -e, --exclude <list> exclude devices by major number (default: RAM disks)\n -I, --include <list> show only devices with specified major numbers\n" ++
    " -f, --fs             output info about filesystems\n -i, --ascii          use ascii characters only\n -l, --list           use list format output\n" ++
    " -n, --noheadings     don't print headings\n -o, --output <list>  output columns (see --list-columns)\n -p, --paths          print complete device path\n" ++
    " -r, --raw            use raw output format\n -y, --shell          use column names that can be used as shell variables\n\n" ++
    " -H, --list-columns   list the available columns\n -h, --help           display this help\n -V, --version        display version\n";

fn listed(list: Str, maj: u64) bool {
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |x| if ((std.fmt.parseInt(u64, x, 10) catch continue) == maj) return true;
    return false;
}

pub fn lsblk(args: []const Str) u8 {
    const opts = [_]g.Opt{
        .{ .name = "noempty", .key = 'A' }, .{ .name = "json", .key = 'J' },                     .{ .name = "pairs", .key = 'P' },                .{ .name = "tree", .key = 'T' },
        .{ .name = "all", .key = 'a' },     .{ .name = "bytes", .key = 'b' },                    .{ .name = "nodeps", .key = 'd' },               .{ .name = "exclude", .key = 'e', .arg = .req },
        .{ .name = "fs", .key = 'f' },      .{ .name = "include", .key = 'I', .arg = .req },     .{ .name = "ascii", .key = 'i' },                .{ .name = "list", .key = 'l' },
        .{ .name = "noheadings", .key = 'n' }, .{ .name = "output", .key = 'o', .arg = .req },   .{ .name = "paths", .key = 'p' },                .{ .name = "raw", .key = 'r' },
        .{ .name = "shell", .key = 'y' },   .{ .name = "list-columns", .key = 'H' },             .{ .name = "help", .key = 'h' },                 .{ .name = "version", .key = 'V' },
        .{ .name = "properties-by", .key = 200, .arg = .req }, // accepted: always the device itself first
    };
    var p = g.Parser.init("lsblk", args, &opts);
    var look = Look{ .cols = &.{}, .name = "blockdevices", .ascii = !u.utf8Locale() };
    var want: Str = "";
    var defaults: Str = lsblk_default;
    var all = false;
    var noempty = false;
    var deep = true;
    var list = false;
    var tree = false;
    var exclude: Str = "1";
    var include: Str = "";
    while (p.next() catch return 1) |it| switch (it.key) {
        'A' => noempty = true,
        'J' => look.mode = .json,
        'P' => look.mode = .pairs,
        'T' => tree = true,
        'a' => all = true,
        'b' => use_bytes = true,
        'd' => deep = false,
        'e' => exclude = it.val.?,
        'I' => include = it.val.?,
        'f' => defaults = "NAME,FSTYPE,FSVER,LABEL,UUID,FSAVAIL,FSUSE%,MOUNTPOINTS",
        'i' => look.ascii = true,
        'l' => list = true,
        'n' => look.heading = false,
        'o' => want = it.val.?,
        'p' => use_paths = true,
        'r' => look.mode = .raw,
        'y' => look.shell = true,
        'H' => {
            for (lsblk_cols) |c| u.outf("{s}\n", .{c.name});
            return 0;
        },
        'h' => {
            u.out(lsblk_help);
            return 0;
        },
        'V' => {
            u.out("lsblk from util-linux 2.41.5\n");
            return 0;
        },
        else => {},
    };
    const cols = pickCols("lsblk", &lsblk_cols, if (want.len > 0) want else defaults, defaults) orelse return 1;
    if (use_bytes) for (@constCast(cols)) |*c| if (eqlAny(c.name, &.{ "SIZE", "FSSIZE", "FSUSED", "FSAVAIL" })) {
        c.kind = .number;
    };
    look.cols = cols;
    const nested = !list and deep and (tree or look.mode == .json or (look.mode == .table and colAt(cols, "NAME") != null));
    if (nested and look.mode == .table) look.tree = colAt(cols, "NAME") orelse 0;
    const top = blockTree();
    var lines = u.Vec(*Line).init(u.alloc);
    var ok: usize = 0;
    var bad: usize = 0;
    const trim = look.mode != .table;
    var chosen = u.Vec(*Node).init(u.alloc);
    if (p.operands.items.len > 0) {
        next: for (p.operands.items) |name| {
            const st = u.stat(name, true);
            if (st) |s| if (s.mode & 0o170000 == 0o060000) {
                for (nodes.items) |n| if (n.maj == devMaj(s.rdev) and n.min == devMin(s.rdev)) {
                    chosen.push(n);
                    ok += 1;
                    continue :next;
                };
            };
            u.errf("lsblk: {s}: not a block device\n", .{name});
            bad += 1;
        }
    } else for (top) |n| {
        if (!all and n.maj == 7 and n.size == 0) continue;
        if (noempty and n.size == 0) continue;
        if (include.len > 0) {
            if (!listed(include, n.maj)) continue;
        } else if (!all and listed(exclude, n.maj)) continue;
        chosen.push(n);
    }
    for (chosen.items) |n| {
        const l = lsblkLine(n, cols, null, deep, if (nested) null else &lines, trim);
        if (nested) lines.push(l);
    }
    if (!nested) { // a device on two others is listed once
        var k: usize = 0;
        if (colAt(cols, "NAME")) |c| {
            outer: for (lines.items) |l| {
                for (lines.items[0..k]) |x| if (eql(u8, x.cells[c], l.cells[c])) continue :outer;
                lines.items[k] = l;
                k += 1;
            }
            lines.items.len = k;
        }
    }
    if (bad == 0 or ok > 0) show(&look, lines.items);
    return if (bad == 0) 0 else if (ok == 0) 32 else 64;
}

// ---------------------------------------------------------------- findmnt
const Mount = struct { id: u32, parent: u32, maj: u32, min: u32, root: Str, target: Str, vfs: Str, fstype: Str, source: Str, sup: Str, opts: Str, prop: Str, opt: Str };
var mount_list: ?[]Mount = null;

fn mounts() []Mount {
    if (mount_list) |m| return m;
    var out = u.Vec(Mount).init(u.alloc);
    const d: Str = mnt.readFile("/proc/self/mountinfo") orelse "";
    const infos = mnt.readMountinfo();
    var it = std.mem.tokenizeScalar(u8, d, '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) {
        if (i >= infos.len) break;
        const m = infos[i];
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        const id = std.fmt.parseInt(u32, w.next() orelse "", 10) catch 0;
        const up = std.fmt.parseInt(u32, w.next() orelse "", 10) catch 0;
        for (0..4) |_| _ = w.next();
        var shared = false;
        var slave = false;
        var unbind = false;
        var fields = u.Vec(u8).init(u.alloc);
        while (w.next()) |x| {
            if (eql(u8, x, "-")) break;
            if (fields.items.len > 0) fields.push(' ');
            fields.pushSlice(x);
            if (std.mem.startsWith(u8, x, "shared:")) shared = true;
            if (std.mem.startsWith(u8, x, "master:")) slave = true;
            if (eql(u8, x, "unbindable")) unbind = true;
        }
        const prop: Str = if (shared and slave) "shared,slave" else if (shared) "shared" else if (slave) "private,slave" else if (unbind) "unbindable" else "private";
        out.push(.{ .id = id, .parent = up, .maj = m.maj, .min = m.min, .root = m.root, .target = m.target, .vfs = m.vfs, .fstype = m.fstype, .source = mnt.deviceName(m), .sup = m.sup, .opts = mnt.mergedOpts(m), .prop = prop, .opt = fields.items });
    }
    mount_list = out.items;
    return out.items;
}

const findmnt_cols = [_]Col{
    .{ .name = "SOURCE" },                 .{ .name = "TARGET" },              .{ .name = "FSTYPE" },                                .{ .name = "OPTIONS" },
    .{ .name = "VFS-OPTIONS" },            .{ .name = "FS-OPTIONS" },          .{ .name = "LABEL" },                                 .{ .name = "UUID", .min = 36 },
    .{ .name = "PARTLABEL" },              .{ .name = "PARTUUID", .min = 36 },            .{ .name = "MAJ:MIN" },                               .{ .name = "FSROOT" },
    .{ .name = "ID", .right = true, .kind = .number },                         .{ .name = "PARENT", .right = true, .kind = .number }, .{ .name = "PROPAGATION", .min = 10 },
    .{ .name = "SIZE", .right = true, .min = 5 },    .{ .name = "AVAIL", .right = true, .min = 5 }, .{ .name = "USED", .right = true, .min = 5 },                  .{ .name = "USE%", .right = true },
};
const findmnt_default = "TARGET,SOURCE,FSTYPE,OPTIONS";

fn fsCell(target: Str, c: Str) Str {
    const s = u.statfs(target) orelse return "";
    const bs: u64 = @intCast(if (s.frsize > 0) s.frsize else s.bsize);
    if (s.blocks == 0 and eql(u8, c, "USE%")) return "-";
    if (eql(u8, c, "SIZE")) return amount(s.blocks *| bs);
    if (eql(u8, c, "AVAIL")) return amount(s.bavail *| bs);
    if (eql(u8, c, "USED")) return amount((s.blocks - s.bfree) *| bs);
    return fmt("{d:.0}%", .{@as(f64, @floatFromInt(s.blocks - s.bfree)) * 100 / @as(f64, @floatFromInt(s.blocks))});
}
var no_root = false;
var padded = false;
fn findmntCell(m: *const Mount, c: Str) Str {
    if (eql(u8, c, "TARGET")) return m.target;
    if (eql(u8, c, "SOURCE")) return if (no_root or m.root.len == 0 or eql(u8, m.root, "/")) m.source else fmt("{s}[{s}]", .{ m.source, m.root });
    if (eql(u8, c, "FSTYPE")) return m.fstype;
    if (eql(u8, c, "OPTIONS")) return m.opts;
    if (eql(u8, c, "VFS-OPTIONS")) return m.vfs;
    if (eql(u8, c, "FS-OPTIONS")) return m.sup;
    if (eql(u8, c, "FSROOT")) return m.root;
    if (eql(u8, c, "PROPAGATION")) return m.prop;
    if (eql(u8, c, "MAJ:MIN")) return if (m.id == 0) "" else if (padded) fmt("{d: >3}:{d: <3}", .{ m.maj, m.min }) else fmt("{d}:{d}", .{ m.maj, m.min });
    if (eql(u8, c, "ID")) return if (m.id == 0) "" else fmt("{d}", .{m.id});
    if (eql(u8, c, "PARENT")) return if (m.id == 0) "" else fmt("{d}", .{m.parent});
    if (eqlAny(c, &.{ "SIZE", "AVAIL", "USED", "USE%" })) return fsCell(m.target, c);
    if (!std.mem.startsWith(u8, m.source, "/dev/")) return "";
    const t = about(m.source, false, 0) orelse return "";
    return t.get(c);
}
fn pseudo(m: *const Mount) bool {
    const d = mnt.readFile("/proc/filesystems") orelse return false;
    var it = std.mem.splitScalar(u8, d, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "nodev\t") and eql(u8, l[6..], m.fstype)) return !eqlAny(m.fstype, &.{ "nfs", "nfs4", "cifs", "smb3", "overlay", "9p", "fuse", "virtiofs", "btrfs" });
    return false;
}
fn sameSource(m: *const Mount, want: Str) bool {
    if (eql(u8, m.source, want)) return true;
    if (std.mem.indexOfScalar(u8, want, '=')) |i| {
        if (!eqlAny(want[0..i], &.{ "LABEL", "UUID", "PARTLABEL", "PARTUUID" })) return false;
        return std.ascii.eqlIgnoreCase(findmntCell(m, want[0..i]), std.mem.trim(u8, want[i + 1 ..], "\"'"));
    }
    if (want.len > 0 and std.ascii.isDigit(want[0])) return m.id != 0 and eql(u8, want, fmt("{d}:{d}", .{ m.maj, m.min }));
    if (std.mem.indexOfScalar(u8, want, '/') == null) return false;
    const st = u.stat(want, true) orelse return false;
    if (st.mode & 0o170000 == 0o060000 and m.id != 0) return m.maj == devMaj(st.rdev) and m.min == devMin(st.rdev);
    const a = mnt.realpath(want) orelse return false;
    return eql(u8, a, mnt.realpath(m.source) orelse m.source);
}
fn mountpointOf(list: []Mount, path: Str) ?*Mount {
    const real = mnt.realpath(path) orelse return null;
    var best: ?*Mount = null;
    for (list) |*m| {
        const t = m.target;
        const in = eql(u8, t, "/") or (std.mem.startsWith(u8, real, t) and (real.len == t.len or real[t.len] == '/'));
        if (in and (best == null or t.len >= best.?.target.len)) best = m;
    }
    return best;
}

fn mountLine(m: *const Mount, cols: []const Col) *Line {
    const cells = u.alloc.alloc(Str, cols.len) catch @panic("oom");
    for (cols, 0..) |c, k| cells[k] = findmntCell(m, c.name);
    return newLine(cells);
}
/// `m` and all below it; what was not asked for is left out, but not its children.
fn mountLines(all: []Mount, hit: []const *Mount, cols: []const Col, m: *Mount, out: *u.Vec(*Line)) void {
    var into = out;
    for (hit) |x| if (x == m) {
        const l = mountLine(m, cols);
        out.push(l);
        into = &l.kids;
        break;
    };
    for (all) |*k| if (k.parent == m.id and k != m) mountLines(all, hit, cols, k, into);
}

const findmnt_help = "\nUsage:\n findmnt [options]\n findmnt [options] <device> | <mountpoint>\n findmnt [options] <device> <mountpoint>\n findmnt [options] [--source <device>] [--target <path> | --mountpoint <dir>]\n\n" ++
    "Find a (mounted) filesystem.\n\nOptions:\n -s, --fstab            search in static table of filesystems\n -A, --all              disable all built-in filters, print all filesystems\n" ++
    " -f, --first-only       print the first found filesystem only\n -i, --invert           invert the sense of matching\n     --pseudo           print only pseudo-filesystems\n     --real             print only real filesystems\n" ++
    " -M, --mountpoint <dir> the mountpoint directory\n -R, --submounts        print all submounts for the matching filesystems\n" ++
    " -S, --source <string>  the device to mount (by name, maj:min, LABEL=, UUID=, PARTUUID=, PARTLABEL=)\n -T, --target <path>    the path to the filesystem to use\n" ++
    " -t, --types <list>     limit the set of filesystems by FS types\n -O, --options <list>   limit the set of filesystems by mount options\n\n" ++
    " -a, --ascii            use ASCII chars for tree formatting\n -b, --bytes            print sizes in bytes rather than in human readable format\n -D, --df               imitate the output of df(1)\n" ++
    " -J, --json             use JSON output format\n -l, --list             use list format output\n -n, --noheadings       don't print column headings\n" ++
    " -o, --output <list>    output columns (see --list-columns)\n -P, --pairs            use key=\"value\" output format\n -r, --raw              use raw output format\n" ++
    " -u, --notruncate       accepted; text is never truncated\n -v, --nofsroot         don't print [/dir] for bind or btrfs mounts\n -y, --shell            use column names to be usable as shell variable identifiers\n\n" ++
    " -H, --list-columns     list the available columns\n -h, --help             display this help\n -V, --version          display version\n";

pub fn findmnt(args: []const Str) u8 {
    const REAL = 200;
    const PSEUDO = 201;
    const TREE = 202;
    const opts = [_]g.Opt{
        .{ .name = "fstab", .key = 's' },                      .{ .name = "all", .key = 'A' },                     .{ .name = "first-only", .key = 'f' },             .{ .name = "invert", .key = 'i' },
        .{ .name = "real", .key = REAL },                      .{ .name = "pseudo", .key = PSEUDO },               .{ .name = "mountpoint", .key = 'M', .arg = .req }, .{ .name = "submounts", .key = 'R' },
        .{ .name = "source", .key = 'S', .arg = .req },        .{ .name = "target", .key = 'T', .arg = .req },     .{ .name = "types", .key = 't', .arg = .req },     .{ .name = "options", .key = 'O', .arg = .req },
        .{ .name = "ascii", .key = 'a' },                      .{ .name = "bytes", .key = 'b' },                   .{ .name = "df", .key = 'D' },                     .{ .name = "json", .key = 'J' },
        .{ .name = "list", .key = 'l' },                       .{ .name = "noheadings", .key = 'n' },              .{ .name = "output", .key = 'o', .arg = .req },    .{ .name = "pairs", .key = 'P' },
        .{ .name = "raw", .key = 'r' },                        .{ .name = "notruncate", .key = 'u' },              .{ .name = "nofsroot", .key = 'v' },               .{ .name = "shell", .key = 'y' },
        .{ .name = "list-columns", .key = 'H' },               .{ .name = "help", .key = 'h' },                    .{ .name = "version", .key = 'V' },                .{ .name = "", .key = 'k' },
        .{ .name = "mtab", .key = 'm' },                       .{ .name = "tree", .key = TREE },                   .{ .name = "canonicalize", .key = 'c' },
    };
    var p = g.Parser.init("findmnt", args, &opts);
    var look = Look{ .cols = &.{}, .name = "filesystems", .ascii = !u.utf8Locale() };
    var want: Str = "";
    var defaults: Str = findmnt_default;
    var source: ?Str = null;
    var target: ?Str = null;
    var point: ?Str = null;
    var types: ?Str = null;
    var having: ?Str = null;
    var fstab = false;
    var first = false;
    var invert = false;
    var real = false;
    var fake = false;
    var subs = false;
    var list = false;
    var tree = false;
    var df = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        's' => fstab = true,
        'f' => first = true,
        'i' => invert = true,
        REAL => real = true,
        PSEUDO => fake = true,
        TREE => tree = true,
        'M' => point = it.val,
        'R' => subs = true,
        'S' => source = it.val,
        'T' => target = it.val,
        't' => types = it.val,
        'O' => having = it.val,
        'a' => look.ascii = true,
        'b' => use_bytes = true,
        'D' => {
            df = true;
            defaults = "SOURCE,FSTYPE,SIZE,USED,AVAIL,USE%,TARGET";
        },
        'J' => look.mode = .json,
        'l' => list = true,
        'n' => look.heading = false,
        'o' => want = it.val.?,
        'P' => look.mode = .pairs,
        'r' => look.mode = .raw,
        'v' => no_root = true,
        'y' => look.shell = true,
        'H' => {
            for (findmnt_cols) |c| u.outf("{s}\n", .{c.name});
            return 0;
        },
        'h' => {
            u.out(findmnt_help);
            return 0;
        },
        'V' => {
            u.out("findmnt from util-linux 2.41.5\n");
            return 0;
        },
        else => {},
    };
    const cols = pickCols("findmnt", &findmnt_cols, if (want.len > 0) want else defaults, defaults) orelse return 1;
    if (use_bytes) for (@constCast(cols)) |*c| if (eqlAny(c.name, &.{ "SIZE", "AVAIL", "USED" })) {
        c.kind = .number;
    };
    look.cols = cols;
    const names = p.operands.items;
    if (names.len > 2 or (names.len > 0 and (source != null or target != null or point != null))) {
        u.err("findmnt: options --target and --source can't be used together with command line element that is not an option\n");
        return 1;
    }
    var all: []Mount = undefined;
    if (fstab) {
        var out = u.Vec(Mount).init(u.alloc);
        for (mnt.readFstab("/etc/fstab")) |f| out.push(.{ .id = 0, .parent = 0, .maj = 0, .min = 0, .root = "", .target = f.target, .vfs = "", .fstype = f.fstype, .source = f.source, .sup = "", .opts = f.opts, .prop = "", .opt = "" });
        all = out.items;
    } else all = mounts();
    var either: ?Str = null;
    if (names.len == 2) {
        source = names[0];
        point = names[1];
    } else if (names.len == 1) either = names[0];
    const narrow = source != null or target != null or point != null or either != null or first;
    const covering = if (target) |t| mountpointOf(all, t) else null;
    if (target != null and covering == null) return 1;
    const wanted_dir: ?Str = if (point orelse either) |d| mnt.realpath(d) orelse d else null;

    var hit = u.Vec(*Mount).init(u.alloc);
    const pick = struct {
        fn good(m: *Mount, ty: ?Str, hv: ?Str, src: ?Str, cov: ?*Mount, dir: ?Str) bool {
            if (ty) |t| if (!mnt.typeMatches(t, m.fstype)) return false;
            if (hv) |o| if (!mnt.optsMatch(o, m.opts)) return false;
            if (src) |s| if (!sameSource(m, s)) return false;
            if (cov) |c| if (!eql(u8, c.target, m.target) or c != m) return false;
            if (dir) |d| if (!eql(u8, d, m.target)) return false;
            return true;
        }
    }.good;
    // one word may name a device or a folder: the device first
    var as_source = false;
    if (either) |e| for (all) |*m| if (sameSource(m, e)) {
        as_source = true;
    };
    for (all) |*m| {
        if (df and want.len == 0 and !fstab and pseudo(m) and !eql(u8, m.fstype, "tmpfs") and !eql(u8, m.fstype, "devtmpfs")) continue;
        if (real and pseudo(m)) continue;
        if (fake and !pseudo(m)) continue;
        const ok = pick(m, types, having, if (as_source) either else source, covering, if (point != null or (either != null and !as_source)) wanted_dir else null);
        if (ok == invert) continue;
        hit.push(m);
    }
    if (first and hit.items.len > 1) hit.items.len = 1;
    if (hit.items.len == 0) return 1;
    if (subs) {
        var i: usize = 0;
        while (i < hit.items.len) : (i += 1) for (all) |*m| {
            if (m.parent != hit.items[i].id or m.id == m.parent) continue;
            for (hit.items) |x| {
                if (x == m) break;
            } else hit.push(m);
        };
    }
    const nested = !list and !fstab and !df and (subs or tree or !narrow) and (look.mode == .table or look.mode == .json or tree);
    if (nested and look.mode == .table) look.tree = colAt(cols, "TARGET");
    padded = look.mode == .table;
    bare_zero = true;
    var lines = u.Vec(*Line).init(u.alloc);
    if (nested) {
        for (all) |*m| {
            if (for (all) |*x| {
                if (x.id == m.parent and x != m) break false;
            } else true) mountLines(all, hit.items, cols, m, &lines);
        }
    } else for (hit.items) |m| lines.push(mountLine(m, cols));
    show(&look, lines.items);
    return 0;
}
