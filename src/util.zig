// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// util.zig - shared helpers for cmdbox applets (Linux syscalls and static musl allocator)
const std = @import("std");
const linux = std.os.linux;
const formatting = @import("fmt.zig");
pub const bufPrint = formatting.bufPrint;
pub const allocPrint = formatting.allocPrint;
pub const helpText = @import("texts.zig").text;
pub const print = formatting.print;

pub const alloc = @import("heap.zig").allocator; // size classes for small blocks, mappings for large ones
pub const Arena = @import("heap.zig").Arena;
pub const PATH_MAX = 4096;
/// To be written where zeros are needed; it takes no room in the binary.
pub var zeros: [64 * 1024]u8 = @splat(0);

/// name of the running applet (for diagnostics)
pub var applet_name: []const u8 = "cmdbox";

/// Copy to the front of `dest`; the two may overlap. (The loops of std go item by item.)
pub inline fn move(comptime T: type, dest: []T, src: []const T) void {
    @memmove(dest[0..src.len], src);
}

// ---------- output ----------
var pbuf: [8192]u8 = undefined;

// Opt-in stdout buffering. Enabled by main only for simple filter applets that never
// fork/exec/exit or touch fd 1 directly; everything else keeps unbuffered write(2).
var obuf: [64 * 1024]u8 = undefined;
var olen: usize = 0;
pub var buffered = false;
/// Where output goes in place of fd 1 and 2, in a worker process.
pub var sink: ?*const fn ([]const u8) void = null;
pub var err_sink: ?*const fn ([]const u8) void = null;

