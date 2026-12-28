// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Input that may be larger than memory: how much to hold, unnamed temporary files, and random
// access to texts of any size.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const input = @import("input.zig");
const mem = @import("memops.zig");

/// Exit status of the running applet when reading fails or memory runs out half way.
pub var trouble: u8 = 1;
/// Called first, for what must not be left behind (a terminal in raw mode).
pub var on_fatal: ?*const fn () void = null;
pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    if (on_fatal) |f| f();
    u.flush();
    u.errf("{s}: " ++ fmt ++ "\n", .{u.applet_name} ++ args);
    linux.exit_group(trouble);
}
pub fn exhausted() noreturn {
    fatal("memory exhausted", .{});
}

/// How much input to hold in memory: a quarter of what is available, or of what is allowed.
pub fn budget() usize {
    var limit: u64 = 64 << 20;
    if (input.readFile("/proc/meminfo", true)) |info| {
        defer u.alloc.free(info);
        const key = "MemAvailable:";
        if (std.mem.indexOf(u8, info, key)) |at| {
            var it = std.mem.tokenizeScalar(u8, info[at + key.len ..], ' ');
            limit = (std.fmt.parseInt(u64, it.next() orelse "", 10) catch 0) * 256;
        }
    }
    for ([_]linux.rlimit_resource{ .AS, .DATA }) |what| {
        const r = std.posix.getrlimit(what) catch continue;
        limit = @min(limit, r.cur / 4);
    }
    return @intCast(std.math.clamp(limit, 1 << 20, if (@sizeOf(usize) == 4) 384 << 20 else 1 << 40));
}

/// How large to make a buffer that turned out too small. Few steps, since each may leave a hole
/// behind; memory that is not used costs nothing.
pub fn larger(size: usize, limit: usize) usize {
    return if (size < 1 << 16) @min(limit, 1 << 16) else if (size < 1 << 20) @min(limit, 1 << 20) else limit;
}

/// A file without a name, so it is gone however the program ends.
pub fn tempFile(where: ?[]const u8) i32 {
    const dir = where orelse d: {
        const d = u.getEnv("TMPDIR") orelse "";
        if (d.len > 0) break :d d;
        // a directory that is kept in memory would defeat the purpose
        for ([_][]const u8{ "/tmp", "/var/tmp", "." }) |x| {
            const st = u.statfs(x) orelse continue;
            if (st.type == 0x01021994 or st.type == 0x858458f6) continue;
            const rc = unnamed(x);
            if (u.ok(rc)) return @intCast(rc);
        }
        break :d "/tmp";
    };
    var rc = unnamed(dir);
    var tries: usize = 0;
    while (!u.ok(rc) and u.errno(rc) != .NOENT and tries < 16) : (tries += 1) {
        // not every file system can do that
        var r: u64 = 0;
        _ = linux.getrandom(@ptrCast(&r), 8, 0);
        const name = u.zstr(u.allocPrint(u.alloc, "{s}/cmdbox{x}", .{ dir, r }) catch exhausted());
        rc = u.open(name, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        if (u.ok(rc)) _ = linux.unlink(name);
    }
    if (!u.ok(rc)) fatal("cannot create temporary file in '{s}': {s}", .{ dir, u.strerr(u.errno(rc)) });
    return @intCast(rc);
}

fn unnamed(dir: []const u8) usize {
    return u.open(u.zstr(dir), .{ .ACCMODE = .RDWR, .DIRECTORY = true, .TMPFILE = true, .EXCL = true, .CLOEXEC = true }, 0o600);
}

pub fn write(fd: i32, data: []const u8) void {
    var n: usize = 0;
    while (n < data.len) {
        const rc = linux.write(fd, data.ptr + n, data.len - n);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) fatal("write error: {s}", .{u.strerr(u.errno(rc))});
        n += rc;
    }
}

/// One read(2); 0 at the end.
pub fn readSome(fd: i32, buf: []u8) usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) fatal("read error: {s}", .{u.strerr(u.errno(rc))});
        return rc;
    }
}

