// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// mkfs.vfat / mkdosfs / mkfs.fat - FAT12/16/32 creation (dosfstools 4 style options)
// mke2fs / mkfs.ext2 / mkfs.ext4 - ext2 and ext4 creation (e2fsprogs style options)
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const g = @import("getopt.zig");

const boot16 = [_]u8{ 0x0e, 0x1f, 0xbe, 0x5b, 0x7c, 0xac, 0x22, 0xc0, 0x74, 0x0b, 0x56, 0xb4, 0x0e, 0xbb, 0x07, 0x00, 0xcd, 0x10, 0x5e, 0xeb, 0xf0, 0x32, 0xe4, 0xcd, 0x16, 0xcd, 0x19, 0xeb, 0xfe };
const boot32 = [_]u8{ 0x0e, 0x1f, 0xbe, 0x77, 0x7c, 0xac, 0x22, 0xc0, 0x74, 0x0b, 0x56, 0xb4, 0x0e, 0xbb, 0x07, 0x00, 0xcd, 0x10, 0x5e, 0xeb, 0xf0, 0x32, 0xe4, 0xcd, 0x16, 0xcd, 0x19, 0xeb, 0xfe };
const boot_msg = "This is not a bootable disk.  Please insert a bootable floppy and\r\npress any key to try again ... \r\n";

fn le16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}
fn le32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}

fn pwriteAll(fd: i32, data: []const u8, off: u64) bool {
    var done: usize = 0;
    while (done < data.len) {
        const r = linux.pwrite(fd, data.ptr + done, data.len - done, @intCast(off + done));
        if (u.errno(r) == .INTR) continue;
        if (!u.ok(r) or r == 0) return false;
        done += r;
    }
    return true;
}

fn zeroRange(fd: i32, off: u64, len: u64) bool {
    var buf: [65536]u8 = @splat(0);
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(buf.len, len - done));
        if (!pwriteAll(fd, buf[0..n], off + done)) return false;
        done += n;
    }
    return true;
}

fn dosTime() struct { time: u16, date: u16 } {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const secs: i64 = @intCast(ts.sec);
    const days = @divFloor(secs, 86400);
    const sod = @mod(secs, 86400);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    const t: u16 = @intCast((@divFloor(sod, 3600) << 11) | (@divFloor(@mod(sod, 3600), 60) << 5) | @divFloor(@mod(sod, 60), 2));
    const dt: u16 = @intCast(((y - 1980) << 9) | (m << 5) | d);
    return .{ .time = t, .date = dt };
}

fn mkfsLabel(s: []const u8) ?[11]u8 {
    var out: [11]u8 = @splat(' ');
    if (s.len > 11) return null;
    for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
    return out;
}