fn rawWrite(s: []const u8) void {
    if (sink) |f| return f(s);
    var n: usize = 0;
    while (n < s.len) {
        const rc = linux.write(1, s.ptr + n, s.len - n);
        switch (errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                n += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}

pub fn flush() void {
    if (olen > 0) {
        const n = olen;
        olen = 0;
        rawWrite(obuf[0..n]);
    }
}

/// Buffer stdout for the rest of an applet that writes many small pieces, unless a person is
/// watching. Pass the result to endBuffer(). flush() before starting a child process.
pub fn beginBuffer() bool {
    const was = buffered;
    if (!was) {
        var tio: linux.termios = undefined;
        buffered = !ok(linux.tcgetattr(1, &tio));
    }
    return was;
}
/// Buffer the output of one short command, a terminal or not, so that it goes out in one
/// write(2) when it ends (an error message still comes after what was written before it).
pub fn collect() bool {
    const was = buffered;
    buffered = true;
    return was;
}
pub fn endBuffer(was: bool) void {
    if (!was) flush();
    buffered = was;
}

pub fn out(s: []const u8) void {
    if (s.len == 0) return;
    if (!buffered) return rawWrite(s);
    if (s.len >= obuf.len) {
        flush();
        return rawWrite(s);
    }
    if (olen + s.len > obuf.len) flush();
    @memcpy(obuf[olen .. olen + s.len], s);
    olen += s.len;
}

pub inline fn outf(comptime fmt: []const u8, args: anytype) void {
    out(bufPrint(&pbuf, fmt, args) catch return);
}

// ---------- stderr ----------
pub fn err(s: []const u8) void {
    flush(); // keep stdout/stderr ordering when stdout is buffered
    if (err_sink) |f| return f(s);
    _ = linux.write(2, s.ptr, s.len);
}

// set /proc/self/comm so ps/killall see the applet name, not "cmdbox"
pub fn setProcName(name: []const u8) void {
    var buf: [16]u8 = @splat(0);
    const n = @min(name.len, 15);
    @memcpy(buf[0..n], name[0..n]);
    _ = linux.prctl(15, @intFromPtr(&buf), 0, 0, 0); // PR_SET_NAME
}

pub inline fn errf(comptime fmt: []const u8, args: anytype) void {
    formatting.withText(fmt, args, err);
}

// ---------- syscall errno ----------
pub fn errno(rc: usize) linux.E {
    return linux.errno(rc);
}

pub fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

pub fn strerr(e: linux.E) []const u8 {
    return switch (e) {
        .NXIO => "No such device or address",
        .OPNOTSUPP => "Operation not supported",
        .CONNREFUSED => "Connection refused",
        .CONNRESET => "Connection reset by peer",
        .TIMEDOUT => "Connection timed out",
        .NETUNREACH => "Network is unreachable",
        .HOSTUNREACH => "No route to host",
        .ADDRNOTAVAIL => "Cannot assign requested address",
        .ADDRINUSE => "Address already in use",
        .AFNOSUPPORT => "Address family not supported by protocol",
        .NETDOWN => "Network is down",
        .MSGSIZE => "Message too long",
        .NOTTY => "Inappropriate ioctl for device",
        .PERM => "Operation not permitted",
        .NOENT => "No such file or directory",
        .SRCH => "No such process",
        .AGAIN => "Resource temporarily unavailable",
        .NOMEM => "Out of memory",
        .BADF => "Bad file descriptor",
        .CHILD => "No child processes",
        .ACCES => "Permission denied",
        .FAULT => "Bad address",
        .BUSY => "Device or resource busy",
        .EXIST => "File exists",
        .NODEV => "No such device",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .INVAL => "Invalid argument",
        .MFILE => "Too many open files",
        .NOSPC => "No space left on device",
        .ROFS => "Read-only file system",
        .NAMETOOLONG => "File name too long",
        .NOTEMPTY => "Directory not empty",
        .LOOP => "Too many symbolic links",
        .PIPE => "Broken pipe",
        .NOSYS => "Function not implemented",
        else => "Unknown error",
    };
}

// ---------- memory / strings ----------
pub fn zstr(s: []const u8) [:0]u8 {
    const m = alloc.allocSentinel(u8, s.len, 0) catch @panic("oom");
    @memcpy(m[0..s.len], s);
    m[s.len] = 0;
    return m;
}

/// NUL-terminated copy of a path for the duration of one system call: on the stack unless it
/// is longer than PATH_MAX (which the kernel then reports as ENAMETOOLONG).
pub const PathZ = struct {
    buf: [PATH_MAX]u8 = undefined,
    heap: ?[:0]u8 = null,

    pub fn set(self: *PathZ, path: []const u8) [*:0]const u8 {
        if (path.len >= self.buf.len) {
            self.heap = zstr(path);
            return self.heap.?.ptr;
        }
        @memcpy(self.buf[0..path.len], path);
        self.buf[path.len] = 0;
        return self.buf[0..path.len :0].ptr;
    }
    pub fn deinit(self: *PathZ) void {
        if (self.heap) |h| alloc.free(h);
    }
};

/// Stable merge sort. std.mem.sort's block sort costs ~7 KiB of code per element type; this is
/// a few hundred bytes, needs scratch space for half the items and is linear on sorted input.
/// Merge sort: stable. Pointers are sorted, by code that all types share, and then the items put in order.
pub fn sort(comptime T: type, items: []T, ctx: anytype, comptime less: fn (@TypeOf(ctx), T, T) bool) void {
    const C = @TypeOf(ctx);
    const W = struct {
        fn before(cx: *const anyopaque, x: *const anyopaque, y: *const anyopaque) bool {
            const c: C = if (@sizeOf(C) == 0) undefined else @as(*const C, @ptrCast(@alignCast(cx))).*;
            return less(c, @as(*const T, @ptrCast(@alignCast(x))).*, @as(*const T, @ptrCast(@alignCast(y))).*);
        }
    };
    sortRaw(@ptrCast(items.ptr), items.len, @sizeOf(T), @ptrCast(&ctx), W.before);
}
const Order = struct {
    ctx: *const anyopaque,
    less: *const fn (*const anyopaque, *const anyopaque, *const anyopaque) bool,

    fn go(o: *const Order, a: [][*]u8, tmp: [][*]u8) void {
        if (a.len <= 8) {
            for (1..a.len) |i| {
                const x = a[i];
                var j = i;
                while (j > 0 and o.less(o.ctx, x, a[j - 1])) : (j -= 1) a[j] = a[j - 1];
                a[j] = x;
            }
            return;
        }
        const mid = a.len / 2;
        o.go(a[0..mid], tmp);
        o.go(a[mid..], tmp);
        if (!o.less(o.ctx, a[mid], a[mid - 1])) return;
        @memcpy(tmp[0..mid], a[0..mid]);
        var i: usize = 0;
        var j = mid;
        var k: usize = 0;
        while (i < mid) : (k += 1) {
            if (j < a.len and o.less(o.ctx, a[j], tmp[i])) {
                a[k] = a[j];
                j += 1;
            } else {
                a[k] = tmp[i];
                i += 1;
            }
        }
    }
};
fn sortRaw(items: [*]u8, n: usize, size: usize, ctx: *const anyopaque, less: *const fn (*const anyopaque, *const anyopaque, *const anyopaque) bool) void {
    if (n < 2) return;
    const list = alloc.alloc([*]u8, n + n / 2) catch @panic("oom");
    defer alloc.free(list);
    for (list[0..n], 0..) |*p, i| p.* = items + i * size;
    const o = Order{ .ctx = ctx, .less = less };
    o.go(list[0..n], list[n..]);
    const sorted = alloc.alloc(u8, n * size) catch @panic("oom");
    defer alloc.free(sorted);
    for (list[0..n], 0..) |p, i| @memcpy(sorted[i * size ..][0..size], p);
    @memcpy(items, sorted);
}

/// byte-wise order, for sort()
pub fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// tiny growable vector. Growing frees the old block (or resizes it in place), so slices of the
// items do not outlive a push; long-lived or large users should reserve, reuse the vector, or
// call deinit().
pub fn Vec(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []T = &.{},
        cap: usize = 0,
        a: std.mem.Allocator,

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .a = a };
        }
        pub fn push(self: *Self, x: T) void {
            if (self.items.len >= self.cap) self.grow(1);
            const n = self.items.len + 1;
            self.items = self.items.ptr[0..n];
            self.items[n - 1] = x;
        }
        pub fn reserve(self: *Self, extra: usize) void {
            if (self.items.len + extra > self.cap) self.grow(extra);
        }
        /// The code that grows is the same for all types.
        inline fn raw(self: *Self) *Raw {
            comptime for (.{ "items", "cap", "a" }) |f| std.debug.assert(@offsetOf(Self, f) == @offsetOf(Raw, f));
            return @ptrCast(self);
        }
        fn grow(self: *Self, extra: usize) void {
            growRaw(self.raw(), extra, @sizeOf(T), .of(T));
        }
        /// grow to exactly `extra` more elements (no power-of-two rounding)
        pub fn reserveExact(self: *Self, extra: usize) void {
            const need = self.items.len +| extra;
            if (need > self.cap) freeRaw(self.raw(), moveRaw(self.raw(), need, @sizeOf(T), .of(T)), @sizeOf(T), .of(T));
        }
        pub fn pushSlice(self: *Self, src: []const T) void {
            if (T != u8) return pushRaw(self.raw(), @ptrCast(src.ptr), src.len, @sizeOf(T), .of(T));
            const n = self.items.len;
            if (n + src.len > self.cap) return pushRaw(self.raw(), @ptrCast(src.ptr), src.len, @sizeOf(T), .of(T));
            self.items = self.items.ptr[0 .. n + src.len];
            @memcpy(self.items[n..], src);
        }
        pub fn pushN(self: *Self, x: T, k: usize) void {
            self.reserve(k);
            const n = self.items.len;
            self.items = self.items.ptr[0 .. n + k];
            @memset(self.items[n..], x);
        }
        pub fn pop(self: *Self) void {
            if (self.items.len > 0) self.items = self.items.ptr[0 .. self.items.len - 1];
        }
        pub fn deinit(self: *Self) void {
            if (self.cap > 0) self.a.free(self.items.ptr[0..self.cap]);
            self.items = &.{};
            self.cap = 0;
        }
        pub fn slice(self: *const Self) []T {
            return self.items;
        }
    };
}

