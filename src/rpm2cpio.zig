// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// rpm2cpio - write the cpio payload of an rpm package to stdout (gzip, xz, bzip2, lzma and zstd payloads)
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const bulk = @import("bulk.zig");

fn headerEnd(t: *bulk.Text, off: u64) ?u64 {
    if (off + 16 > t.size) return null;
    const d = t.slice(off, 16);
    if (d[0] != 0x8e or d[1] != 0xad or d[2] != 0xe8) return null;
    const end = off + 16 + @as(u64, std.mem.readInt(u32, d[8..12], .big)) * 16 + std.mem.readInt(u32, d[12..16], .big);
    return if (end > t.size) null else end;
}

fn execDecoder(applet: []const u8, t: *bulk.Text, off: u64) u8 {
    var fds: [2]i32 = undefined;
    if (!u.ok(linux.pipe(&fds))) return 1;
    const pid = linux.fork();
    if (!u.ok(pid)) return 1;
    if (pid == 0) {
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        t.copy(off, t.size - off);
        linux.exit_group(0);
    }
    _ = linux.close(fds[1]);
    _ = linux.dup2(fds[0], 0);
    _ = linux.close(fds[0]);
    var av = [_:null]?[*:0]const u8{ u.zstr(applet).ptr, null };
    _ = linux.execve("/proc/self/exe", &av, u.envp(&.{}));
    u.errf("rpm2cpio: cannot run {s}\n", .{applet});
    return 1;
}

fn zstdPayload(t: *bulk.Text, off: u64) u8 {
    const z = @import("zstdcodec.zig");
    var fds: [2]i32 = undefined;
    if (!u.ok(linux.pipe(&fds))) return 1;
    const pid = linux.fork();
    if (!u.ok(pid)) return 1;
    if (pid == 0) {
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        t.copy(off, t.size - off);
        linux.exit_group(0);
    }
    _ = linux.close(fds[1]);
    var src = z.Source.file(fds[0]);
    var broken = false;
    const d = z.Decoder.create(&src, .{ .ctx = &broken, .put = struct {
        fn f(_: *anyopaque, data: []const u8) z.Error!void {
            if (!(u.File{ .fd = 1 }).write(data)) return error.Io;
        }
    }.f });
    defer d.destroy();
    d.run() catch |e| {
        if (e != error.Io) u.err("rpm2cpio: skipping bad zstd payload\n");
        return 1;
    };
    return 0;
}

pub fn run(args: []const []const u8) u8 {
    var name: []const u8 = "-";
    for (args) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            u.out("Usage: rpm2cpio [file.rpm]\n");
            return 0;
        }
        name = a;
    }
    var fd: i32 = 0;
    if (!std.mem.eql(u8, name, "-")) {
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0);
        if (!u.ok(rc)) {
            u.errf("rpm2cpio: {s}: {s}\n", .{ name, u.strerr(u.errno(rc)) });
            return 1;
        }
        fd = @intCast(rc);
    } else {
        if (u.isTty(0)) {
            u.err("Usage: rpm2cpio [file.rpm]\n");
            return 1;
        }
    }
    var t = bulk.Text.open(fd, 1 << 20);
    if (t.size < 96 or !std.mem.eql(u8, t.slice(0, 4), "\xed\xab\xee\xdb")) {
        u.errf("rpm2cpio: {s}: not an rpm package (or package manifest)\n", .{if (std.mem.eql(u8, name, "-")) "(stdin)" else name});
        return 1;
    }
    var off = headerEnd(&t, 96) orelse {
        u.errf("rpm2cpio: {s}: bad signature header\n", .{name});
        return 1;
    };
    off = (off + 7) & ~@as(u64, 7);
    off = headerEnd(&t, off) orelse {
        u.errf("rpm2cpio: {s}: bad header\n", .{name});
        return 1;
    };
    const p = t.get(off, 8);
    if (p.len >= 2 and p[0] == 0x1f and p[1] == 0x8b) return execDecoder("zcat", &t, off);
    if (p.len >= 6 and std.mem.eql(u8, p[0..6], "\xFD7zXZ\x00")) return execDecoder("xzcat", &t, off);
    if (p.len >= 3 and std.mem.eql(u8, p[0..3], "BZh")) return execDecoder("bzcat", &t, off);
    if (p.len >= 4 and std.mem.eql(u8, p[0..4], "\x28\xb5\x2f\xfd")) return zstdPayload(&t, off);
    if (p.len >= 3 and p[0] == 0x5d and p[1] == 0 and p[2] == 0) return execDecoder("lzcat", &t, off);
    t.copy(off, t.size - off);
    return 0;
}