pub fn mkfsVfat(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "", .key = 'a' }, .{ .name = "", .key = 'A' }, .{ .name = "", .key = 'b', .arg = .req },
        .{ .name = "", .key = 'c' }, .{ .name = "", .key = 'C' }, .{ .name = "", .key = 'D', .arg = .req },
        .{ .name = "", .key = 'f', .arg = .req }, .{ .name = "", .key = 'F', .arg = .req }, .{ .name = "", .key = 'g', .arg = .req },
        .{ .name = "", .key = 'h', .arg = .req }, .{ .name = "", .key = 'i', .arg = .req }, .{ .name = "", .key = 'I' },
        .{ .name = "", .key = 'l', .arg = .req }, .{ .name = "", .key = 'm', .arg = .req }, .{ .name = "", .key = 'M', .arg = .req },
        .{ .name = "", .key = 'n', .arg = .req }, .{ .name = "", .key = 'r', .arg = .req }, .{ .name = "", .key = 'R', .arg = .req },
        .{ .name = "", .key = 's', .arg = .req }, .{ .name = "", .key = 'S', .arg = .req }, .{ .name = "", .key = 'v' },
        .{ .name = "mbr", .key = 200, .arg = .opt }, .{ .name = "codepage", .key = 201, .arg = .req }, .{ .name = "variant", .key = 202, .arg = .req },
        .{ .name = "invariant", .key = 203 }, .{ .name = "help", .key = 204 },
    };
    var p = g.Parser.init("mkfs.fat", args, &opts);
    var label: []const u8 = "";
    var nfats: u32 = 2;
    var fat_bits: u32 = 0;
    var vol_id: ?u32 = null;
    var spc_user: u32 = 0;
    var sector_size: u32 = 0;
    var root_entries_user: u32 = 0;
    var res_user: u32 = 0;
    var media: u8 = 0xf8;
    var create = false;
    var verbose = false;
    var drive: u8 = 0x80;
    var hidden: u32 = 0;
    while (p.next() catch return 1) |it| {
        switch (it.key) {
            'n' => label = it.val.?,
            'f' => nfats = std.fmt.parseInt(u32, it.val.?, 10) catch 2,
            'F' => {
                fat_bits = std.fmt.parseInt(u32, it.val.?, 10) catch 0;
                if (fat_bits != 12 and fat_bits != 16 and fat_bits != 32) {
                    u.errf("mkfs.fat: FAT size must be 12, 16 or 32, not {s}\n", .{it.val.?});
                    return 1;
                }
            },
            'i' => vol_id = std.fmt.parseInt(u32, it.val.?, 16) catch {
                u.errf("mkfs.fat: Volume ID must be a hexadecimal number\n", .{});
                return 1;
            },
            's' => {
                spc_user = std.fmt.parseInt(u32, it.val.?, 10) catch 0;
                if (spc_user == 0 or spc_user > 128 or (spc_user & (spc_user - 1)) != 0) {
                    u.errf("mkfs.fat: sectors per cluster must be a power of 2 (1..128), not {s}\n", .{it.val.?});
                    return 1;
                }
            },
            'S' => {
                sector_size = std.fmt.parseInt(u32, it.val.?, 10) catch 0;
                if (sector_size < 512 or (sector_size & (sector_size - 1)) != 0) {
                    u.errf("mkfs.fat: sector size must be a power of 2 and at least 512, not {s}\n", .{it.val.?});
                    return 1;
                }
            },
            'r' => root_entries_user = std.fmt.parseInt(u32, it.val.?, 10) catch 0,
            'R' => res_user = std.fmt.parseInt(u32, it.val.?, 10) catch 0,
            'M' => media = @intCast(std.fmt.parseInt(u32, it.val.?, 0) catch 0xf8),
            'D' => drive = @intCast(std.fmt.parseInt(u32, it.val.?, 0) catch 0x80),
            'h' => hidden = std.fmt.parseInt(u32, it.val.?, 0) catch 0,
            'C' => create = true,
            'v' => verbose = true,
            204 => {
                u.out("Usage: mkfs.fat [OPTIONS] TARGET [BLOCKS]\nCreate FAT filesystem in TARGET, which can be a block device or file. Use only\nup to BLOCKS 1024 byte blocks if specified. With the -C option, file TARGET will be\ncreated with a size of 1024 bytes times BLOCKS, which must be specified.\n");
                return 0;
            },
            else => {},
        }
    }
    const ops = p.operands.items;
    if (ops.len == 0) {
        u.err("Usage: mkfs.fat [OPTIONS] TARGET [BLOCKS]\n");
        return 1;
    }
    u.err("mkfs.fat 4.2 (2021-01-31)\n");
    const target = ops[0];
    var blocks_arg: ?u64 = null;
    if (ops.len > 1) blocks_arg = std.fmt.parseInt(u64, ops[1], 10) catch {
        u.errf("mkfs.fat: Bad block count {s}\n", .{ops[1]});
        return 1;
    };
    const ss: u32 = if (sector_size != 0) sector_size else 512;
    if (create) {
        const b = blocks_arg orelse {
            u.err("mkfs.fat: For -C, the block count must be given\n");
            return 1;
        };
        const rc = linux.open(u.zstr(target), .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o666);
        if (!u.ok(rc)) {
            u.errf("mkfs.fat: unable to create {s}\n", .{target});
            return 1;
        }
        _ = linux.ftruncate(@intCast(rc), @intCast(b * 1024));
        _ = linux.close(@intCast(rc));
    }
    const frc = linux.open(u.zstr(target), .{ .ACCMODE = .RDWR }, 0);
    if (!u.ok(frc)) {
        u.errf("mkfs.fat: unable to open {s}: {s}\n", .{ target, u.strerr(u.errno(frc)) });
        return 1;
    }
    const fd: i32 = @intCast(frc);
    defer _ = linux.close(fd);
    var size_bytes: u64 = 0;
    if (u.statFd(fd)) |st| {
        if (st.mode & linux.S.IFMT == linux.S.IFBLK) {
            var sz: u64 = 0;
            _ = linux.ioctl(fd, 0x80081272, @intFromPtr(&sz));
            size_bytes = sz;
        } else size_bytes = st.size;
    }
    if (blocks_arg) |b| if (b * 1024 < size_bytes or size_bytes == 0) {
        size_bytes = b * 1024;
    };
    const total_sectors: u64 = size_bytes / ss;
    if (total_sectors < 16) {
        u.errf("mkfs.fat: Block count too small\n", .{});
        return 1;
    }
    // --- geometry
    var res: u32 = if (res_user != 0) res_user else 1;
    var root_entries: u32 = if (root_entries_user != 0) root_entries_user else 512;
    var spc: u32 = spc_user;
    var bits = fat_bits;
    var fatsz: u32 = 0;
    var clusters: u64 = 0;
    const candidates = [_]u32{ 12, 16, 32 };
    for (candidates) |cb| {
        if (bits != 0 and cb != bits) continue;
        const c32 = cb == 32;
        const rs: u32 = if (c32) (if (res_user != 0) res_user else 32) else res;
        const re: u32 = if (c32) 0 else root_entries;
        const root_secs: u32 = (re * 32 + ss - 1) / ss;
        var s_try: u32 = spc_user;
        if (s_try == 0) {
            if (c32) {
                const gib = size_bytes >> 30;
                s_try = if (gib < 8) 8 else if (gib < 16) 16 else if (gib < 32) 32 else 64;
            } else s_try = 4;
            if (ss > 512) s_try = @max(1, s_try * 512 / ss);
        }
        var cl: u64 = 0;
        var fs: u32 = 1;
        while (true) {
            var it: u32 = 0;
            while (it < 64) : (it += 1) {
                if (total_sectors < rs + root_secs + @as(u64, nfats) * fs) break;
                const data = total_sectors - rs - root_secs - @as(u64, nfats) * fs;
                cl = data / s_try;
                const need_bytes: u64 = switch (cb) {
                    12 => ((cl + 2) * 3 + 1) / 2,
                    16 => (cl + 2) * 2,
                    else => (cl + 2) * 4,
                };
                const need: u32 = @intCast((need_bytes + ss - 1) / ss);
                if (need <= fs) break;
                fs = need;
            }
            const limit: u64 = if (cb == 12) 4084 else if (cb == 16) 65524 else std.math.maxInt(u32);
            if (cl > limit and spc_user == 0 and cb == 16 and s_try < 8 * 512 / ss) {
                s_try *= 2;
                fs = 1;
                continue;
            }
            break;
        }
        const fits = switch (cb) {
            12 => cl <= 4084,
            16 => cl >= 4085 and cl <= 65524 and (spc_user != 0 or s_try <= 8 * 512 / ss),
            else => cl >= 65525,
        };
        if (bits == 0 and !fits and cb != 32) continue;
        bits = cb;
        spc = s_try;
        fatsz = fs;
        clusters = cl;
        res = rs;
        root_entries = re;
        break;
    }
    if (bits == 0) {
        u.err("mkfs.fat: unable to select a FAT type for this size\n");
        return 1;
    }
    if (bits == 12 and clusters > 4084) {
        u.err("mkfs.fat: Too many clusters for the requested FAT12 size\n");
        return 1;
    }
    if (bits == 16 and (clusters > 65524 or clusters < 4085)) {
        if (fat_bits == 16) u.errf("mkfs.fat: WARNING: Number of clusters for 16 bit FAT is {s} ({d})\n", .{ if (clusters < 4085) "too small" else "too big", clusters });
    }
    if (bits == 32 and clusters < 65525 and fat_bits == 32) {
        u.errf("mkfs.fat: WARNING: Not enough clusters for a 32 bit FAT!\n", .{});
    }
    const is32 = bits == 32;
    const root_secs: u32 = if (is32) 0 else (root_entries * 32 + ss - 1) / ss;
    if (is32) root_entries = 0;
    const id: u32 = vol_id orelse blk: {
        var r: u32 = 0;
        _ = linux.getrandom(@ptrCast(&r), 4, 0);
        break :blk r;
    };
    // --- boot sector
    var bs: [4096]u8 = @splat(0);
    const boot = bs[0..ss];
    boot[0] = 0xeb;
    boot[1] = if (is32) 0x58 else 0x3c;
    boot[2] = 0x90;
    @memcpy(boot[3..11], "mkfs.fat");
    le16(boot, 11, @intCast(ss));
    boot[13] = @intCast(spc);
    le16(boot, 14, @intCast(res));
    boot[16] = @intCast(nfats);
    le16(boot, 17, @intCast(root_entries));
    if (total_sectors < 65536 and !is32) le16(boot, 19, @intCast(total_sectors));
    boot[21] = media;
    if (!is32) le16(boot, 22, @intCast(fatsz));
    // fake CHS geometry
    var spt: u32 = if (total_sectors <= 4096) 16 else if (total_sectors <= 524288) 32 else 63;
    var heads: u32 = 2;
    while (heads < 255 and total_sectors / (heads * spt) > 1024) heads *= 2;
    if (heads > 255) heads = 255;
    if (spt == 0) spt = 1;
    le16(boot, 24, @intCast(spt));
    le16(boot, 26, @intCast(heads));
    le32(boot, 28, hidden);
    if (total_sectors >= 65536 or is32) le32(boot, 32, @intCast(total_sectors));
    const lab = mkfsLabel(label) orelse {
        u.err("mkfs.fat: Label can be no longer than 11 characters\n");
        return 1;
    };
    const lab_arr: [11]u8 = if (label.len == 0) "NO NAME    ".* else lab;
    const fs_name: *const [8]u8 = switch (bits) {
        12 => "FAT12   ",
        16 => "FAT16   ",
        else => "FAT32   ",
    };
    if (is32) {
        le32(boot, 36, fatsz);
        le16(boot, 40, 0);
        le16(boot, 42, 0);
        le32(boot, 44, 2);
        le16(boot, 48, 1);
        le16(boot, 50, 6);
        boot[64] = drive;
        boot[66] = 0x29;
        le32(boot, 67, id);
        @memcpy(boot[71..82], &lab_arr);
        @memcpy(boot[82..90], fs_name);
        @memcpy(boot[90 .. 90 + boot32.len], &boot32);
        @memcpy(boot[0x77 .. 0x77 + boot_msg.len], boot_msg);
    } else {
        boot[36] = drive;
        boot[38] = 0x29;
        le32(boot, 39, id);
        @memcpy(boot[43..54], &lab_arr);
        @memcpy(boot[54..62], fs_name);
        @memcpy(boot[62 .. 62 + boot16.len], &boot16);
        @memcpy(boot[0x5b .. 0x5b + boot_msg.len], boot_msg);
    }
    boot[510] = 0x55;
    boot[511] = 0xaa;
    if (ss > 512) {
        boot[ss - 2] = 0x55;
        boot[ss - 1] = 0xaa;
    }
    const total_bytes = total_sectors * ss;
    _ = total_bytes;
    if (verbose) {
        u.errf("{s} has {d} head{s} and {d} sector{s} per track,\nhidden sectors 0x{x:0>4};\nlogical sector size is {d},\nusing 0x{x:0>2} media descriptor, with {d} sectors;\nfile system has {d} {d}-bit FAT{s} and {d} sector{s} per cluster.\nFAT size is {d} sector{s}, and provides {d} cluster{s}.\nThere {s} {d} reserved sector{s}.\n", .{
            target, heads, if (heads == 1) "" else "s", spt, if (spt == 1) "" else "s", hidden, ss, media, total_sectors, nfats, bits, if (nfats == 1) "" else "s", spc, if (spc == 1) "" else "s", fatsz, if (fatsz == 1) "" else "s", clusters, if (clusters == 1) "" else "s", if (res == 1) "is" else "are", res, if (res == 1) "" else "s",
        });
        if (!is32) u.errf("Root directory contains {d} slots and uses {d} sectors.\n", .{ root_entries, root_secs });
        u.errf("Volume ID is {x:0>8}, volume label {s}.\n", .{ id, lab_arr });
    }
    // --- write everything
    const fat_start: u64 = @as(u64, res) * ss;
    if (!zeroRange(fd, 0, fat_start + @as(u64, nfats) * fatsz * ss + @as(u64, root_secs) * ss + (if (is32) @as(u64, spc) * ss else 0))) {
        u.errf("mkfs.fat: write error: {s}\n", .{u.strerr(.IO)});
        return 1;
    }
    if (!pwriteAll(fd, boot, 0)) return 1;
    if (is32) {
        var fi: [4096]u8 = @splat(0);
        const f = fi[0..ss];
        le32(f, 0, 0x41615252);
        le32(f, 484, 0x61417272);
        le32(f, 488, @intCast(clusters - 1));
        le32(f, 492, 2);
        f[510] = 0x55;
        f[511] = 0xaa;
        _ = pwriteAll(fd, f, ss);
        _ = pwriteAll(fd, boot, 6 * @as(u64, ss));
        _ = pwriteAll(fd, f, 7 * @as(u64, ss));
    }
    // FATs
    var first: [16]u8 = @splat(0);
    var flen: usize = 0;
    switch (bits) {
        12 => {
            first[0] = media;
            first[1] = 0xff;
            first[2] = 0xff;
            flen = 3;
        },
        16 => {
            first[0] = media;
            first[1] = 0xff;
            first[2] = 0xff;
            first[3] = 0xff;
            flen = 4;
        },
        else => {
            first[0] = media;
            first[1] = 0xff;
            first[2] = 0xff;
            first[3] = 0x0f;
            @memset(first[4..8], 0xff);
            first[8] = 0xff;
            first[9] = 0xff;
            first[10] = 0xff;
            first[11] = 0x0f;
            flen = 12;
        },
    }
    var k: u32 = 0;
    while (k < nfats) : (k += 1) _ = pwriteAll(fd, first[0..flen], fat_start + @as(u64, k) * fatsz * ss);
    // volume label entry in the root directory
    const root_off: u64 = if (is32) fat_start + @as(u64, nfats) * fatsz * ss else fat_start + @as(u64, nfats) * fatsz * ss;
    if (label.len > 0) {
        var de: [32]u8 = @splat(0);
        @memcpy(de[0..11], &lab_arr);
        de[11] = 0x08;
        const dt = dosTime();
        le16(&de, 22, dt.time);
        le16(&de, 24, dt.date);
        _ = pwriteAll(fd, &de, root_off);
    }
    _ = linux.fsync(fd);
    return 0;
}