/// A Vec of any type: `items` and `cap` count elements of `size` bytes.
const Raw = Vec(u8);
const Old = struct { ptr: [*]u8, cap: usize };
fn doubled(v: *const Raw, extra: usize) usize {
    const need = v.items.len +| extra;
    var nc = if (v.cap == 0) 16 else v.cap *| 2;
    while (nc < need) nc *|= 2;
    return nc;
}
/// Switch to a bigger buffer; returns the old one, for freeRaw().
fn moveRaw(v: *Raw, cap: usize, size: usize, alignment: std.mem.Alignment) Old {
    @branchHint(.cold);
    const nb = v.a.rawAlloc(cap *| size, alignment, @returnAddress()) orelse @panic("oom");
    @memcpy(nb[0 .. v.items.len * size], v.items.ptr);
    const old = Old{ .ptr = v.items.ptr, .cap = v.cap };
    v.items.ptr = nb;
    v.cap = cap;
    return old;
}
fn freeRaw(v: *Raw, old: Old, size: usize, alignment: std.mem.Alignment) void {
    if (old.cap > 0) v.a.rawFree(old.ptr[0 .. old.cap * size], alignment, @returnAddress());
}
/// The buffer may grow in place or be moved by the system (large ones are mappings).
noinline fn growRaw(v: *Raw, extra: usize, size: usize, alignment: std.mem.Alignment) void {
    @branchHint(.cold);
    const cap = doubled(v, extra);
    if (v.cap > 0) if (v.a.rawRemap(v.items.ptr[0 .. v.cap * size], alignment, cap *| size, @returnAddress())) |nb| {
        v.items.ptr = nb;
        v.cap = cap;
        return;
    };
    freeRaw(v, moveRaw(v, cap, size, alignment), size, alignment);
}
/// `src` may be a part of this Vec.
noinline fn pushRaw(v: *Raw, src: [*]const u8, count: usize, size: usize, alignment: std.mem.Alignment) void {
    const n = v.items.len;
    const old = if (n + count > v.cap) moveRaw(v, doubled(v, count), size, alignment) else Old{ .ptr = undefined, .cap = 0 };
    v.items.len = n + count;
    @memcpy(v.items.ptr[n * size ..][0 .. count * size], src);
    freeRaw(v, old, size, alignment);
}