/// The rest of what can be read from a descriptor, with access to any part of it. It is held
/// in memory up to a limit; a larger file is read in pieces, a larger pipe goes to a temporary file.
pub const Text = struct {
    size: u64 = 0,
    fd: i32 = -1, // -1: all of it is in `buf`
    owned: bool = false,
    base: u64 = 0, // where in the file it begins
    buf: []u8 = &.{},
    at: u64 = 0, // what of it is in buf[0..have]
    have: usize = 0,
    window: usize = 256 * 1024,

    pub fn open(fd: i32, limit: usize) Text {
        var t = Text{};
        var cap: usize = std.math.clamp(limit, 4096, 64 * 1024);
        if (u.statFd(fd)) |st| if (st.mode & linux.S.IFMT == linux.S.IFREG and st.size > 0) {
            t.base = u.seek(fd, 0, 1) orelse 0;
            const left = st.size -| t.base;
            if (left > limit) {
                t.size = left;
                t.fd = fd;
                return t;
            }
            cap = @max(1, @as(usize, @intCast(left)) +| 1);
        };
        t.buf = u.alloc.alloc(u8, cap) catch exhausted();
        while (true) {
            if (t.have == t.buf.len) {
                if (t.have >= limit) break;
                t.buf = u.alloc.realloc(t.buf, @max(t.have + 4096, larger(t.have, limit))) catch exhausted();
            }
            const n = readSome(fd, t.buf[t.have..]);
            t.have += n;
            t.size = t.have;
            if (n == 0) return t;
        }
        t.fd = tempFile(null);
        t.owned = true;
        t.base = 0;
        write(t.fd, t.buf[0..t.have]);
        while (true) {
            const n = readSome(fd, t.buf);
            if (n == 0) break;
            write(t.fd, t.buf[0..n]);
            t.size += n;
        }
        t.close();
        t.buf = &.{};
        t.have = 0;
        return t;
    }
    /// "-" is standard input. Says what is wrong if it cannot be read.
    pub fn openNamed(name: []const u8, limit: usize) ?Text {
        if (u.same(name, "-")) return open(0, limit);
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        var e = u.errno(rc);
        if (u.ok(rc)) {
            const fd: i32 = @intCast(rc);
            const dir = if (u.statFd(fd)) |st| st.mode & linux.S.IFMT == linux.S.IFDIR else false;
            if (!dir) {
                var t = open(fd, limit);
                if (t.fd == fd) t.owned = true else _ = linux.close(fd);
                return t;
            }
            _ = linux.close(fd);
            e = .ISDIR;
        }
        u.errf("{s}: {s}: {s}\n", .{ u.applet_name, name, u.strerr(e) });
        return null;
    }
    /// Write all of it to a std.Io.Writer.
    pub fn send(self: *Text, w: anytype, from: u64) !void {
        var at = from;
        while (at < self.size) {
            const part = self.get(at, 1);
            try w.writeAll(part);
            at += part.len;
        }
    }
    /// Does not close a descriptor that was given to open().
    pub fn close(self: *Text) void {
        u.alloc.free(self.buf);
    }
    pub fn deinit(self: *Text) void {
        self.close();
        if (self.owned) _ = linux.close(self.fd);
        self.* = .{};
    }
    /// From `off` on: at least `want` bytes if there are so many, and whatever else is at hand.
    /// Valid until the next call.
    pub fn get(self: *Text, off: u64, want: usize) []const u8 {
        if (off >= self.size) return "";
        const need: usize = @intCast(@min(want, self.size - off));
        if (off < self.at or off + need > self.at + self.have) self.load(off, need);
        return self.buf[@intCast(off - self.at)..self.have];
    }
    fn load(self: *Text, off: u64, need: usize) void {
        const cap = @max(need, self.window);
        if (self.buf.len < cap) {
            u.alloc.free(self.buf);
            self.buf = &.{};
            self.buf = u.alloc.alloc(u8, cap) catch exhausted();
        }
        // reading backwards: what is asked for goes to the end of the window
        // (not quite, for those who then go on forwards from there)
        self.at = if (off < self.at) off + need + @min(cap / 4, cap - need) -| cap else off;
        self.have = @intCast(@min(cap, self.size - self.at));
        var n: usize = 0;
        while (n < self.have) {
            const rc = linux.pread(self.fd, self.buf.ptr + n, self.have - n, @intCast(self.base + self.at + n));
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) fatal("read error: {s}", .{u.strerr(u.errno(rc))});
            if (rc == 0) fatal("read error: file truncated", .{});
            n += rc;
        }
    }
    /// Exactly these bytes.
    pub fn slice(self: *Text, off: u64, len: usize) []const u8 {
        return self.get(off, len)[0..len];
    }
    /// Copy a part to standard output.
    pub fn copy(self: *Text, from: u64, len: u64) void {
        var at = from;
        const end = from + len;
        while (at < end) {
            const part = self.get(at, 1);
            const n: usize = @intCast(@min(part.len, end - at));
            u.out(part[0..n]);
            at += n;
        }
    }
};

