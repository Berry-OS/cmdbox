// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
pub fn read(name: []const u8, silent: bool) ?[]u8 {
    const file = if (std.mem.eql(u8, name, "-")) u.File{ .fd = 0 } else u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse {
        if (!silent) {
            const e = u.errno(linux.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0));
            u.errf("{s}: {s}: {s}\n", .{ u.applet_name, name, u.strerr(e) });
        }
        return null;
    };
    defer if (file.fd != 0) file.close();
    // size hint from fstat (regular files) so we read straight into one exact-size buffer
    var cap: usize = 64 * 1024;
    if (u.statFd(file.fd)) |st| {
        if (st.mode & linux.S.IFMT == linux.S.IFREG and st.size > 0) cap = @intCast(st.size +| 1);
    }
    var buf = u.alloc.alloc(u8, cap) catch return null;
    var len: usize = 0;
    while (true) {
        if (len == buf.len) {
            buf = u.alloc.realloc(buf, buf.len + buf.len / 2 + 4096) catch return null;
        }
        const rc = linux.read(file.fd, buf.ptr + len, buf.len - len);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) {
            if (!silent) u.errf("{s}: {s}: {s}\n", .{ u.applet_name, name, u.strerr(u.errno(rc)) });
            u.alloc.free(buf);
            return null;
        }
        if (rc == 0) break;
        len += rc;
    }
    return buf[0..len];
}
pub const Record = struct { text: []const u8, offset: usize, terminated: bool };
pub fn records(data: []const u8, delimiter: u8) u.Vec(Record) {
    var result = u.Vec(Record).init(u.alloc);
    // exact-size allocation: count delimiters first (vectorised memchr-style scan)
    var count: usize = 0;
    for (data) |byte| count += @intFromBool(byte == delimiter);
    result.reserveExact(count + 1);
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, data, start, delimiter)) |index| {
        result.push(.{ .text = data[start..index], .offset = start, .terminated = true });
        start = index + 1;
    }
    if (start < data.len) result.push(.{ .text = data[start..], .offset = start, .terminated = false });
    return result;
}

/// Streaming record reader: constant memory (one growing window buffer) instead of
/// slurping the whole input. Record slices are valid until the next call into the reader.
pub const Reader = struct {
    fd: i32,
    owned: bool,
    name: []const u8,
    silent: bool,
    delim: u8,
    buf: []u8,
    start: usize = 0, // first unread byte
    end: usize = 0, // end of valid data
    scanned: usize = 0, // [start, scanned) is known to contain no delimiter
    base: usize = 0, // stream offset of buf[start]
    eof: bool = false,
    failed: bool = false,
    saw_nul: bool = false,
    split_nul: bool = false, // GNU grep: in binary (non -a) mode NUL bytes act as line terminators

    const initial = 128 * 1024;

    pub fn open(name: []const u8, silent: bool, delim: u8) ?Reader {
        const file = if (std.mem.eql(u8, name, "-")) u.File{ .fd = 0 } else u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse {
            if (!silent) {
                const e = u.errno(linux.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0));
                u.errf("{s}: {s}: {s}\n", .{ u.applet_name, name, u.strerr(e) });
            }
            return null;
        };
        const buf = u.alloc.alloc(u8, initial) catch return null;
        return .{ .fd = file.fd, .owned = file.fd != 0, .name = name, .silent = silent, .delim = delim, .buf = buf };
    }

    pub fn close(self: *Reader) void {
        if (self.owned) _ = linux.close(self.fd);
        u.alloc.free(self.buf);
        self.buf = &.{};
    }

    /// read more input, compacting/growing the window; false when nothing more arrives
    pub fn fill(self: *Reader) bool {
        if (self.eof) return false;
        if (self.start == self.end) {
            self.start = 0;
            self.end = 0;
            self.scanned = 0;
        } else if (self.start > 0 and (self.end == self.buf.len or self.start >= self.buf.len / 2)) {
            std.mem.copyForwards(u8, self.buf[0 .. self.end - self.start], self.buf[self.start..self.end]);
            self.end -= self.start;
            self.scanned -= self.start;
            self.start = 0;
        }
        if (self.end == self.buf.len) self.buf = u.alloc.realloc(self.buf, self.buf.len * 2) catch @panic("oom");
        while (true) {
            const rc = linux.read(self.fd, self.buf.ptr + self.end, self.buf.len - self.end);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) {
                if (!self.silent) u.errf("{s}: {s}: {s}\n", .{ u.applet_name, self.name, u.strerr(u.errno(rc)) });
                self.failed = true;
                self.eof = true;
                return false;
            }
            if (rc == 0) {
                self.eof = true;
                return false;
            }
            if (!self.saw_nul and std.mem.indexOfScalar(u8, self.buf[self.end .. self.end + rc], 0) != null) self.saw_nul = true;
            self.end += rc;
            return true;
        }
    }

    pub fn next(self: *Reader) ?Record {
        while (true) {
            const found = if (self.split_nul and self.saw_nul)
                std.mem.indexOfAnyPos(u8, self.buf[0..self.end], self.scanned, &[_]u8{ self.delim, 0 })
            else
                std.mem.indexOfScalarPos(u8, self.buf[0..self.end], self.scanned, self.delim);
            if (found) |i| {
                const rec = Record{ .text = self.buf[self.start..i], .offset = self.base, .terminated = true };
                self.base += i + 1 - self.start;
                self.start = i + 1;
                self.scanned = self.start;
                return rec;
            }
            self.scanned = self.end;
            if (!self.fill()) {
                if (self.start < self.end) {
                    const rec = Record{ .text = self.buf[self.start..self.end], .offset = self.base, .terminated = false };
                    self.base += self.end - self.start;
                    self.start = self.end;
                    self.scanned = self.end;
                    return rec;
                }
                return null;
            }
        }
    }

    /// Discard whole records that cannot contain `lit` (which must not contain the
    /// delimiter). Returns how many records were dropped. Stops at the record holding the
    /// next occurrence, or at the last complete record boundary in the window.
    pub fn skipWithout(self: *Reader, lit: []const u8) usize {
        if (self.split_nul and self.saw_nul) return 0;
        if (self.start == self.end and !self.fill()) return 0;
        const win = self.buf[0..self.end];
        var upto: usize = undefined;
        if (std.mem.indexOfPos(u8, win, self.start, lit)) |p| {
            upto = if (std.mem.lastIndexOfScalar(u8, win[self.start..p], self.delim)) |d| self.start + d + 1 else self.start;
        } else {
            upto = if (std.mem.lastIndexOfScalar(u8, win[self.start..], self.delim)) |d| self.start + d + 1 else self.start;
        }
        if (upto == self.start) return 0;
        var n: usize = 0;
        for (win[self.start..upto]) |byte| n += @intFromBool(byte == self.delim);
        self.base += upto - self.start;
        self.start = upto;
        if (self.scanned < upto) self.scanned = upto;
        return n;
    }
};