// ---------- number formatting ----------
/// Append `v` in `base` (2, 8, 10 or 16, lower case), left-padded with `fill` to `width` columns.
pub fn putUint(o: *Vec(u8), v: u64, base: u8, width: usize, fill: u8) void {
    var tmp: [64]u8 = undefined;
    var i = tmp.len;
    var rest = v;
    if (base == 10) {
        while (rest > std.math.maxInt(u32)) : (rest /= 10) {
            i -= 1;
            tmp[i] = '0' + @as(u8, @intCast(rest % 10));
        }
        while (true) {
            // a small build does not turn a division by a constant into this by itself
            const q = rest * 0xCCCCCCCD >> 35;
            i -= 1;
            tmp[i] = '0' + @as(u8, @intCast(rest - q * 10));
            rest = q;
            if (rest == 0) break;
        }
    } else {
        const shift: u6 = @intCast(@ctz(base)); // 2, 8 or 16
        while (true) {
            i -= 1;
            tmp[i] = "0123456789abcdef"[@intCast(rest & (base - 1))];
            rest >>= shift;
            if (rest == 0) break;
        }
    }
    const digits = tmp[i..];
    if (digits.len < width) o.pushN(fill, width - digits.len);
    o.pushSlice(digits);
}

// ---------- parsing ----------
pub fn toInt(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        i = 1;
    } else if (s[0] == '+') i = 1;
    if (i >= s.len) return null;
    var v: i64 = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] < '0' or s[i] > '9') return null;
        v = v * 10 + (s[i] - '0');
    }
    return if (neg) -v else v;
}

pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// dir/name, without doubling a slash at the end of `dir`.
pub fn joinPath(dir: []const u8, name: []const u8) []const u8 {
    const slash = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.mem.concat(alloc, u8, &.{ dir, slash, name }) catch name;
}

pub fn basename(path: []const u8) []const u8 {
    if (path.len == 0) return ".";
    var s = path;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.eql(u8, s, "/")) return s;
    if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| return s[i + 1 ..];
    return s;
}

pub fn dirname(path: []const u8) []const u8 {
    var s = path;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| {
        if (i == 0) return "/";
        const parent = std.mem.trimEnd(u8, s[0..i], "/");
        return if (parent.len == 0) "/" else parent;
    }
    return ".";
}

// ---------- file io ----------
/// open(2) that takes files of 2 GiB and more on 32-bit targets too: without this flag the
/// kernel refuses to open them there, and to let others grow that large.
pub fn open(path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) usize {
    return linux.open(path, large(flags), mode);
}
pub fn openat(dir: i32, path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) usize {
    return linux.openat(dir, path, large(flags), mode);
}
fn large(flags: linux.O) linux.O {
    var f = flags;
    if (@sizeOf(usize) == 4) f.LARGEFILE = true;
    return f;
}
/// ioctl for the size of a block device in bytes, a u64; the number has the size of size_t in it.
pub const BLKGETSIZE64: u32 = if (@sizeOf(usize) == 4) 0x80041272 else 0x80081272;
/// ftruncate(2) with a 64-bit length everywhere.
pub fn truncate(fd: i32, len: u64) usize {
    return linux.ftruncate(fd, std.math.cast(i64, len) orelse std.math.maxInt(i64));
}

pub const File = struct {
    fd: std.posix.fd_t,

    pub fn open(path: []const u8, flags: std.posix.O, mode: u32) ?File {
        var z = PathZ{};
        defer z.deinit();
        const fd = std.posix.openatZ(std.posix.AT.FDCWD, z.set(path), large(flags), @intCast(mode)) catch return null;
        return .{ .fd = fd };
    }
    pub fn close(self: File) void {
        _ = linux.close(self.fd);
    }
    pub fn read(self: File, buf: []u8) usize {
        const rc = linux.read(self.fd, buf.ptr, buf.len);
        if (errno(rc) != .SUCCESS) return 0;
        return rc;
    }
    pub fn write(self: File, data: []const u8) bool {
        var n: usize = 0;
        while (n < data.len) {
            const rc = linux.write(self.fd, data.ptr + n, data.len - n);
            switch (errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    n += rc;
                },
                .INTR => continue,
                else => return false,
            }
        }
        return true;
    }
    pub fn size(self: File) u64 {
        const cur = seek(self.fd, 0, std.posix.SEEK.CUR) orelse return 0;
        const end = seek(self.fd, 0, std.posix.SEEK.END) orelse return 0;
        _ = seek(self.fd, @intCast(cur), std.posix.SEEK.SET);
        return end;
    }
};

/// lseek that works with 64-bit offsets on 32-bit targets too
pub fn seek(fd: i32, off: i64, whence: usize) ?u64 {
    if (@sizeOf(usize) == 4) {
        var res: u64 = 0;
        const rc = linux.llseek(fd, @bitCast(off), &res, whence);
        if (!ok(rc)) return null;
        return res;
    }
    const rc = linux.lseek(fd, off, whence);
    if (!ok(rc)) return null;
    return rc;
}