// ===================== mke2fs (ext2, ext4) =====================

const Compat = struct {
    const has_journal = 0x4;
    const ext_attr = 0x8;
    const dir_index = 0x20;
};
const Incompat = struct {
    const filetype = 0x2;
    const extents = 0x40;
    const bit64 = 0x80;
    const flex_bg = 0x200;
};
const RoCompat = struct {
    const sparse_super = 0x1;
    const large_file = 0x2;
    const huge_file = 0x8;
    const dir_nlink = 0x20;
    const extra_isize = 0x40;
    const metadata_csum = 0x400;
};

const ExtFeatures = struct {
    compat: u32 = 0,
    incompat: u32 = Incompat.filetype,
    ro: u32 = RoCompat.sparse_super,

    const ext4 = ExtFeatures{
        .compat = Compat.has_journal | Compat.ext_attr | Compat.dir_index,
        .incompat = Incompat.filetype | Incompat.extents | Incompat.bit64 | Incompat.flex_bg,
        .ro = RoCompat.sparse_super | RoCompat.large_file | RoCompat.huge_file | RoCompat.dir_nlink | RoCompat.extra_isize | RoCompat.metadata_csum,
    };
    const Word = enum { compat, incompat, ro };
    // `fixed` features are part of what this program writes and cannot be left out
    const names = [_]struct { name: []const u8, word: Word, bit: u32, fixed: bool = false }{
        .{ .name = "has_journal", .word = .compat, .bit = Compat.has_journal },
        .{ .name = "ext_attr", .word = .compat, .bit = Compat.ext_attr },
        .{ .name = "dir_index", .word = .compat, .bit = Compat.dir_index },
        .{ .name = "filetype", .word = .incompat, .bit = Incompat.filetype, .fixed = true },
        .{ .name = "extent", .word = .incompat, .bit = Incompat.extents, .fixed = true },
        .{ .name = "extents", .word = .incompat, .bit = Incompat.extents, .fixed = true },
        .{ .name = "64bit", .word = .incompat, .bit = Incompat.bit64 },
        .{ .name = "flex_bg", .word = .incompat, .bit = Incompat.flex_bg },
        .{ .name = "sparse_super", .word = .ro, .bit = RoCompat.sparse_super, .fixed = true },
        .{ .name = "large_file", .word = .ro, .bit = RoCompat.large_file },
        .{ .name = "huge_file", .word = .ro, .bit = RoCompat.huge_file },
        .{ .name = "dir_nlink", .word = .ro, .bit = RoCompat.dir_nlink },
        .{ .name = "extra_isize", .word = .ro, .bit = RoCompat.extra_isize, .fixed = true },
        .{ .name = "metadata_csum", .word = .ro, .bit = RoCompat.metadata_csum },
    };
    /// Apply an ext4 `-O` list. Leaving out something this program never writes is fine; asking for it is not.
    fn apply(self: *ExtFeatures, list: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, list, ", ");
        next: while (it.next()) |word| {
            const off = word[0] == '^';
            const name = if (off) word[1..] else word;
            for (names) |f| if (std.mem.eql(u8, f.name, name)) {
                if (off and f.fixed) break;
                const field = switch (f.word) {
                    .compat => &self.compat,
                    .incompat => &self.incompat,
                    .ro => &self.ro,
                };
                if (off) field.* &= ~f.bit else field.* |= f.bit;
                continue :next;
            };
            const absent = [_][]const u8{ "resize_inode", "orphan_file", "metadata_csum_seed", "uninit_bg", "bigalloc", "casefold", "ea_inode", "encrypt", "fast_commit", "inline_data", "large_dir", "meta_bg", "mmp", "project", "quota", "sparse_super2", "stable_inodes", "verity" };
            if (off) for (absent) |a| if (std.mem.eql(u8, a, name)) continue :next;
            u.errf("mke2fs: feature not supported for ext4: {s}\n", .{word});
            return false;
        }
        return true;
    }
};