/// Something that is put together piece by piece: in memory, or if it gets large in a temporary file.
pub const Spool = struct {
    held: u.Vec(u8) = .init(u.alloc),
    fd: i32 = -1,
    size: u64 = 0,
    last: u8 = 0,

    pub fn add(self: *Spool, s: []const u8) void {
        if (s.len == 0) return;
        self.size += s.len;
        self.last = s[s.len - 1];
        if (self.held.items.len + s.len > 1 << 20) {
            if (self.fd < 0) self.fd = tempFile(null);
            write(self.fd, self.held.items);
            self.held.items.len = 0;
            if (s.len > 1 << 16) return write(self.fd, s);
        }
        self.held.pushSlice(s);
    }
    /// All of it; nothing can be added after that.
    pub fn text(self: *Spool) Text {
        if (self.fd < 0) return .{ .size = self.size, .buf = self.held.items, .have = self.held.items.len };
        write(self.fd, self.held.items);
        self.held.deinit();
        return .{ .size = self.size, .fd = self.fd, .owned = true };
    }
};

/// The lines of a text by number. Only the place of every `step`th line is kept; with more
/// than `most` of them, of every other one.
pub const Lines = struct {
    text: Text = .{},
    delim: u8 = '\n',
    step: usize = 16,
    most: usize = 1 << 24,
    count: usize = 0,
    marks: u.Vec(u64) = .init(u.alloc),
    next: usize = 0, // the line after the last one asked for
    next_at: u64 = 0,

    pub fn index(self: *Lines) void {
        self.marks.push(0);
        var at: u64 = 0;
        var last: u8 = self.delim;
        while (at < self.text.size) {
            const part = self.text.get(at, 1);
            var p: usize = 0;
            while (std.mem.indexOfScalarPos(u8, part, p, self.delim)) |k| {
                p = k + 1;
                self.count += 1;
                if (self.count % self.step != 0) continue;
                if (self.marks.items.len >= self.most) {
                    const half = (self.marks.items.len + 1) / 2;
                    for (0..half) |i| self.marks.items[i] = self.marks.items[2 * i];
                    self.marks.items.len = half;
                    self.step *= 2;
                }
                if (self.count % self.step == 0) self.marks.push(at + p);
            }
            last = part[part.len - 1];
            at += part.len;
        }
        if (last != self.delim) self.count += 1;
    }
    pub fn deinit(self: *Lines) void {
        self.text.deinit();
        self.marks.deinit();
    }
    /// The line that begins at `off`.
    pub fn lineAt(self: *Lines, off: u64) []const u8 {
        var want: usize = 1;
        var seen: usize = 0;
        while (true) {
            const s = self.text.get(off, want);
            if (std.mem.indexOfScalarPos(u8, s, seen, self.delim)) |k| return s[0 .. k + 1];
            if (s.len >= self.text.size - off) return s;
            seen = s.len;
            want = s.len *| 2;
        }
    }
    /// Line number `n`, from 0, with its delimiter if it has one. Valid until the next call.
    pub fn get(self: *Lines, n: usize) []const u8 {
        if (n < self.next or n / self.step != self.next / self.step) {
            self.next = n - n % self.step;
            self.next_at = self.marks.items[n / self.step];
        }
        while (true) {
            const s = self.lineAt(self.next_at);
            self.next += 1;
            self.next_at += s.len;
            if (self.next > n) return s;
        }
    }
    /// The number of the line that begins at `off`.
    pub fn number(self: *Lines, off: u64) usize {
        var lo: usize = 0;
        var hi = self.marks.items.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (self.marks.items[mid] <= off) lo = mid else hi = mid;
        }
        var n = lo * self.step;
        var at = self.marks.items[lo];
        while (at < off) : (n += 1) at += self.lineAt(at).len;
        return n;
    }
};