// ---------- statfs ----------
pub const Statfs = extern struct {
    type: i64, bsize: i64, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64,
    fsid: [2]i32, namelen: i64, frsize: i64, flags: i64, spare: [4]i64,
};
/// What statfs64 fills in on 32-bit processors: 84 bytes, the counts not aligned to 8.
const Statfs32 = extern struct {
    type: u32, bsize: u32, blocks: u64 align(4), bfree: u64 align(4), bavail: u64 align(4), files: u64 align(4), ffree: u64 align(4),
    fsid: [2]i32, namelen: u32, frsize: u32, flags: u32, spare: [4]u32,
};
pub fn statfs(path: []const u8) ?Statfs {
    var z = PathZ{};
    defer z.deinit();
    var s: Statfs = undefined;
    if (@sizeOf(usize) == 4) {
        comptime std.debug.assert(@sizeOf(Statfs32) == 84);
        var k: Statfs32 = undefined;
        if (!ok(linux.syscall3(.statfs64, @intFromPtr(z.set(path)), @sizeOf(Statfs32), @intFromPtr(&k)))) return null;
        inline for (@typeInfo(Statfs).@"struct".fields) |f| {
            if (comptime std.mem.eql(u8, f.name, "spare")) continue;
            @field(s, f.name) = @field(k, f.name);
        }
        return s;
    }
    if (!ok(linux.syscall2(.statfs, @intFromPtr(z.set(path)), @intFromPtr(&s)))) return null;
    return s;
}

// ---------- stat ----------
pub const Stat = struct {
    mode: u32,
    uid: u32,
    gid: u32,
    size: u64,
    blocks: u64,
    mtime: i64, // seconds since epoch
    mtime_nsec: u32,
    atime: i64,
    atime_nsec: u32,
    ctime: i64 = 0,
    ctime_nsec: u32 = 0,
    btime: i64 = -1,
    btime_nsec: u32 = 0,
    blksize: u32 = 4096,
    dev: u64,
    nlink: u32,
    rdev: u64,
    ino: u64,
};

pub fn stat(path: []const u8, follow: bool) ?Stat {
    return statAt(std.posix.AT.FDCWD, path, if (follow) 0 else 0x100);
}
pub fn statFd(fd: i32) ?Stat {
    return statAt(fd, "", 0x1000);
}
fn statAt(fd: i32, path: []const u8, flags: u32) ?Stat {
    var sx: linux.Statx = undefined;
    @memset(std.mem.asBytes(&sx), 0);
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .NLINK = true,
        .UID = true,
        .GID = true,
        .MTIME = true,
        .ATIME = true,
        .CTIME = true,
        .BTIME = true,
        .INO = true,
        .SIZE = true,
        .BLOCKS = true,
    };
    var z = PathZ{};
    defer z.deinit();
    if (!ok(linux.statx(fd, z.set(path), flags, mask, &sx))) return null;
    return .{
        .mode = @as(u32, sx.mode),
        .uid = sx.uid,
        .gid = sx.gid,
        .size = sx.size,
        .blocks = sx.blocks,
        .mtime = sx.mtime.sec,
        .mtime_nsec = sx.mtime.nsec,
        .atime = sx.atime.sec,
        .atime_nsec = sx.atime.nsec,
        .ctime = sx.ctime.sec,
        .ctime_nsec = sx.ctime.nsec,
        .btime = if (sx.mask.BTIME) sx.btime.sec else -1,
        .btime_nsec = if (sx.mask.BTIME) sx.btime.nsec else 0,
        .blksize = sx.blksize,
        .dev = @as(u64, sx.dev_major) << 32 | sx.dev_minor,
        .nlink = sx.nlink,
        .rdev = (@as(u64, sx.rdev_major & 0xfff) << 8) | @as(u64, sx.rdev_minor & 0xff) | (@as(u64, sx.rdev_minor & 0xffffff00) << 12) | (@as(u64, sx.rdev_major & 0xfffff000) << 32),
        .ino = sx.ino,
    };
}

pub fn isDir(path: []const u8) bool {
    const s = stat(path, true) orelse return false;
    return s.mode & linux.S.IFMT == linux.S.IFDIR;
}

// ---------- dir listing ----------
pub const DirEnt = struct {
    name: [:0]u8,
    typ: u8,
};

/// Lists a directory in raw readdir (getdents) order, like GNU find/du/ls -U do.
pub fn listDirRaw(path: []const u8, ents: *Vec(DirEnt)) bool {
    return listDirImpl(path, ents, false);
}

pub fn freeDir(ents: *Vec(DirEnt)) void {
    for (ents.items) |e| alloc.free(e.name);
    ents.deinit();
}

pub fn listDir(path: []const u8, ents: *Vec(DirEnt)) bool {
    return listDirImpl(path, ents, true);
}