fn isPow(n: u32, b: u32) bool {
    var v: u64 = b;
    while (v < n) v *= b;
    return v == n;
}

fn hasBackup(group: u32) bool {
    if (group <= 1) return true;
    return isPow(group, 3) or isPow(group, 5) or isPow(group, 7);
}

/// Set the bits `from`..`to`.
fn setBits(buf: []u8, from: usize, to: usize) void {
    var bit = from;
    while (bit < to) {
        if (bit % 8 == 0 and to - bit >= 8) {
            const bytes = (to - bit) / 8;
            @memset(buf[bit / 8 ..][0..bytes], 0xff);
            bit += bytes * 8;
        } else {
            buf[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
            bit += 1;
        }
    }
}

const crc32c_table = blk: {
    @setEvalBranchQuota(5000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0x82f63b78 else c >> 1;
        e.* = c;
    }
    break :blk t;
};
/// CRC-32C without the final inversion, as ext4 chains it.
fn crc32c(seed: u32, data: []const u8) u32 {
    var c = seed;
    for (data) |b| c = (c >> 8) ^ crc32c_table[@as(u8, @truncate(c)) ^ b];
    return c;
}
fn crc32cInt(seed: u32, v: u32) u32 {
    var b: [4]u8 = undefined;
    le32(&b, 0, v);
    return crc32c(seed, &b);
}

const Run = struct { start: u64, len: u64 };

fn pushRun(runs: *u.Vec(Run), start: u64, len: u64) void {
    if (runs.items.len > 0) {
        const last = &runs.items[runs.items.len - 1];
        if (last.start + last.len == start) {
            last.len += len;
            return;
        }
    }
    runs.push(.{ .start = start, .len = len });
}

/// The file system being made: geometry, and the device it goes to. The first failed write is remembered.
const Ext = struct {
    fd: i32,
    f: ExtFeatures,
    bsize: u32,
    isize_: u32,
    blocks: u64 = 0,
    first_data: u32 = 0,
    bpg: u32 = 0,
    ipg: u32 = 0,
    groups: u32 = 0,
    gdt_blocks: u32 = 0,
    itable_blocks: u32 = 0,
    seed: u32 = 0, // checksum of the UUID, start of every other checksum
    now: u32 = 0,
    failed: ?linux.E = null,
    used: u.Vec(Run), // allocated blocks in ascending order

    fn has(self: *const Ext, comptime word: ExtFeatures.Word, bit: u32) bool {
        return @field(self.f, @tagName(word)) & bit != 0;
    }
    fn csum(self: *const Ext) bool {
        return self.has(.ro, RoCompat.metadata_csum);
    }
    fn groupStart(self: *const Ext, group: u32) u64 {
        return self.first_data + @as(u64, group) * self.bpg;
    }
    fn groupBlocks(self: *const Ext, group: u32) u32 {
        return @intCast(@min(self.bpg, self.blocks - self.groupStart(group)));
    }
    /// Super block and descriptors at the start of a group.
    fn prefix(self: *const Ext, group: u32) u32 {
        return if (hasBackup(group)) 1 + self.gdt_blocks else 0;
    }
    fn write(self: *Ext, data: []const u8, off: u64) void {
        if (self.failed != null) return;
        var done: usize = 0;
        while (done < data.len) {
            const r = linux.pwrite(self.fd, data.ptr + done, data.len - done, @intCast(off + done));
            if (u.errno(r) == .INTR) continue;
            if (!u.ok(r) or r == 0) {
                self.failed = if (u.ok(r)) .NOSPC else u.errno(r);
                return;
            }
            done += r;
        }
    }
    fn zero(self: *Ext, off: u64, len: u64) void {
        if (self.failed != null or len == 0) return;
        // PUNCH_HOLE | KEEP_SIZE: a sparse file stays sparse, a disk may do it without the data transfer
        if (u.ok(linux.fallocate(self.fd, 3, @intCast(off), @intCast(len)))) return;
        const buf: [65536]u8 = @splat(0);
        var done: u64 = 0;
        while (done < len and self.failed == null) {
            const n: usize = @intCast(@min(buf.len, len - done));
            self.write(buf[0..n], off + done);
            done += n;
        }
    }
    /// The first `n` blocks in a row from `from` on that touch no super block copy.
    fn between(self: *const Ext, from: u64, n: u64) ?u64 {
        var at = from;
        var group: u32 = @intCast((at - self.first_data) / self.bpg);
        while (at + n <= self.blocks) : (group += 1) {
            if (group >= self.groups or at + n <= self.groupStart(group)) return at;
            if (self.prefix(group) > 0) at = @max(at, self.groupStart(group) + self.prefix(group));
        }
        return null;
    }
    /// Take `want` free blocks from the start of the disk on, in as few runs as the free space there allows.
    fn take(self: *Ext, want: u64) ?u.Vec(Run) {
        var got = u.Vec(Run).init(u.alloc);
        var merged = u.Vec(Run).init(u.alloc);
        merged.reserve(self.used.items.len + 8);
        var left = want;
        var at: u64 = self.first_data;
        for (0..self.used.items.len + 1) |i| {
            const end = if (i < self.used.items.len) self.used.items[i].start else self.blocks;
            const n = @min(left, end - at);
            if (n > 0) {
                pushRun(&got, at, n);
                pushRun(&merged, at, n);
                left -= n;
            }
            if (i == self.used.items.len) break;
            const r = self.used.items[i];
            pushRun(&merged, r.start, r.len);
            at = r.start + r.len;
        }
        if (left > 0) return null;
        self.used.deinit();
        self.used = merged;
        return got;
    }
    fn inodeSeed(self: *const Ext, ino: u32) u32 {
        return crc32cInt(crc32cInt(self.seed, ino), 0); // generation 0
    }
    /// Write an inode; returns i_block and the size words, which the super block repeats for the journal.
    fn inode(self: *Ext, table: u64, ino: u32, mode: u16, links: u16, runs: []const Run, leaf: ?u64) [68]u8 {
        var b: [1024]u8 = @splat(0);
        var count: u64 = 0;
        for (runs) |r| count += r.len;
        const size = count * self.bsize;
        le16(&b, 0, mode);
        le32(&b, 4, @truncate(size));
        le32(&b, 8, self.now);
        le32(&b, 12, self.now);
        le32(&b, 16, self.now);
        le16(&b, 26, links);
        le32(&b, 28, @intCast((count + @intFromBool(leaf != null)) * (self.bsize / 512)));
        le32(&b, 108, @intCast(size >> 32));
        if (self.has(.incompat, Incompat.extents)) {
            le32(&b, 32, 0x80000); // EXT4_EXTENTS_FL
            if (leaf) |at| {
                extentHeader(b[40..52], 1, 4, 1);
                le32(&b, 56, @truncate(at));
                le16(&b, 60, @intCast(at >> 32));
                const blk = u.alloc.alloc(u8, self.bsize) catch @panic("oom");
                defer u.alloc.free(blk);
                @memset(blk, 0);
                const max = (self.bsize - 12) / 12;
                extentHeader(blk, @intCast(extents(blk[12..], runs)), @intCast(max), 0);
                const tail = 12 + max * 12;
                if (self.csum()) le32(blk, tail, crc32c(self.inodeSeed(ino), blk[0..tail]));
                self.write(blk, at * self.bsize);
            } else extentHeader(b[40..52], @intCast(extents(b[52..100], runs)), 4, 0);
        } else {
            var q: usize = 0;
            for (runs) |r| for (0..@intCast(r.len)) |k| {
                le32(&b, 40 + q * 4, @intCast(r.start + k));
                q += 1;
            };
        }
        const len: usize = if (self.has(.ro, RoCompat.extra_isize)) self.isize_ else 128;
        if (len > 128) {
            le16(&b, 128, 32);
            le32(&b, 144, self.now); // creation time
        }
        if (self.csum()) {
            const c = crc32c(self.inodeSeed(ino), b[0..self.isize_]);
            le16(&b, 124, @truncate(c));
            if (len > 128) le16(&b, 130, @intCast(c >> 16));
        }
        self.write(b[0..len], table * self.bsize + @as(u64, ino - 1) * self.isize_);
        var copy: [68]u8 = undefined;
        @memcpy(copy[0..60], b[40..100]);
        le32(&copy, 60, @intCast(size >> 32));
        le32(&copy, 64, @truncate(size));
        return copy;
    }
    fn extentHeader(b: []u8, entries: u16, max: u16, depth: u16) void {
        le16(b, 0, 0xf30a);
        le16(b, 2, entries);
        le16(b, 4, max);
        le16(b, 6, depth);
    }
    /// How many extents the runs need: one covers at most 32768 blocks.
    fn extentCount(runs: []const Run) u64 {
        var n: u64 = 0;
        for (runs) |r| n += (r.len + 32767) / 32768;
        return n;
    }
    fn extents(b: []u8, runs: []const Run) usize {
        var n: usize = 0;
        var logical: u32 = 0;
        for (runs) |r| {
            var done: u64 = 0;
            while (done < r.len) {
                const len = @min(r.len - done, 32768);
                const e = b[n * 12 ..][0..12];
                le32(e, 0, logical);
                le16(e, 4, @intCast(len));
                le16(e, 6, @intCast((r.start + done) >> 32));
                le32(e, 8, @truncate(r.start + done));
                logical += @intCast(len);
                done += len;
                n += 1;
            }
        }
        return n;
    }
    /// One directory block; the last entry takes the rest. Without entries the block is empty but valid.
    fn dirBlock(self: *Ext, at: u64, ino: u32, entries: []const struct { u32, []const u8 }) void {
        const blk = u.alloc.alloc(u8, self.bsize) catch @panic("oom");
        defer u.alloc.free(blk);
        @memset(blk, 0);
        const end = self.bsize - @as(u32, if (self.csum()) 12 else 0);
        var off: u32 = 0;
        if (entries.len == 0) le16(blk, 4, @intCast(@min(end, 65535)));
        for (entries, 0..) |e, i| {
            const len: u32 = if (i + 1 == entries.len) end - off else @intCast((8 + e[1].len + 3) & ~@as(usize, 3));
            le32(blk, off, e[0]);
            le16(blk, off + 4, @intCast(len));
            blk[off + 6] = @intCast(e[1].len);
            blk[off + 7] = 2;
            @memcpy(blk[off + 8 ..][0..e[1].len], e[1]);
            off += len;
        }
        if (self.csum()) {
            le16(blk, end + 4, 12);
            blk[end + 7] = 0xde;
            le32(blk, end + 8, crc32c(self.inodeSeed(ino), blk[0..end]));
        }
        self.write(blk, at * self.bsize);
    }
};

/// Journal length in blocks for a file system of this many blocks; 0 = too small for one.
fn journalBlocks(blocks: u64) u32 {
    const steps = [_]struct { u64, u32 }{
        .{ 2048, 0 },           .{ 32768, 1024 },         .{ 256 << 10, 4096 },      .{ 512 << 10, 8192 },
        .{ 4096 << 10, 16384 }, .{ 8192 << 10, 32768 },   .{ 16384 << 10, 65536 },   .{ 32768 << 10, 131072 },
    };
    for (steps) |s| if (blocks < s[0]) return s[1];
    return 262144;
}

/// `blocks-count`: file system blocks after -b, else KiB; or a size with a suffix. Returns bytes.
fn extSize(s: []const u8, unit: u32) ?u64 {
    if (s.len == 0) return null;
    const shift: u6 = switch (std.ascii.toLower(s[s.len - 1])) {
        's' => 9,
        'k' => 10,
        'm' => 20,
        'g' => 30,
        't' => 40,
        else => return std.math.mul(u64, std.fmt.parseInt(u64, s, 10) catch return null, unit) catch null,
    };
    return std.math.mul(u64, std.fmt.parseInt(u64, s[0 .. s.len - 1], 10) catch return null, @as(u64, 1) << shift) catch null;
}

pub fn mke2fs(args: []const []const u8) u8 {
    return makeExt(args, false);
}
pub fn mkfsExt4(args: []const []const u8) u8 {
    return makeExt(args, true);
}

fn makeExt(args: []const []const u8, ext4_default: bool) u8 {
    const opts = [_]g.Opt{
        .{ .name = "", .key = 'b', .arg = .req }, .{ .name = "", .key = 'i', .arg = .req }, .{ .name = "", .key = 'N', .arg = .req },
        .{ .name = "", .key = 'm', .arg = .req }, .{ .name = "", .key = 'L', .arg = .req }, .{ .name = "", .key = 'U', .arg = .req },
        .{ .name = "", .key = 'O', .arg = .req }, .{ .name = "", .key = 't', .arg = .req }, .{ .name = "", .key = 'q' },
        .{ .name = "", .key = 'v' }, .{ .name = "", .key = 'F' }, .{ .name = "", .key = 'c' }, .{ .name = "", .key = 'E', .arg = .req },
        .{ .name = "", .key = 'I', .arg = .req }, .{ .name = "", .key = 'T', .arg = .req }, .{ .name = "", .key = 'r', .arg = .req },
        .{ .name = "", .key = 'j' }, .{ .name = "", .key = 'n' }, .{ .name = "", .key = 'M', .arg = .req }, .{ .name = "", .key = 'g', .arg = .req },
        .{ .name = "", .key = 'e', .arg = .req }, .{ .name = "", .key = 'l', .arg = .req }, .{ .name = "", .key = 'C', .arg = .req },
        .{ .name = "", .key = 'o', .arg = .req }, .{ .name = "", .key = 'S' }, .{ .name = "", .key = 'V' }, .{ .name = "", .key = 'J', .arg = .req },
    };
    var p = g.Parser.init("mke2fs", args, &opts);
    var ext4 = ext4_default;
    var bsize: u32 = 0;
    var ratio: u32 = 0;
    var ninodes_user: u32 = 0;
    var resv_pct: f64 = 5;
    var journal_mb: ?u64 = null;
    var features: []const u8 = "";
    var lazy = true;
    var label: []const u8 = "";
    var uuid: [16]u8 = undefined;
    _ = linux.getrandom(&uuid, 16, 0);
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    var isize_: u32 = 0;
    var quiet = false;
    var dry = false;
    while (p.next() catch return 1) |it| {
        switch (it.key) {
            'b' => {
                bsize = std.fmt.parseInt(u32, it.val.?, 10) catch 0;
                if (bsize != 1024 and bsize != 2048 and bsize != 4096 and bsize != 8192 and bsize != 16384 and bsize != 32768 and bsize != 65536) {
                    u.errf("mke2fs: invalid block size - {s}\n", .{it.val.?});
                    return 1;
                }
            },
            'i' => ratio = std.fmt.parseInt(u32, it.val.?, 10) catch 0,
            'N' => ninodes_user = std.fmt.parseInt(u32, it.val.?, 10) catch 0,
            'm' => {
                resv_pct = std.fmt.parseFloat(f64, it.val.?) catch -1;
                if (!(resv_pct >= 0 and resv_pct <= 50)) {
                    u.errf("mke2fs: invalid reserved blocks percent - {s}\n", .{it.val.?});
                    return 1;
                }
            },
            'L' => label = it.val.?,
            'O' => features = it.val.?,
            'J' => {
                var words = std.mem.tokenizeScalar(u8, it.val.?, ',');
                while (words.next()) |w| {
                    journal_mb = if (std.mem.startsWith(u8, w, "size=")) std.fmt.parseInt(u32, w[5..], 10) catch null else null;
                    if (journal_mb == null) {
                        u.errf("mke2fs: unsupported journal option: {s}\n", .{w});
                        return 1;
                    }
                }
            },
            'E' => {
                var words = std.mem.tokenizeScalar(u8, it.val.?, ',');
                while (words.next()) |w| if (std.mem.eql(u8, w, "lazy_itable_init=0")) {
                    lazy = false;
                };
            },
            'U' => {
                var k: usize = 0;
                var j: usize = 0;
                const t = it.val.?;
                while (k < t.len and j < 16) {
                    if (t[k] == '-') {
                        k += 1;
                        continue;
                    }
                    if (k + 1 >= t.len) break;
                    uuid[j] = std.fmt.parseInt(u8, t[k .. k + 2], 16) catch {
                        u.errf("mke2fs: could not parse UUID: {s}\n", .{t});
                        return 1;
                    };
                    j += 1;
                    k += 2;
                }
            },
            'I' => isize_ = std.fmt.parseInt(u32, it.val.?, 10) catch 1,
            'q' => quiet = true,
            'n' => dry = true,
            't' => {
                ext4 = std.mem.eql(u8, it.val.?, "ext4");
                if (!ext4 and !std.mem.eql(u8, it.val.?, "ext2")) {
                    u.errf("mke2fs: only ext2 and ext4 are supported ({s} requested)\n", .{it.val.?});
                    return 1;
                }
            },
            else => {},
        }
    }
    const ops = p.operands.items;
    if (ops.len == 0) {
        u.err("Usage: mke2fs [-c|-l filename] [-b block-size] [-C cluster-size]\n\t[-i bytes-per-inode] [-I inode-size] [-J journal-options]\n\t[-G flex-group-size] [-N number-of-inodes] [-d root-directory]\n\t[-m reserved-blocks-percentage] [-o creator-os]\n\t[-g blocks-per-group] [-L volume-label] [-M last-mounted-directory]\n\t[-O feature[,...]] [-r fs-revision] [-E extended-option[,...]]\n\t[-t fs-type] [-T usage-type ] [-U UUID] [-e errors_behavior][-z undo_file]\n\t[-jnqvDFSV] device [blocks-count]\n");
        return 1;
    }
    var f: ExtFeatures = if (ext4) .ext4 else .{};
    if (ext4 and !f.apply(features)) return 1;
    if (isize_ == 0) isize_ = if (ext4) 256 else 128;
    if ((isize_ != 128 and isize_ != 256 and isize_ != 512 and isize_ != 1024) or (ext4 and isize_ == 128)) {
        u.errf("mke2fs: invalid inode size {d} (min {d}/max 1024)\n", .{ isize_, @as(u32, if (ext4) 256 else 128) });
        return 1;
    }
    const target = ops[0];
    const frc = linux.open(u.zstr(target), .{ .ACCMODE = .RDWR }, 0);
    if (!u.ok(frc)) {
        u.errf("mke2fs: {s} while trying to determine filesystem size\n", .{u.strerr(u.errno(frc))});
        return 1;
    }
    const fd: i32 = @intCast(frc);
    defer _ = linux.close(fd);
    var dev_bytes: u64 = 0;
    var regular = true;
    if (u.statFd(fd)) |st| {
        if (st.mode & linux.S.IFMT == linux.S.IFBLK) {
            var sz: u64 = 0;
            _ = linux.ioctl(fd, 0x80081272, @intFromPtr(&sz));
            dev_bytes = sz;
            regular = false;
        } else dev_bytes = st.size;
    }
    var fs_bytes = dev_bytes;
    if (ops.len > 1) {
        fs_bytes = extSize(ops[1], if (bsize == 0) 1024 else bsize) orelse {
            u.errf("mke2fs: invalid blocks '{s}' on device '{s}'\n", .{ ops[1], target });
            return 1;
        };
        if (!regular and fs_bytes > dev_bytes) {
            u.errf("mke2fs: the file system of {d} KiB does not fit on {s} ({d} KiB)\n", .{ fs_bytes / 1024, target, dev_bytes / 1024 });
            return 1;
        }
    }
    if (bsize == 0) bsize = if (fs_bytes < 512 * 1024 * 1024) 1024 else 4096;
    var e = Ext{ .fd = fd, .f = f, .bsize = bsize, .isize_ = isize_, .blocks = fs_bytes / bsize, .used = u.Vec(Run).init(u.alloc) };
    if (e.blocks < 64) {
        u.err("mke2fs: Device size reported to be zero or too small. Invalid partition specified, or\n\tpartition table wasn't reread after running fdisk, due to\n\ta modified partition being busy and in use.\n");
        return 1;
    }
    if (e.blocks >> 32 != 0 and !e.has(.incompat, Incompat.bit64)) {
        u.err("mke2fs: too many blocks without the 64bit feature; use a larger block size\n");
        return 1;
    }
    if (ratio == 0) ratio = if (fs_bytes < 3 << 20) 8192 else if (fs_bytes < 512 << 20) 4096 else if (!ext4 or fs_bytes < 4 << 40) 16384 else if (fs_bytes < 16 << 40) 32768 else 65536;
    if (ratio < bsize) ratio = bsize;
    e.first_data = if (bsize == 1024) 1 else 0;
    e.bpg = @min(bsize * 8, 65528); // the counts per group are 16 bits wide
    const desc_size: u32 = if (e.has(.incompat, Incompat.bit64)) 64 else 32;
    e.groups = std.math.cast(u32, (e.blocks - e.first_data + e.bpg - 1) / e.bpg) orelse {
        u.err("mke2fs: the device is too large\n");
        return 1;
    };
    while (true) {
        e.gdt_blocks = @intCast((@as(u64, e.groups) * desc_size + bsize - 1) / bsize);
        const wanted: u64 = @min(if (ninodes_user != 0) ninodes_user else e.blocks * bsize / ratio, std.math.maxInt(u32) - @as(u64, e.groups) * 1024);
        const per_block: u32 = bsize / isize_;
        var per: u64 = @max((wanted + e.groups - 1) / e.groups, 16);
        per = @min((per + per_block - 1) / per_block * per_block, e.bpg / 8 * 8 / per_block * per_block);
        e.ipg = @intCast((per + 7) / 8 * 8);
        e.itable_blocks = @intCast((@as(u64, e.ipg) * isize_ + bsize - 1) / bsize);
        // drop a runt last group
        const last = e.groupBlocks(e.groups - 1);
        if (e.groups > 1 and last < e.prefix(e.groups - 1) + 2 + e.itable_blocks + 50) {
            e.blocks -= last;
            e.groups -= 1;
            continue;
        }
        break;
    }
    const total_inodes: u32 = e.ipg * e.groups;
    const resv_blocks: u64 = @intFromFloat(@as(f64, @floatFromInt(e.blocks)) * resv_pct / 100.0);
    if (!quiet) u.err("mke2fs 1.47.3 (8-Jul-2025)\n");
    // ---- place bitmaps and inode tables: per group, or together at the start of every 16 groups
    const Group = struct { bb: u64, ib: u64, it: u64 };
    const gi = u.alloc.alloc(Group, e.groups) catch return 1;
    const flex: u32 = if (e.has(.incompat, Incompat.flex_bg)) 16 else 1;
    const too_small = "mke2fs: the inode tables do not fit; use fewer inodes (-i, -N)\n";
    var meta = u.Vec(Run).init(u.alloc);
    var at: u64 = 0;
    var first: u32 = 0;
    while (first < e.groups) : (first += flex) {
        at = @max(at, e.groupStart(first));
        const members = gi[first..@min(first + flex, e.groups)];
        inline for (.{ "bb", "ib", "it" }) |field| for (members) |*gr| {
            const n = if (comptime std.mem.eql(u8, field, "it")) e.itable_blocks else 1;
            const start = e.between(at, n) orelse {
                u.err(too_small);
                return 1;
            };
            @field(gr, field) = start;
            pushRun(&meta, start, n);
            at = start + n;
        };
    }
    var group: u32 = 0;
    var m: usize = 0;
    while (group < e.groups) : (group += 1) {
        while (m < meta.items.len and meta.items[m].start < e.groupStart(group)) : (m += 1) pushRun(&e.used, meta.items[m].start, meta.items[m].len);
        if (e.prefix(group) > 0) pushRun(&e.used, e.groupStart(group), e.prefix(group));
    }
    while (m < meta.items.len) : (m += 1) pushRun(&e.used, meta.items[m].start, meta.items[m].len);
    // ---- root directory, lost+found, journal
    const lpf_blocks: u32 = @min(@max(@as(u32, 16 * 1024 / bsize), 4), 12);
    const root = e.take(1);
    const lpf = e.take(lpf_blocks);
    if (root == null or lpf == null or (ext4 and Ext.extentCount(lpf.?.items) > 4)) {
        u.err(too_small);
        return 1;
    }
    var journal: ?u.Vec(Run) = null;
    var leaf: ?u64 = null;
    var journal_len: u64 = 0;
    if (e.has(.compat, Compat.has_journal)) {
        journal_len = if (journal_mb) |mb| (mb << 20) / bsize else journalBlocks(e.blocks);
        if (journal_mb != null and (journal_len < 1024 or journal_len > 10240000 or journal_len > e.blocks / 2)) {
            u.errf("mke2fs: the journal must have 1024 to 10240000 blocks and fill at most half of the file system (requested: {d})\n", .{journal_len});
            return 1;
        }
        if (journal_len > 0) journal = e.take(journal_len);
        if (journal) |j| {
            if (Ext.extentCount(j.items) > 4) leaf = if (e.take(1)) |one| one.items[0].start else null;
            if (Ext.extentCount(j.items) > if (leaf == null) 4 else (bsize - 12) / 12) {
                u.err("mke2fs: no room for the journal in few enough pieces; choose a smaller one (-J size=)\n");
                return 1;
            }
        } else {
            u.err("mke2fs: file system too small for a journal\n");
            e.f.compat &= ~@as(u32, Compat.has_journal);
        }
    }
    if (dry) return 0;
    e.now = @truncate(@as(u64, @intCast(u.nowSecs())));
    e.seed = crc32c(~@as(u32, 0), &uuid);
    if (regular and dev_bytes < e.blocks * bsize) {
        const r = linux.ftruncate(fd, @intCast(e.blocks * bsize));
        if (!u.ok(r)) e.failed = u.errno(r);
    }
    // what an earlier file system left where others look for their signatures
    e.zero(0, @min(e.blocks * bsize, 1 << 20));
    // ---- bitmaps, descriptors, inode tables
    const uninit = e.csum(); // unused inodes are marked as such, so the kernel can clear them later
    const gd = u.alloc.alloc(u8, @as(usize, e.gdt_blocks) * bsize) catch return 1;
    @memset(gd, 0);
    const bm = u.alloc.alloc(u8, bsize) catch return 1;
    var total_free: u64 = 0;
    m = 0;
    group = 0;
    while (group < e.groups) : (group += 1) {
        const gr = gi[group];
        const start = e.groupStart(group);
        const n = e.groupBlocks(group);
        const d = gd[@as(usize, group) * desc_size ..][0..desc_size];
        const used_inodes: u32 = if (group == 0) 11 else 0;
        @memset(bm, 0);
        var free = n;
        while (m < e.used.items.len) : (m += 1) {
            const r = e.used.items[m];
            const from: u32 = @intCast(@max(r.start, start) - start);
            if (from >= n) break;
            const to: u32 = @intCast(@min(r.start + r.len - start, n));
            setBits(bm, from, to);
            free -= to - from;
            if (r.start + r.len > start + n) break;
        }
        setBits(bm, n, bsize * 8);
        e.write(bm, gr.bb * bsize);
        const bb_sum = crc32c(e.seed, bm[0 .. e.bpg / 8]);
        @memset(bm, 0);
        setBits(bm, 0, used_inodes);
        setBits(bm, e.ipg, bsize * 8);
        e.write(bm, gr.ib * bsize);
        const ib_sum = crc32c(e.seed, bm[0 .. e.ipg / 8]);
        // the blocks of used inodes are always cleared
        const later = uninit and lazy;
        e.zero(gr.it * bsize, @as(u64, if (later) (used_inodes * isize_ + bsize - 1) / bsize else e.itable_blocks) * bsize);
        total_free += free;
        const fields = [_]struct { u32, u32, u64 }{
            .{ 0, 32, gr.bb },                                                                        .{ 4, 36, gr.ib }, .{ 8, 40, gr.it },
        };
        for (fields) |x| {
            le32(d, x[0], @truncate(x[2]));
            if (desc_size == 64) le32(d, x[1], @intCast(x[2] >> 32));
        }
        le16(d, 12, @intCast(free));
        le16(d, 14, @intCast(e.ipg - used_inodes));
        le16(d, 16, if (group == 0) 2 else 0);
        if (uninit) {
            le16(d, 18, @as(u16, if (used_inodes == 0) 1 else 0) | @as(u16, if (later) 0 else 4)); // INODE_UNINIT, INODE_ZEROED
            le16(d, 28, @intCast(e.ipg - used_inodes));
            le16(d, 24, @truncate(bb_sum));
            le16(d, 26, @truncate(ib_sum));
            if (desc_size == 64) {
                le16(d, 56, @intCast(bb_sum >> 16));
                le16(d, 58, @intCast(ib_sum >> 16));
            }
            le16(d, 30, @truncate(crc32c(crc32cInt(e.seed, group), d)));
        }
    }
    // ---- superblock
    var sb: [1024]u8 = @splat(0);
    le32(&sb, 0, total_inodes);
    le32(&sb, 4, @truncate(e.blocks));
    le32(&sb, 8, @truncate(resv_blocks));
    le32(&sb, 12, @truncate(total_free));
    le32(&sb, 16, total_inodes - 11);
    le32(&sb, 20, e.first_data);
    le32(&sb, 24, std.math.log2_int(u32, bsize / 1024));
    le32(&sb, 28, std.math.log2_int(u32, bsize / 1024));
    le32(&sb, 32, e.bpg);
    le32(&sb, 36, e.bpg);
    le32(&sb, 40, e.ipg);
    le32(&sb, 48, e.now);
    le16(&sb, 52, 0);
    le16(&sb, 54, 0xffff);
    le16(&sb, 56, 0xef53);
    le16(&sb, 58, 1);
    le16(&sb, 60, 1);
    le32(&sb, 64, e.now);
    le32(&sb, 76, 1);
    le32(&sb, 84, 11);
    le16(&sb, 88, @intCast(isize_));
    le32(&sb, 92, e.f.compat);
    le32(&sb, 96, e.f.incompat);
    le32(&sb, 100, e.f.ro);
    @memcpy(sb[104..120], &uuid);
    if (label.len > 0) {
        const ll: usize = @min(label.len, 16);
        @memcpy(sb[120..][0..ll], label[0..ll]);
    }
    var hs: [16]u8 = undefined;
    _ = linux.getrandom(&hs, 16, 0);
    @memcpy(sb[236..252], &hs);
    sb[252] = 1;
    if (ext4) {
        le16(&sb, 254, @intCast(if (desc_size == 64) desc_size else 0));
        le32(&sb, 256, 0xc); // default mount options: user_xattr, acl
        le32(&sb, 264, e.now);
        le32(&sb, 336, @intCast(e.blocks >> 32));
        le32(&sb, 340, @intCast(resv_blocks >> 32));
        le32(&sb, 344, @intCast(total_free >> 32));
        le16(&sb, 348, 32);
        le16(&sb, 350, 32);
        le32(&sb, 352, 1); // directory hashes of signed characters
        if (flex > 1) sb[372] = std.math.log2_int(u32, flex);
        if (e.csum()) sb[373] = 1; // crc32c
    }
    // ---- root directory, lost+found, journal
    const table = gi[0].it;
    const root_run = root.?.items;
    _ = e.inode(table, 2, 0x41ed, 3, root_run, null);
    _ = e.inode(table, 11, if (ext4) 0x41c0 else 0x41ed, 2, lpf.?.items, null);
    e.dirBlock(root_run[0].start, 2, &.{ .{ 2, "." }, .{ 2, ".." }, .{ 11, "lost+found" } });
    var dir_head = true;
    for (lpf.?.items) |r| for (0..@intCast(r.len)) |k| {
        if (dir_head) e.dirBlock(r.start + k, 11, &.{ .{ 11, "." }, .{ 2, ".." } }) else e.dirBlock(r.start + k, 11, &.{});
        dir_head = false;
    };
    if (journal) |j| {
        for (j.items) |r| e.zero(r.start * bsize, r.len * bsize);
        const copy = e.inode(table, 8, 0x8180, 1, j.items, leaf);
        var js: [1024]u8 = @splat(0);
        for ([_]struct { usize, u32 }{ .{ 0, 0xc03b3998 }, .{ 4, 4 }, .{ 12, bsize }, .{ 16, @intCast(journal_len) }, .{ 20, 1 }, .{ 24, 1 }, .{ 64, 1 } }) |x|
            std.mem.writeInt(u32, js[x[0]..][0..4], x[1], .big);
        @memcpy(js[48..64], &uuid);
        e.write(&js, j.items[0].start * bsize);
        le32(&sb, 224, 8);
        sb[253] = 1; // the copy below is the journal's i_block and size
        @memcpy(sb[268..336], &copy);
    }
    // ---- copies of descriptors and super block; the first super block last, so that an unfinished one is not mounted
    group = e.groups;
    while (group > 0) {
        group -= 1;
        if (!hasBackup(group)) continue;
        le16(&sb, 90, @truncate(group));
        if (e.csum()) le32(&sb, 1020, crc32c(~@as(u32, 0), sb[0..1020]));
        if (group == 0 and e.failed == null and !u.ok(linux.fsync(fd))) e.failed = .IO;
        e.write(gd, (e.groupStart(group) + 1) * bsize);
        e.write(&sb, if (group == 0) 1024 else e.groupStart(group) * bsize);
    }
    if (e.failed == null and !u.ok(linux.fsync(fd))) e.failed = .IO;
    if (e.failed) |err| {
        u.errf("mke2fs: {s} while writing to {s}\n", .{ u.strerr(err), target });
        return 1;
    }
    if (!quiet) {
        u.outf("Creating filesystem with {d} {d}k blocks and {d} inodes\n", .{ e.blocks, bsize / 1024, total_inodes });
        u.outf("Filesystem UUID: {x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{ uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7], uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15] });
        u.out("Superblock backups stored on blocks: ");
        var first_b = true;
        var gg: u32 = 1;
        while (gg < e.groups) : (gg += 1) if (hasBackup(gg)) {
            if (!first_b) u.out(", ");
            first_b = false;
            u.outf("{d}", .{e.groupStart(gg)});
        };
        u.out("\n\nAllocating group tables: done\nWriting inode tables: done\n");
        if (journal != null) u.outf("Creating journal ({d} blocks): done\n", .{journal_len});
        u.out("Writing superblocks and filesystem accounting information: done\n\n");
    }
    return 0;
}

pub fn mkfsReiser(args: []const []const u8) u8 {
    _ = args;
    u.err("mkfs.reiser: creating ReiserFS file systems is not supported by cmdbox (ReiserFS is deprecated in Linux and removed from 6.13)\n");
    return 1;
}
