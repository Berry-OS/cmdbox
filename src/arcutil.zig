// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// arcutil.zig - helpers shared by the archive applets (unzip, zip, unrar)
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const c = @cImport({
    @cInclude("time.h");
});

pub fn preadAll(fd: i32, buf: []u8, off: u64) bool {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = linux.pread(fd, buf.ptr + done, buf.len - done, @intCast(off + done));
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc) or rc == 0) return false;
        done += rc;
    }
    return true;
}

pub fn pwriteAll(fd: i32, data: []const u8, off: u64) bool {
    var done: usize = 0;
    while (done < data.len) {
        const rc = linux.pwrite(fd, data.ptr + done, data.len - done, @intCast(off + done));
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc) or rc == 0) return false;
        done += rc;
    }
    return true;
}

/// Turn an archive member name into a safe relative path: separators are
/// normalised, leading '/' and "./" dropped; names containing ".." are refused.
pub fn safePath(name: []const u8, junk: bool) ?[]const u8 {
    var out = u.Vec(u8).init(u.alloc);
    var it = std.mem.tokenizeScalar(u8, name, '/');
    var parts = u.Vec([]const u8).init(u.alloc);
    while (it.next()) |p| {
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) return null;
        parts.push(p);
    }
    if (parts.items.len == 0) return null;
    if (junk) {
        out.pushSlice(parts.items[parts.items.len - 1]);
    } else for (parts.items, 0..) |p, i| {
        if (i > 0) out.push('/');
        out.pushSlice(p);
    }
    for (out.items) |ch| if (ch == 0) return null;
    return out.items;
}

pub fn joinPath(base: []const u8, rel: []const u8) []const u8 {
    if (base.len == 0) return rel;
    return std.fmt.allocPrint(u.alloc, "{s}/{s}", .{ base, rel }) catch @panic("oom");
}

/// mkdir -p for `base/rel` (all of rel when `full`, else its parent directories only).
/// Refuses to traverse symbolic links below `base`.
pub fn mkdirp(base: []const u8, rel: []const u8, full: bool) bool {
    if (base.len > 0) _ = linux.mkdir(u.zstr(base), 0o777);
    var pos: usize = 0;
    while (pos < rel.len) {
        const next = std.mem.indexOfScalarPos(u8, rel, pos, '/');
        if (next == null and !full) break;
        const end = next orelse rel.len;
        const path = joinPath(base, rel[0..end]);
        const rc = linux.mkdir(u.zstr(path), 0o777);
        if (!u.ok(rc)) {
            if (u.errno(rc) != .EXIST) return false;
            const st = u.stat(path, false) orelse return false;
            if (st.mode & linux.S.IFMT != linux.S.IFDIR) return false;
        }
        pos = end + 1;
    }
    return true;
}

pub fn setMtime(path: []const u8, secs: i64, follow: bool) void {
    const st = u.Stat{ .mode = 0, .uid = 0, .gid = 0, .size = 0, .blocks = 0, .mtime = secs, .mtime_nsec = 0, .atime = secs, .atime_nsec = 0, .dev = 0, .nlink = 1, .rdev = 0, .ino = 0 };
    _ = u.setTimes(path, st, follow);
}

pub const Dos = struct { date: u16, time: u16 };

pub fn dosToUnix(date: u16, time: u16) i64 {
    var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
    tm.tm_year = @as(c_int, date >> 9) + 80;
    tm.tm_mon = @as(c_int, (date >> 5) & 15) - 1;
    tm.tm_mday = date & 31;
    tm.tm_hour = time >> 11;
    tm.tm_min = (time >> 5) & 63;
    tm.tm_sec = @as(c_int, time & 31) * 2;
    tm.tm_isdst = -1;
    if (tm.tm_mon < 0 or tm.tm_mon > 11 or tm.tm_mday == 0) return 0;
    return @intCast(c.mktime(&tm));
}

pub fn unixToDos(secs: i64) Dos {
    var t: c.time_t = @intCast(secs);
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    const year = tm.tm_year + 1900;
    if (year < 1980) return .{ .date = (1 << 5) | 1, .time = 0 };
    if (year > 2107) return .{ .date = 0xff9f, .time = 0xbf7d };
    return .{
        .date = @intCast(((year - 1980) << 9) | ((tm.tm_mon + 1) << 5) | tm.tm_mday),
        .time = @intCast((tm.tm_hour << 11) | (tm.tm_min << 5) | (@divTrunc(tm.tm_sec, 2))),
    };
}

pub fn fmtLocal(secs: i64, buf: []u8) []const u8 {
    var t: c.time_t = @intCast(secs);
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.tm_year + 1900)), @as(u32, @intCast(tm.tm_mon + 1)), @as(u32, @intCast(tm.tm_mday)), @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)) }) catch "";
}

pub fn fmtDos(date: u16, time: u16, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, (date >> 9)) + 1980, (date >> 5) & 15, date & 31, time >> 11, (time >> 5) & 63 }) catch "";
}

pub const Answer = enum { yes, no, all, none };
var overwrite_all: ?bool = null;

/// Ask whether an existing file may be replaced (Info-ZIP style prompt on stdin).
pub fn confirmOverwrite(path: []const u8) bool {
    if (overwrite_all) |v| return v;
    while (true) {
        u.errf("replace {s}? [y]es, [n]o, [A]ll, [N]one: ", .{path});
        var line: [64]u8 = undefined;
        var n: usize = 0;
        while (n < line.len) {
            var ch: [1]u8 = undefined;
            const rc = linux.read(0, &ch, 1);
            if (rc != 1) {
                if (n == 0) {
                    overwrite_all = false;
                    return false;
                }
                break;
            }
            if (ch[0] == '\n') break;
            line[n] = ch[0];
            n += 1;
        }
        if (n == 0) continue;
        switch (line[0]) {
            'y' => return true,
            'n' => return false,
            'A' => {
                overwrite_all = true;
                return true;
            },
            'N' => {
                overwrite_all = false;
                return false;
            },
            else => {},
        }
    }
}

/// A symlink target taken from an archive is only honoured when it cannot point
/// outside the extraction tree.
pub fn safeLinkTarget(target: []const u8) bool {
    if (target.len == 0 or target[0] == '/') return false;
    var it = std.mem.tokenizeScalar(u8, target, '/');
    while (it.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    return std.mem.indexOfScalar(u8, target, 0) == null;
}

pub fn hasGlob(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[") != null;
}