fn listDirImpl(path: []const u8, ents: *Vec(DirEnt), sorted: bool) bool {
    var z = PathZ{};
    defer z.deinit();
    const fd = std.posix.openatZ(std.posix.AT.FDCWD, z.set(path), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch {
        return false;
    };
    defer _ = linux.close(fd);
    var buf: [32768]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (errno(rc) != .SUCCESS) return rc == 0;
        if (rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const de: *linux.dirent64 = @ptrCast(@alignCast(&buf[off]));
            const name_ptr: [*:0]const u8 = @ptrCast(&de.name);
            const name = std.mem.sliceTo(name_ptr, 0);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                const m = alloc.allocSentinel(u8, name.len, 0) catch break;
                @memcpy(m[0..name.len], name);
                ents.push(.{ .name = m, .typ = de.type });
            }
            off += de.reclen;
        }
    }
    if (!sorted) return true;
    sort(DirEnt, ents.items, {}, struct {
        fn lt(_: void, a: DirEnt, b: DirEnt) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return true;
}

// ---------- glob ----------
// fnmatch-lite: '*' = any run, '?' = any char
pub fn matchPat(pattern: []const u8, name: []const u8) bool {
    const fnmatch = @cImport({
        @cInclude("fnmatch.h");
    });
    const p = zstr(pattern);
    defer alloc.free(p);
    const n = zstr(name);
    defer alloc.free(n);
    return fnmatch.fnmatch(p, n, 0) == 0;
}

// ---------- passwd/group ----------
/// user name -> uid
pub fn findUser(name: []const u8) ?u32 {
    return findId("/etc/passwd", name);
}
/// group name -> gid
pub fn findGroup(name: []const u8) ?u32 {
    return findId("/etc/group", name);
}

fn findId(file: []const u8, name: []const u8) ?u32 {
    var f = File.open(file, .{ .ACCMODE = .RDONLY }, 0) orelse return null;
    defer f.close();
    var lr = LineReader.init(f);
    defer lr.deinit();
    while (lr.next()) |l| {
        // name:passwd:id:...
        var it = std.mem.splitScalar(u8, l, ':');
        if (!std.mem.eql(u8, it.first(), name)) continue;
        _ = it.next() orelse continue;
        const id = it.next() orelse continue;
        if (it.peek() == null) continue;
        const v = toInt(id) orelse return null;
        return if (v >= 0) @intCast(v) else null;
    }
    return null;
}


// buffered line reader for bulk text processing.
// Lines of any length are supported: a line wholly inside the chunk is returned
// zero-copy; one spanning chunks is accumulated in a heap buffer that grows on demand.
pub const LineReader = struct {
    f: File,
    chunk: [16384]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,
    line: []u8 = &.{},
    llen: usize = 0,

    pub fn init(f: File) LineReader {
        return .{ .f = f };
    }

    pub fn deinit(self: *LineReader) void {
        if (self.line.len > 0) alloc.free(self.line);
        self.line = &.{};
    }

    fn append(self: *LineReader, s: []const u8) void {
        if (self.llen + s.len > self.line.len) {
            const nc = @max(self.llen + s.len, self.line.len *| 2, 256);
            self.line = if (self.line.len == 0) alloc.alloc(u8, nc) catch @panic("oom") else alloc.realloc(self.line, nc) catch @panic("oom");
        }
        @memcpy(self.line[self.llen .. self.llen + s.len], s);
        self.llen += s.len;
    }

    /// next line without trailing \n; valid until the next call, caller must copy if retaining
    pub fn next(self: *LineReader) ?[]const u8 {
        self.llen = 0;
        while (true) {
            if (self.pos < self.end) {
                const rest = self.chunk[self.pos..self.end];
                if (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
                    self.pos += i + 1;
                    if (self.llen == 0) return rest[0..i];
                    self.append(rest[0..i]);
                    return self.line[0..self.llen];
                }
                self.append(rest);
                self.pos = self.end;
            }
            const r = self.f.read(&self.chunk);
            self.pos = 0;
            self.end = r;
            if (r == 0) {
                if (self.llen > 0) return self.line[0..self.llen];
                return null;
            }
        }
    }
};

pub fn readAllLines(f: *File, lines: *Vec([]const u8)) void {
    var lr = LineReader.init(f.*);
    defer lr.deinit();
    while (lr.next()) |l| {
        const m = alloc.alloc(u8, l.len) catch return;
        @memcpy(m, l);
        lines.push(m);
    }
}

pub fn isTty(fd: i32) bool {
    var t: linux.termios = undefined;
    return ok(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&t)));
}

// ---------- time ----------
pub fn nowSecs() i64 {
    var ts: linux.timespec = undefined;
    if (!ok(linux.clock_gettime(.REALTIME, &ts))) return 0;
    return ts.sec;
}

pub fn nowMonoNanos() i64 {
    var ts: linux.timespec = undefined;
    if (!ok(linux.clock_gettime(.MONOTONIC, &ts))) return 0;
    return ts.sec * 1_000_000_000 + ts.nsec;
}

// ---------- env ----------
pub var raw_argv: []const [*:0]const u8 = &.{};
pub var raw_env: []const ?[*:0]const u8 = &.{};
pub var extra_env: [256][:0]const u8 = undefined;
pub var extra_exported: [256]bool = @splat(false);
pub var extra_env_n: usize = 0;
fn envName(entry: []const u8) []const u8 {
    return entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse entry.len];
}
pub fn setEnv(name: []const u8, value: []const u8) void {
    putVar(name, value, true);
}
pub fn setVar(name: []const u8, value: []const u8) void {
    putVar(name, value, false);
}
fn putVar(name: []const u8, value: []const u8, exported: bool) void {
    const text = std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ name, value }, 0) catch return;
    for (extra_env[0..extra_env_n], 0..) |entry, i| if (std.mem.eql(u8, envName(entry), name)) {
        alloc.free(entry);
        extra_env[i] = text;
        extra_exported[i] = extra_exported[i] or exported;
        return;
    };
    if (extra_env_n == extra_env.len) return alloc.free(text);
    var inherited = false;
    for (raw_env) |entry| if (entry) |kv| {
        if (std.mem.eql(u8, envName(std.mem.sliceTo(kv, 0)), name)) inherited = true;
    };
    extra_env[extra_env_n] = text;
    extra_exported[extra_env_n] = inherited or exported;
    extra_env_n += 1;
}
pub fn unsetVar(name: []const u8) void {
    for (extra_env[0..extra_env_n], 0..) |entry, i| if (std.mem.eql(u8, envName(entry), name)) {
        const removed = alloc.dupeZ(u8, name) catch return;
        alloc.free(entry);
        extra_env[i] = removed;
        extra_exported[i] = false;
        return;
    };
    if (extra_env_n == extra_env.len) return;
    extra_env[extra_env_n] = alloc.dupeZ(u8, name) catch return;
    extra_exported[extra_env_n] = false;
    extra_env_n += 1;
}

pub fn getEnv(name: []const u8) ?[]const u8 {
    // exports take precedence
    var i: usize = extra_env_n;
    while (i > 0) {
        i -= 1;
        const kv = extra_env[i];
        if (std.mem.eql(u8, kv, name)) return null;
        if (kv.len > name.len and kv[name.len] == '=' and std.mem.eql(u8, kv[0..name.len], name))
            return kv[name.len + 1 ..];
    }
    for (raw_env) |kv| {
        const p = kv orelse continue;
        // compare the name first: measuring every entry would read the whole environment
        var k: usize = 0;
        while (k < name.len and p[k] == name[k]) k += 1;
        if (k == name.len and p[k] == '=') return std.mem.sliceTo(p + k + 1, 0);
    }
    return null;
}

// ---------- exec helpers ----------
/// Null-terminated exec vectors sized to the actual input, without truncation.
pub fn argvp(items: []const [:0]const u8) [*:null]const ?[*:0]const u8 {
    const values = alloc.allocSentinel(?[*:0]const u8, items.len, null) catch @panic("oom");
    for (items, 0..) |value, i| values[i] = value;
    return values.ptr;
}
pub fn envp(extra: []const []const u8) [*:null]const ?[*:0]const u8 {
    var entries = Vec([]const u8).init(alloc);
    for (raw_env) |entry| if (entry) |value| {
        mergeEnv(&entries, std.mem.sliceTo(value, 0));
    };
    for (extra_env[0..extra_env_n], 0..) |value, i| {
        if (extra_exported[i]) mergeEnv(&entries, value) else {
            var index: usize = 0;
            while (index < entries.items.len) {
                if (std.mem.eql(u8, envName(entries.items[index]), envName(value))) {
                    move([]const u8, entries.items[index .. entries.items.len - 1], entries.items[index + 1 ..]);
                    entries.items.len -= 1;
                } else index += 1;
            }
        }
    }
    for (extra) |value| mergeEnv(&entries, value);
    const values = alloc.allocSentinel(?[*:0]const u8, entries.items.len, null) catch @panic("oom");
    for (entries.items, 0..) |value, i| values[i] = zstr(value);
    return values.ptr;
}
fn mergeEnv(entries: *Vec([]const u8), value: []const u8) void {
    for (entries.items) |*entry| if (std.mem.eql(u8, envName(entry.*), envName(value))) {
        entry.* = value;
        return;
    };
    entries.push(value);
}

/// PATH search; returns null-terminated candidate on success
pub fn findInPath(name: []const u8, buf: []u8) ?[:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (ok(linux.access(zstr(name), 1))) {
            const m = alloc.allocSentinel(u8, name.len, 0) catch return null;
            @memcpy(m[0..name.len], name);
            return m;
        }
        return null;
    }
    const path_env = getEnv("PATH") orelse "/bin:/usr/bin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const cand = bufPrint(buf, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }) catch continue;
        if (ok(linux.access(zstr(cand), 1))) {
            const m = alloc.allocSentinel(u8, cand.len, 0) catch return null;
            @memcpy(m[0..cand.len], cand);
            return m;
        }
    }
    return null;
}

/// path of this executable via /proc/self/exe
pub fn selfExe() [:0]u8 {
    var buf: [PATH_MAX]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &buf, buf.len);
    if (ok(rc)) {
        const len: usize = @intCast(rc);
        const m = alloc.allocSentinel(u8, len, 0) catch @panic("oom");
        @memcpy(m[0..len], buf[0..len]);
        return m;
    }
    return zstr("/proc/self/exe");
}

// ---------- signals ----------
pub const signals = [_][]const u8{ "EXIT", "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "STKFLT", "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS" };

// Kernel time64 layout is independent of libc's time_t padding on 32-bit.
pub fn setTimes(path: []const u8, value: Stat, follow: bool) bool {
    const Time64 = extern struct { sec: i64, nsec: i64 };
    const times = [_]Time64{ .{ .sec = value.atime, .nsec = value.atime_nsec }, .{ .sec = value.mtime, .nsec = value.mtime_nsec } };
    var z = PathZ{};
    defer z.deinit();
    const rc = linux.syscall4(if (@sizeOf(usize) == 4) .utimensat_time64 else .utimensat, @bitCast(@as(isize, std.posix.AT.FDCWD)), @intFromPtr(z.set(path)), @intFromPtr(&times), if (follow) 0 else 0x100);
    return ok(rc);
}
pub fn umask(value: u32) u32 {
    return @intCast(linux.syscall1(.umask, value));
}

// ---------- filevercmp (gnulib; used by sort -V and ls -v) ----------
fn vOrder(ch: u8) i32 {
    if (std.ascii.isDigit(ch)) return 0;
    if (std.ascii.isAlphabetic(ch)) return ch;
    if (ch == '~') return -1;
    return @as(i32, ch) + 256;
}

fn verrevcmp(s1: []const u8, s2: []const u8) i32 {
    var p1: usize = 0;
    var p2: usize = 0;
    while (p1 < s1.len or p2 < s2.len) {
        var first_diff: i32 = 0;
        while ((p1 < s1.len and !std.ascii.isDigit(s1[p1])) or (p2 < s2.len and !std.ascii.isDigit(s2[p2]))) {
            const c1 = if (p1 == s1.len) 0 else vOrder(s1[p1]);
            const c2 = if (p2 == s2.len) 0 else vOrder(s2[p2]);
            if (c1 != c2) return c1 - c2;
            p1 += 1;
            p2 += 1;
        }
        while (p1 < s1.len and s1[p1] == '0') p1 += 1;
        while (p2 < s2.len and s2[p2] == '0') p2 += 1;
        while (p1 < s1.len and p2 < s2.len and std.ascii.isDigit(s1[p1]) and std.ascii.isDigit(s2[p2])) {
            if (first_diff == 0) first_diff = @as(i32, s1[p1]) - @as(i32, s2[p2]);
            p1 += 1;
            p2 += 1;
        }
        if (p1 < s1.len and std.ascii.isDigit(s1[p1])) return 1;
        if (p2 < s2.len and std.ascii.isDigit(s2[p2])) return -1;
        if (first_diff != 0) return first_diff;
    }
    return 0;
}

fn filePrefixLen(s: []const u8) usize {
    const n = s.len;
    var prefixlen: usize = 0;
    var i: usize = 0;
    while (true) {
        if (i == n) return prefixlen;
        i += 1;
        prefixlen = i;
        while (i + 1 < n and s[i] == '.' and (std.ascii.isAlphabetic(s[i + 1]) or s[i + 1] == '~')) {
            i += 2;
            while (i < n and (std.ascii.isAlphanumeric(s[i]) or s[i] == '~')) i += 1;
        }
    }
}

pub fn fileverCmp(a: []const u8, b: []const u8) std.math.Order {
    const r = fileverCmpInt(a, b);
    return if (r < 0) .lt else if (r > 0) .gt else .eq;
}

fn fileverCmpInt(a: []const u8, b: []const u8) i32 {
    if (a.len == 0) return if (b.len == 0) 0 else -1;
    if (b.len == 0) return 1;
    if (a[0] == '.') {
        if (b[0] != '.') return -1;
        const adot = a.len == 1;
        const bdot = b.len == 1;
        if (adot) return if (bdot) 0 else -1;
        if (bdot) return 1;
        const adotdot = a[1] == '.' and a.len == 2;
        const bdotdot = b[1] == '.' and b.len == 2;
        if (adotdot) return if (bdotdot) 0 else -1;
        if (bdotdot) return 1;
    } else if (b[0] == '.') return 1;
    const ap = filePrefixLen(a);
    const bp = filePrefixLen(b);
    const one_pass = ap == a.len and bp == b.len;
    const result = verrevcmp(a[0..ap], b[0..bp]);
    return if (result != 0 or one_pass) result else verrevcmp(a, b);
}

/// Does the environment ask for UTF-8? (for applets that do not go through setlocale)
pub fn utf8Locale() bool {
    const name = getEnv("LC_ALL") orelse getEnv("LC_CTYPE") orelse getEnv("LANG") orelse "";
    return std.ascii.indexOfIgnoreCase(name, "utf-8") != null or std.ascii.indexOfIgnoreCase(name, "utf8") != null;
}
