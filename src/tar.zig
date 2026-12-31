// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// GNU-style tar. Compression is done by this executable (or by any other
// program, -I) in a child process at the other end of a pipe.
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const proc = @import("proc.zig");
const tree = @import("tree.zig");
const datetime = @import("datetime.zig");
const regex = @import("regex.zig");
const linux = std.os.linux;
const S = linux.S;
const cfn = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("fnmatch.h");
});

const cpmv = @import("cpmv.zig");
const Mode = enum { none, create, list, extract, append, update, diff, concat, delete, test_label };
const Format = enum { gnu, pax, ustar, v7 };
const Exclude = struct { pat: []const u8, anchored: bool = false, wild: bool = true, slash: bool = true, icase: bool = false };
const Name = struct { text: []const u8, dir: usize, found: bool = false, glob: bool = false };
const Transform = struct { re: regex.Regex, with: []const u8, all: bool, nth: usize, names: bool = true, symlinks: bool = true, hardlinks: bool = true };

const Options = struct {
    mode: Mode = .none,
    file: ?[]const u8 = null,
    program: ?[]const u8 = null, // compression
    auto: bool = false,
    block: usize = 20,
    format: Format = .gnu,
    ignore_zeros: bool = false,
    null_names: bool = false,
    strip: usize = 0,
    deref: bool = false,
    hard_deref: bool = false,
    recurse: bool = true,
    one_fs: bool = false,
    sort: enum { none, name, inode } = .none,
    absolute: bool = false,
    sparse: bool = false,
    pax_delete: u.Vec([]const u8) = u.Vec([]const u8).init(u.alloc),
    uid: ?u32 = null,
    gid: ?u32 = null,
    uname: ?[]const u8 = null,
    gname: ?[]const u8 = null,
    chmod: ?[]const u8 = null,
    mtime: ?datetime.Ts = null,
    clamp: bool = false,
    newer: ?datetime.Ts = null,
    newer_ctime: bool = false,
    perms: ?bool = null,
    owner: ?bool = null,
    numeric: bool = false,
    touch: bool = false,
    stdout: bool = false,
    old: enum { unlink, keep, skip, newer, overwrite, first } = .unlink,
    keep_dir_link: bool = false,
    top: ?[]const u8 = null,
    top_auto: bool = false,
    verbose: usize = 0,
    totals: bool = false,
    block_numbers: bool = false,
    label: ?[]const u8 = null,
    command: ?[]const u8 = null, // --to-command
    backup: ?@TypeOf(@as(cpmv.Ctx, undefined).backup) = null,
    suffix: []const u8 = "~",
    remove: bool = false,
    full_time: bool = false,
    ask: bool = false,
    ignore_failed: bool = false,
    wild: bool = false,
    anchored: bool = false,
    show_transformed: bool = false,
};
var o = Options{};
var excludes = u.Vec(Exclude).init(u.alloc);
var names = u.Vec(Name).init(u.alloc);
var dirs = u.Vec([]const u8).init(u.alloc);
var transforms = u.Vec(Transform).init(u.alloc);
var status: u8 = 0;
var say_fd: i32 = 1; // where names go
var is_root = false;

fn fail(comptime fmt: []const u8, args: anytype) void {
    u.flush();
    u.errf("tar: " ++ fmt ++ "\n", args);
    status = 2;
}
fn warn(comptime fmt: []const u8, args: anytype) void {
    u.flush();
    u.errf("tar: " ++ fmt ++ "\n", args);
}
fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    fail(fmt, args);
    u.err("tar: Error is not recoverable: exiting now\n");
    std.process.exit(2);
}
fn hint(comptime fmt: []const u8, args: anytype) u8 {
    fail(fmt, args);
    u.err("Try 'tar --help' or 'tar --usage' for more information.\n");
    return 2;
}
fn say(t: []const u8) void {
    if (say_fd == 1) u.out(t) else _ = (u.File{ .fd = say_fd }).write(t);
}

/// Names the way ls --quoting-style=escape shows them.
fn quoted(name: []const u8) []const u8 {
    const utf8 = u.utf8Locale();
    var plain = true;
    for (name) |ch| if (ch < 32 or ch >= 127 or ch == '\\') {
        plain = false;
    };
    if (plain) return name;
    var out = u.Vec(u8).init(u.alloc);
    var i: usize = 0;
    while (i < name.len) {
        const ch = name[i];
        if (ch >= 128 and utf8) {
            const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            if (n > 1 and i + n <= name.len and std.unicode.utf8ValidateSlice(name[i..][0..n])) {
                const cp = std.unicode.utf8Decode(name[i..][0..n]) catch 0;
                if (cp >= 0xA0) {
                    out.pushSlice(name[i..][0..n]);
                    i += n;
                    continue;
                }
            }
        }
        i += 1;
        const esc: ?u8 = switch (ch) {
            '\n' => 'n',
            '\t' => 't',
            '\r' => 'r',
            7 => 'a',
            8 => 'b',
            11 => 'v',
            12 => 'f',
            '\\' => '\\',
            else => null,
        };
        if (esc) |e| {
            out.push('\\');
            out.push(e);
        } else if (ch < 32 or ch >= 127) {
            out.push('\\');
            u.putUint(&out, ch, 8, 3, '0');
        } else out.push(ch);
    }
    return out.items;
}

// ---------------------------------------------------------------- compression
fn byName(name: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ ".gz", "gzip" },   .{ ".tgz", "gzip" }, .{ ".taz", "gzip" }, .{ ".bz2", "bzip2" }, .{ ".tbz", "bzip2" }, .{ ".tbz2", "bzip2" }, .{ ".tz2", "bzip2" }, .{ ".xz", "xz" }, .{ ".txz", "xz" },
        .{ ".lzma", "lzma" }, .{ ".tlz", "lzma" }, .{ ".zst", "zstd" }, .{ ".tzst", "zstd" }, .{ ".Z", "compress" }, .{ ".taZ", "compress" }, .{ ".lz", "lzip" }, .{ ".lzo", "lzop" },
    };
    for (table) |t| if (std.mem.endsWith(u8, name, t[0])) return t[1];
    return null;
}
fn byMagic(d: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, d, "\x1f\x8b")) return "gzip";
    if (std.mem.startsWith(u8, d, "\x1f\x9d")) return "compress";
    if (std.mem.startsWith(u8, d, "LZIP")) return "lzip";
    if (std.mem.startsWith(u8, d, "\x89LZO")) return "lzop";
    if (std.mem.startsWith(u8, d, "BZh")) return "bzip2";
    if (std.mem.startsWith(u8, d, "\xfd7zXZ\x00")) return "xz";
    if (std.mem.startsWith(u8, d, "\x28\xb5\x2f\xfd")) return "zstd";
    if (std.mem.startsWith(u8, d, "\x5d\x00\x00")) return "lzma";
    return null;
}
/// Runs the compressor with `in` and `out` as its standard input and output.
fn filter(program: []const u8, decompress: bool, in: i32, out: i32, close: i32) usize {
    u.flush();
    const pid = linux.fork();
    if (!u.ok(pid)) fatal("Cannot fork: {s}", .{u.strerr(u.errno(pid))});
    if (pid != 0) return pid;
    // the descriptors may be 0 or 1 themselves
    const a = linux.fcntl(in, linux.F.DUPFD, 10);
    const b = linux.fcntl(out, linux.F.DUPFD, 10);
    _ = linux.close(close);
    _ = linux.dup2(@intCast(a), 0);
    _ = linux.dup2(@intCast(b), 1);
    _ = linux.close(@intCast(a));
    _ = linux.close(@intCast(b));
    var args = u.Vec([]const u8).init(u.alloc);
    var it = std.mem.tokenizeAny(u8, program, " \t");
    while (it.next()) |w| args.push(w);
    const own = for ([_][]const u8{ "gzip", "bzip2", "xz", "lzma", "zstd" }) |n| {
        if (u.same(program, n)) break true;
    } else false;
    if (decompress and u.same(program, "compress")) std.process.exit(proc.execSelf(&.{ "gzip", "-dc" }));
    if (own) {
        if (u.same(program, "lzma")) {
            args.items[0] = "xz";
            if (!decompress) args.push("--format=lzma");
        }
        args.push(if (decompress) "-dc" else "-c");
        if (u.same(program, "zstd")) args.push("-q");
        std.process.exit(proc.execSelf(args.items));
    }
    if (decompress) args.push("-d");
    std.process.exit(proc.exec("tar", args.items));
}

// ---------------------------------------------------------------- reading archives
const Reader = struct {
    fd: i32,
    pid: usize = 0,
    buf: []u8,
    pos: usize = 0,
    end: usize = 0,
    offset: u64 = 0, // of the next byte
    can_seek: bool = false,

    fn open(name: []const u8) Reader {
        var fd: i32 = 0;
        if (!u.same(name, "-")) {
            const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (!u.ok(rc)) fatal("{s}: Cannot open: {s}", .{ quoted(name), u.strerr(u.errno(rc)) });
            fd = @intCast(rc);
        } else if (u.isTty(0)) fatal("Refusing to read archive contents from terminal (missing -f option?)", .{});
        const st = u.statFd(fd);
        const regular = st != null and st.?.mode & S.IFMT == S.IFREG;
        if (st != null and st.?.mode & S.IFMT == S.IFDIR) {
            warn("{s}: Cannot read: Is a directory", .{quoted(name)});
            fatal("At beginning of tape, quitting now", .{});
        }
        var r = Reader{ .fd = fd, .buf = u.alloc.alloc(u8, 1 << 17) catch @panic("oom"), .can_seek = regular };
        var program = o.program;
        if (regular) { // what the data says counts more than the option
            const from = u.seek(fd, 0, linux.SEEK.CUR) orelse 0;
            var head: [512]u8 = undefined;
            const n = linux.pread(fd, &head, head.len, @intCast(from));
            if (u.ok(n)) {
                const found = byMagic(head[0..n]);
                if (found != null and !(n == 512 and goodSum(&head))) {
                    if (program == null or byName2(program.?)) program = found;
                } else if (program != null and byName2(program.?) and (n == 512 and goodSum(&head))) program = null;
            }
        }
        if (program) |p| {
            var fds: [2]i32 = undefined;
            if (!u.ok(linux.pipe2(&fds, .{ .CLOEXEC = true }))) fatal("Cannot make a pipe", .{});
            r.pid = filter(p, true, fd, fds[1], fds[0]);
            _ = linux.close(fds[1]);
            if (fd != 0) _ = linux.close(fd);
            r.fd = fds[0];
            r.can_seek = false;
        } else if (r.peek(6).len > 0) {
            if (byMagic(r.peek(6))) |p| if (!(r.peek(512).len == 512 and goodSum(r.peek(512)[0..512])))
                fatal("Archive is compressed. Use {s} option", .{if (u.same(p, "gzip")) "-z" else if (u.same(p, "bzip2")) "-j" else if (u.same(p, "xz")) "-J" else if (u.same(p, "zstd")) "--zstd" else if (u.same(p, "compress")) "-Z" else if (u.same(p, "lzip")) "--lzip" else if (u.same(p, "lzop")) "--lzop" else "--lzma"});
        }
        return r;
    }
    fn byName2(p: []const u8) bool {
        for ([_][]const u8{ "gzip", "bzip2", "xz", "lzma", "zstd", "compress", "lzip", "lzop" }) |n| if (u.same(p, n)) return true;
        return false;
    }
    fn peek(self: *Reader, n: usize) []const u8 {
        if (self.end - self.pos < n) {
            u.move(u8, self.buf[0 .. self.end - self.pos], self.buf[self.pos..self.end]);
            self.end -= self.pos;
            self.pos = 0;
            while (self.end < n) {
                const rc = linux.read(self.fd, self.buf.ptr + self.end, self.buf.len - self.end);
                if (u.errno(rc) == .INTR) continue;
                if (!u.ok(rc)) fatal("Read error at byte {d}: {s}", .{ self.offset, u.strerr(u.errno(rc)) });
                if (rc == 0) break;
                self.end += rc;
            }
        }
        return self.buf[self.pos..@min(self.end, self.pos + n)];
    }
    fn block(self: *Reader) ?*const [512]u8 {
        const d = self.peek(512);
        if (d.len == 0) return null;
        if (d.len < 512) eof();
        self.pos += 512;
        self.offset += 512;
        return d[0..512];
    }
    fn eof() noreturn {
        fatal("Unexpected EOF in archive", .{});
    }
    /// The next part of at most `n` bytes.
    fn some(self: *Reader, n: u64) []const u8 {
        if (self.end == self.pos) _ = self.peek(1);
        const k: usize = @intCast(@min(n, self.end - self.pos));
        if (k == 0) {
            eof();
        }
        const d = self.buf[self.pos..][0..k];
        self.pos += k;
        self.offset += k;
        return d;
    }
    fn skip(self: *Reader, count: u64) void {
        var n = count;
        const have = @min(n, self.end - self.pos);
        self.pos += @intCast(have);
        self.offset += have;
        n -= have;
        if (n > 1 << 16 and self.can_seek) {
            // stay one byte short: reading that tells whether it is all there
            if (u.seek(self.fd, @intCast(n - 1), linux.SEEK.CUR) != null) {
                self.offset += n - 1;
                n = 1;
            }
        }
        while (n > 0) n -= self.some(n).len;
    }
    fn close(self: *Reader) void {
        if (self.pid != 0) {
            // let the other side finish
            while (true) {
                const rc = linux.read(self.fd, self.buf.ptr, self.buf.len);
                if (u.errno(rc) == .INTR) continue;
                if (!u.ok(rc) or rc == 0) break;
            }
            _ = linux.close(self.fd);
            const rc = proc.wait(self.pid);
            if (rc != 0) {
                fatal("Child returned status {d}", .{rc});
            }
        } else if (self.fd != 0) _ = linux.close(self.fd);
    }
};
fn goodSum(h: *const [512]u8) bool {
    var sum: i64 = 0;
    var signed: i64 = 0;
    for (h, 0..) |b, i| {
        const v: u8 = if (i >= 148 and i < 156) ' ' else b;
        sum += v;
        signed += @as(i8, @bitCast(v));
    }
    const want = parseNum(h[148..156]);
    return want == sum or want == signed;
}
fn parseNum(field: []const u8) i64 {
    if (field[0] & 0x80 != 0) { // base 256
        var v: i128 = if (field[0] & 0x40 != 0) -1 else 0;
        v = v << 6 | (field[0] & 0x3f);
        for (field[1..]) |b| v = std.math.shl(i128, v, 8) | b;
        return std.math.cast(i64, v) orelse if (v < 0) std.math.minInt(i64) else std.math.maxInt(i64);
    }
    var v: i64 = 0;
    for (std.mem.trim(u8, std.mem.sliceTo(field, 0), " ")) |ch| {
        if (ch < '0' or ch > '7') break;
        v = v *| 8 +| (ch - '0');
    }
    return v;
}
fn cstr(field: []const u8) []const u8 {
    return u.alloc.dupe(u8, std.mem.sliceTo(field, 0)) catch @panic("oom");
}
const Hole = struct { off: u64, len: u64 }; // a piece of data in a sparse file
const Entry = struct {
    kind: u8 = '0',
    name: []const u8 = "",
    link: []const u8 = "",
    mode: u32 = 0,
    uid: i64 = 0,
    gid: i64 = 0,
    uname: []const u8 = "",
    gname: []const u8 = "",
    size: u64 = 0, // of the file
    stored: u64 = 0, // in the archive
    mtime: datetime.Ts = .{ .sec = 0 },
    atime: ?datetime.Ts = null,
    major: u32 = 0,
    minor: u32 = 0,
    sparse: ?[]const Hole = null,
    start: u64 = 0, // where its first header is

    fn isDir(self: *const Entry) bool {
        return self.kind == '5' or self.kind == 'D';
    }
    fn isFile(self: *const Entry) bool {
        return switch (self.kind) {
            '1', '2', '3', '4', '5', '6', 'D', 'V' => false,
            else => true,
        };
    }
    fn padded(self: *const Entry) u64 {
        return std.mem.alignForward(u64, self.stored, 512);
    }
    fn fullMode(self: *const Entry) u32 {
        return self.mode & 0o7777 | @as(u32, switch (self.kind) {
            '5', 'D' => S.IFDIR,
            '2' => S.IFLNK,
            '3' => S.IFCHR,
            '4' => S.IFBLK,
            '6' => S.IFIFO,
            else => S.IFREG,
        });
    }
};
fn stamp(s: []const u8) datetime.Ts {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    var t = datetime.Ts{ .sec = std.fmt.parseInt(i64, s[0..dot], 10) catch 0 };
    if (dot < s.len) {
        var scale: i64 = 100_000_000;
        for (s[dot + 1 ..]) |ch| {
            if (!std.ascii.isDigit(ch)) break;
            t.nsec += (ch - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
        if (s[0] == '-' and t.nsec > 0) {
            t.sec -= 1;
            t.nsec = 1_000_000_000 - t.nsec;
        }
    }
    return t;
}
var globals = std.StringHashMap([]const u8).init(u.alloc);

fn body(r: *Reader, size: u64) []u8 {
    if (size > 64 << 20) fatal("Malformed extended header", .{});
    const d = u.alloc.alloc(u8, @intCast(size)) catch @panic("oom");
    var at: usize = 0;
    while (at < d.len) {
        const part = r.some(d.len - at);
        @memcpy(d[at..][0..part.len], part);
        at += part.len;
    }
    r.skip(std.mem.alignForward(u64, size, 512) - size);
    return d;
}
/// The next member, or null at the end of the archive.
fn next(r: *Reader) ?Entry {
    var long_name: ?[]const u8 = null;
    var long_link: ?[]const u8 = null;
    var pax = std.StringHashMap([]const u8).init(u.alloc);
    var map = u.Vec(Hole).init(u.alloc);
    var start = r.offset;
    var lost = false;
    while (true) {
        const at = r.offset;
        if (at == 0 and r.peek(512).len < 512) {
            r.skip(r.peek(512).len);
            fail("This does not look like a tar archive", .{});
            return null;
        }
        const h = r.block() orelse return null;
        if (std.mem.allEqual(u8, h, 0)) {
            if (o.ignore_zeros) {
                start = r.offset;
                continue;
            }
            const second = r.peek(512);
            if (second.len == 512 and !std.mem.allEqual(u8, second, 0) or second.len == 0)
                warn("A lone zero block at {d}", .{r.offset / 512});
            r.offset = at; // where to write more
            return null;
        }
        if (!goodSum(h)) {
            if (at == 0) fail("This does not look like a tar archive", .{});
            if (!lost) fail("Skipping to next header", .{});
            lost = true;
            start = r.offset;
            continue;
        }
        lost = false;
        const size: u64 = @intCast(@max(0, parseNum(h[124..136])));
        const kind = h[156];
        switch (kind) {
            'L' => {
                long_name = std.mem.sliceTo(body(r, size), 0);
                continue;
            },
            'K' => {
                long_link = std.mem.sliceTo(body(r, size), 0);
                continue;
            },
            'x', 'X', 'g' => {
                const into = if (kind == 'g') &globals else &pax;
                records(body(r, size), into, &map);
                if (kind == 'g') start = r.offset;
                continue;
            },
            else => {},
        }
        const ustar = std.mem.eql(u8, h[257..262], "ustar");
        const gnu = std.mem.eql(u8, h[257..265], "ustar  \x00");
        var e = Entry{ .start = start, .kind = if (kind == 0 or kind == '7') '0' else kind, .size = size, .stored = size };
        e.name = cstr(h[0..100]);
        if (ustar and !gnu and h[345] != 0) e.name = u.allocPrint(u.alloc, "{s}/{s}", .{ std.mem.sliceTo(h[345..500], 0), e.name }) catch @panic("oom");
        e.link = cstr(h[157..257]);
        e.mode = @truncate(@as(u64, @bitCast(parseNum(h[100..108]))));
        e.uid = parseNum(h[108..116]);
        e.gid = parseNum(h[116..124]);
        e.mtime.sec = parseNum(h[136..148]);
        if (ustar) {
            e.uname = cstr(h[265..297]);
            e.gname = cstr(h[297..329]);
            e.major = @truncate(@as(u64, @bitCast(parseNum(h[329..337]))));
            e.minor = @truncate(@as(u64, @bitCast(parseNum(h[337..345]))));
        }
        if (long_name) |n| e.name = n;
        if (long_link) |n| e.link = n;
        if (kind == 'S') { // GNU: the map of a sparse file is in the header and behind it
            e.size = @intCast(@max(0, parseNum(h[483..495])));
            var more = h[482] != 0;
            var i: usize = 0;
            while (i < 4) : (i += 1) piece(&map, h[386 + 24 * i ..][0..24]);
            while (more) {
                const x = r.block() orelse Reader.eof();
                for (0..21) |k| piece(&map, x[24 * k ..][0..24]);
                more = x[504] != 0;
            }
            e.sparse = map.items;
        }
        for ([_]*std.StringHashMap([]const u8){ &globals, &pax }) |set| {
            var it = set.iterator();
            while (it.next()) |kv| {
                const k = kv.key_ptr.*;
                const v = kv.value_ptr.*;
                if (v.len == 0) continue;
                if (u.same(k, "path")) e.name = v;
                if (u.same(k, "linkpath")) e.link = v;
                if (u.same(k, "size")) {
                    e.stored = std.fmt.parseInt(u64, v, 10) catch 0;
                    e.size = e.stored;
                }
                if (u.same(k, "uid")) e.uid = std.fmt.parseInt(i64, v, 10) catch 0;
                if (u.same(k, "gid")) e.gid = std.fmt.parseInt(i64, v, 10) catch 0;
                if (u.same(k, "uname")) e.uname = v;
                if (u.same(k, "gname")) e.gname = v;
                if (u.same(k, "mtime")) e.mtime = stamp(v);
                if (u.same(k, "atime")) e.atime = stamp(v);
            }
        }
        if (pax.get("GNU.sparse.name")) |n| e.name = n;
        if (pax.get("GNU.sparse.realsize") orelse pax.get("GNU.sparse.size")) |v| {
            e.size = std.fmt.parseInt(u64, v, 10) catch 0;
            if (pax.get("GNU.sparse.major")) |major| if (u.same(major, "1")) {
                // version 1.0: the map comes before the data
                var line = u.Vec(u8).init(u.alloc);
                var want: ?u64 = null;
                var half: ?u64 = null;
                var used: u64 = 0;
                while (want == null or map.items.len < want.?) {
                    const x = r.block() orelse Reader.eof();
                    used += 512;
                    for (x) |ch| {
                        if (ch != '\n') {
                            line.push(ch);
                            continue;
                        }
                        const v2 = std.fmt.parseInt(u64, line.items, 10) catch 0;
                        line.items.len = 0;
                        if (want == null) want = v2 else if (half) |f| {
                            map.push(.{ .off = f, .len = v2 });
                            half = null;
                        } else half = v2;
                        if (map.items.len == want.?) break;
                    }
                }
                e.stored -|= used;
            };
            if (pax.get("GNU.sparse.map")) |spec| {
                var it = std.mem.splitScalar(u8, spec, ',');
                while (it.next()) |a| {
                    const b = it.next() orelse break;
                    map.push(.{ .off = std.fmt.parseInt(u64, a, 10) catch 0, .len = std.fmt.parseInt(u64, b, 10) catch 0 });
                }
            }
            e.sparse = map.items;
        }
        if (e.sparse) |pieces| {
            var sum: u64 = 0;
            for (pieces) |x| {
                if (x.off +| x.len > e.size) fatal("{s}: invalid sparse archive member", .{quoted(e.name)});
                sum += x.len;
            }
            if (sum > e.stored) fatal("{s}: invalid sparse archive member", .{quoted(e.name)});
        }
        // old archives mark directories only by the name
        if (e.kind == '0' and std.mem.endsWith(u8, e.name, "/")) e.kind = '5';
        switch (e.kind) {
            '1', '2', '3', '4', '6' => {
                if (e.kind != '1') e.stored = 0;
                e.size = 0;
                if (e.kind == '1' and e.stored > 0) e.size = e.stored;
            },
            '5' => {
                e.stored = 0;
                e.size = 0;
            },
            else => {},
        }
        return e;
    }
}
fn piece(map: *u.Vec(Hole), d: *const [24]u8) void {
    if (d[0] == 0) return;
    const off = parseNum(d[0..12]);
    const len = parseNum(d[12..24]);
    if (off >= 0 and len >= 0) map.push(.{ .off = @intCast(off), .len = @intCast(len) });
}
fn records(d: []const u8, into: *std.StringHashMap([]const u8), map: *u.Vec(Hole)) void {
    var p: usize = 0;
    var off: ?u64 = null;
    while (p < d.len and d[p] != 0) {
        const sp = std.mem.indexOfScalarPos(u8, d, p, ' ') orelse break;
        const len = std.fmt.parseInt(usize, d[p..sp], 10) catch break;
        if (len <= sp - p + 1 or len > d.len - p) break;
        const rec = d[sp + 1 .. p + len - 1];
        p += len;
        const eq = std.mem.indexOfScalar(u8, rec, '=') orelse continue;
        const k = rec[0..eq];
        const v = rec[eq + 1 ..];
        if (u.same(k, "GNU.sparse.offset")) off = std.fmt.parseInt(u64, v, 10) catch null;
        if (u.same(k, "GNU.sparse.numbytes")) if (off) |x| {
            map.push(.{ .off = x, .len = std.fmt.parseInt(u64, v, 10) catch 0 });
            off = null;
        };
        into.put(k, v) catch @panic("oom");
    }
    if (p < d.len and d[p] != 0) fail("Malformed extended header: missing length", .{});
}

// ---------------------------------------------------------------- choosing members
const FNM_CASEFOLD = 0x10; // a GNU extension, also in musl
fn fnmatch(e: Exclude, name: []const u8) bool {
    var flags: c_int = cfn.FNM_LEADING_DIR;
    if (!e.slash) flags |= cfn.FNM_PATHNAME;
    if (e.icase) flags |= FNM_CASEFOLD;
    const p = if (e.wild) u.zstr(e.pat) else literal: {
        var t = u.Vec(u8).init(u.alloc);
        for (e.pat) |ch| {
            if (std.mem.indexOfScalar(u8, "*?[\\", ch) != null) t.push('\\');
            t.push(ch);
        }
        defer t.deinit();
        break :literal u.zstr(t.items);
    };
    defer u.alloc.free(p);
    const n = u.zstr(std.mem.trimEnd(u8, name, "/"));
    defer u.alloc.free(n);
    var i: usize = 0;
    while (true) {
        if (cfn.fnmatch(p, n.ptr + i, flags) == 0) return true;
        if (e.anchored) return false;
        i = (std.mem.indexOfScalarPos(u8, n, i, '/') orelse return false) + 1;
    }
}
fn excluded(name: []const u8) bool {
    for (excludes.items) |e| if (fnmatch(e, name)) return true;
    return false;
}
fn wanted(name: []const u8) ?*Name {
    const plain = std.mem.trimEnd(u8, name, "/");
    for (names.items) |*n| {
        const want = std.mem.trimEnd(u8, n.text, "/");
        if (n.glob) {
            if (fnmatch(.{ .pat = want, .anchored = o.anchored or true }, name)) {
                if (!o.recurse and cfn.fnmatch(u.zstr(want), u.zstr(plain), 0) != 0) continue;
                n.found = true;
                return n;
            }
        } else if (std.mem.startsWith(u8, plain, want) and (plain.len == want.len or o.recurse and (plain[want.len] == '/' or want.len == 0 or want[want.len - 1] == '/'))) {
            n.found = true;
            return n;
        }
    }
    return null;
}
fn older(t: datetime.Ts, than: datetime.Ts) bool {
    return t.sec < than.sec or t.sec == than.sec and t.nsec < than.nsec;
}
fn select(e: *const Entry) bool {
    if (o.label) |l| if (e.start == 0 and !(e.kind == 'V' and u.matchPat(l, e.name))) fatal("{s} not labeled to match '{s}'", .{ if (e.kind == 'V') "Volume" else "Archive", l });
    if (names.items.len > 0 and wanted(e.name) == null) return false;
    if (o.newer) |n| if (!e.isDir() and older(e.mtime, n)) return false;
    return !excluded(e.name);
}
fn missing() void {
    for (names.items) |n| if (!n.found) fail("{s}: Not found in archive", .{quoted(n.text)});
}

// ---------------------------------------------------------------- names
fn addTransform(text_in: []const u8) bool {
    var it = text_in;
    while (it.len > 0) {
        if (it[0] == ';' or it[0] == ' ') {
            it = it[1..];
            continue;
        }
        if (it.len < 4 or it[0] != 's') return false;
        const d = it[1];
        var parts: [2]u.Vec(u8) = .{ .init(u.alloc), .init(u.alloc) };
        var i: usize = 2;
        for (&parts) |*part| {
            while (i < it.len and it[i] != d) : (i += 1) {
                if (it[i] == '\\' and i + 1 < it.len) {
                    if (it[i + 1] != d) part.push('\\');
                    i += 1;
                }
                part.push(it[i]);
            }
            if (i >= it.len) return false;
            i += 1;
        }
        var t = Transform{ .re = undefined, .with = parts[1].items, .all = false, .nth = 1 };
        var extended = false;
        var icase = false;
        while (i < it.len and it[i] != ';') : (i += 1) switch (it[i]) {
            'g' => t.all = true,
            'i', 'I' => icase = true,
            'x' => extended = true,
            '1'...'9' => t.nth = it[i] - '0',
            'r' => t.names = true,
            'R' => t.names = false,
            's' => t.symlinks = true,
            'S' => t.symlinks = false,
            'h' => t.hardlinks = true,
            'H' => t.hardlinks = false,
            else => return false,
        };
        t.re = regex.Regex.init(parts[0].items, extended, icase) orelse return false;
        transforms.push(t);
        it = it[i..];
    }
    return true;
}
const Role = enum { name, symlink, hardlink };
fn transform(name_in: []const u8, role: Role) []const u8 {
    if (transforms.items.len == 0) return name_in;
    if (role == .name and name_in.len > 1 and name_in[name_in.len - 1] == '/')
        return u.allocPrint(u.alloc, "{s}/", .{transform(std.mem.trimEnd(u8, name_in, "/"), role)}) catch @panic("oom");
    var name = name_in;
    for (transforms.items) |*t| {
        if (!switch (role) {
            .name => t.names,
            .symlink => t.symlinks,
            .hardlink => t.hardlinks,
        }) continue;
        var out = u.Vec(u8).init(u.alloc);
        var at: usize = 0;
        var count: usize = 0;
        while (at <= name.len) {
            const m = t.re.find(name, at) orelse break;
            count += 1;
            if (count >= t.nth) {
                out.pushSlice(name[at..m.start]);
                var i: usize = 0;
                var upper: u8 = 0;
                while (i < t.with.len) : (i += 1) {
                    const ch = t.with[i];
                    var piece_: []const u8 = t.with[i..][0..1];
                    if (ch == '&') piece_ = name[m.start..m.end] else if (ch == '\\' and i + 1 < t.with.len) {
                        i += 1;
                        const x = t.with[i];
                        switch (x) {
                            '0'...'9' => piece_ = if (m.groups[x - '0']) |k| name[k.start..k.end] else "",
                            'U', 'L', 'E', 'u', 'l' => {
                                upper = x;
                                continue;
                            },
                            'n' => piece_ = "\n",
                            else => piece_ = t.with[i..][0..1],
                        }
                    }
                    for (piece_) |b| {
                        out.push(switch (upper) {
                            'U', 'u' => std.ascii.toUpper(b),
                            'L', 'l' => std.ascii.toLower(b),
                            else => b,
                        });
                        if (upper == 'u' or upper == 'l') upper = 0;
                    }
                }
            } else out.pushSlice(name[at..m.end]);
            at = m.end;
            if (m.end == m.start) {
                if (at < name.len) out.push(name[at]);
                at += 1;
            }
            if (count >= t.nth and !t.all) break;
        }
        if (at < name.len) out.pushSlice(name[at..]);
        name = out.items;
    }
    return name;
}
/// Without the first parts; null if nothing is left.
fn strip(name: []const u8) ?[]const u8 {
    var s = name;
    for (0..o.strip) |_| {
        s = std.mem.trimStart(u8, s, "/");
        const at = std.mem.indexOfScalar(u8, s, '/') orelse return null;
        s = std.mem.trimStart(u8, s[at..], "/");
    }
    return if (s.len == 0) null else s;
}
var told: [2]std.StringHashMap(void) = .{ .init(u.alloc), .init(u.alloc) };
/// Without a leading "/" and everything up to a "..".
fn relative(name: []const u8, link: bool) []const u8 {
    if (o.absolute) return name;
    var cut: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        const end = std.mem.indexOfScalarPos(u8, name, i, '/') orelse name.len;
        if (u.same(name[i..end], "..")) cut = @min(name.len, end + 1);
        i = end + 1;
    }
    while (cut < name.len and name[cut] == '/') cut += 1;
    if (cut > 0) {
        const prefix = name[0..cut];
        const set = &told[@intFromBool(link)];
        if (!set.contains(prefix)) {
            set.put(u.alloc.dupe(u8, prefix) catch "", {}) catch {};
            warn("Removing leading `{s}' from {s}", .{ prefix, if (link) "hard link targets" else "member names" });
        }
    }
    return if (cut == name.len) "." else name[cut..];
}
fn hasDotDot(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |p| if (u.same(p, "..")) return true;
    return false;
}

// ---------------------------------------------------------------- listing
var ugs_width: usize = 19;
fn timeText(t: datetime.Ts) []const u8 {
    var out = u.Vec(u8).init(u.alloc);
    const tm = datetime.localtime(t.sec);
    datetime.format(if (o.full_time) (if (t.nsec != 0) "%Y-%m-%d %H:%M:%S.%N" else "%Y-%m-%d %H:%M:%S") else "%Y-%m-%d %H:%M", t, &tm, &out);
    return out.items;
}
fn show(e: *const Entry, name: []const u8) void {
    if (o.verbose < (if (o.mode == .list) @as(usize, 1) else 2)) {
        say(quoted(name));
        say("\n");
        return;
    }
    var mode = tree.modeText(e.fullMode());
    if (e.kind == '1') mode[0] = 'h';
    if (e.kind == '7') mode[0] = 'C';
    if (e.kind == 'V') mode[0] = 'V';
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [48]u8 = undefined;
    const user = if (o.numeric or e.uname.len == 0) u.bufPrint(&b1, "{d}", .{e.uid}) catch "" else e.uname;
    const group = if (o.numeric or e.gname.len == 0) u.bufPrint(&b2, "{d}", .{e.gid}) catch "" else e.gname;
    const size = if (e.kind == '3' or e.kind == '4') u.bufPrint(&b3, "{d},{d}", .{ e.major, e.minor }) catch "" else u.bufPrint(&b3, "{d}", .{e.size}) catch "";
    const pad = user.len + group.len + size.len + 2;
    ugs_width = @max(ugs_width, pad);
    var line = u.Vec(u8).init(u.alloc);
    defer line.deinit();
    line.pushSlice(&mode);
    line.push(' ');
    line.pushSlice(user);
    line.push('/');
    line.pushSlice(group);
    line.pushN(' ', ugs_width - pad + 1);
    line.pushSlice(size);
    line.push(' ');
    line.pushSlice(timeText(e.mtime));
    line.push(' ');
    line.pushSlice(quoted(name));
    if (e.kind == '2') {
        line.pushSlice(" -> ");
        line.pushSlice(quoted(e.link));
    } else if (e.kind == '1') {
        line.pushSlice(" link to ");
        line.pushSlice(quoted(e.link));
    } else if (e.kind == 'V') line.pushSlice("--Volume Header--");
    line.push('\n');
    say(line.items);
}
fn list(r: *Reader) void {
    const was = u.beginBuffer(); // one write(2) per name otherwise
    defer u.endBuffer(was);
    while (true) {
        const at = r.offset;
        const e = next(r) orelse break;
        if (select(&e)) {
            if (o.block_numbers) u.outf("block {d}: ", .{at / 512});
            const name = if (o.show_transformed) strip(transform(e.name, .name)) orelse if (e.isDir()) "/" else "" else e.name;
            if (name.len > 0) show(&e, name);
        }
        r.skip(e.padded());
    }
}

// ---------------------------------------------------------------- extracting
const Later = struct { path: []const u8, e: Entry };
const Placeholder = struct { path: []const u8, dev: u64, ino: u64, target: []const u8, e: Entry, more: u.Vec([]const u8) };
var late_dirs = u.Vec(Later).init(u.alloc);
var placeholders = u.Vec(Placeholder).init(u.alloc);
var mask: u32 = 0;

fn cannot(path: []const u8, what: []const u8, e: linux.E) void {
    fail("{s}: Cannot {s}: {s}", .{ quoted(path), what, u.strerr(e) });
}
fn attributes(path: []const u8, e: *const Entry, link: bool) void {
    if (o.owner orelse is_root) {
        var uid = std.math.cast(u32, e.uid) orelse 0;
        var gid = std.math.cast(u32, e.gid) orelse 0;
        if (!o.numeric) {
            if (e.uname.len > 0) uid = u.findUser(e.uname) orelse uid;
            if (e.gname.len > 0) gid = u.findGroup(e.gname) orelse gid;
        }
        if (o.uid) |x| uid = x;
        if (o.gid) |x| gid = x;
        const rc = linux.fchownat(linux.AT.FDCWD, u.zstr(path), uid, gid, 0x100);
        if (!u.ok(rc)) fail("{s}: Cannot change ownership to uid {d}, gid {d}: {s}", .{ quoted(path), uid, gid, u.strerr(u.errno(rc)) });
    }
    if (!link) {
        const mode = wantedMode(e);
        const rc = linux.chmod(u.zstr(path), mode);
        if (!u.ok(rc)) cannot(path, "change mode", u.errno(rc));
    }
    if (!o.touch) {
        const now = datetime.Ts{ .sec = u.nowSecs() };
        const at = e.atime orelse now;
        const st = u.Stat{ .mode = 0, .uid = 0, .gid = 0, .size = 0, .blocks = 0, .mtime = e.mtime.sec, .mtime_nsec = @intCast(e.mtime.nsec), .atime = at.sec, .atime_nsec = @intCast(at.nsec), .dev = 0, .nlink = 1, .rdev = 0, .ino = 0 };
        if (!u.setTimes(path, st, false) and !link) fail("{s}: Cannot utime", .{quoted(path)});
    }
}
fn wantedMode(e: *const Entry) u32 {
    var m = e.mode & 0o7777;
    if (o.chmod) |x| m = @import("mode.zig").apply(x, m, e.isDir(), mask) orelse m;
    if (!(o.perms orelse is_root)) m &= 0o777 & ~mask;
    return m;
}
fn parents(path: []const u8) void {
    var i: usize = 1;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |at| : (i = at + 1) _ = linux.mkdir(u.zstr(path[0..at]), 0o777);
}
/// Make room for a new file. False: leave the old one alone.
fn room(path: []const u8, e: *const Entry) bool {
    const st = u.stat(path, false) orelse return true;
    switch (o.old) {
        .skip => {
            if (o.verbose > 1) warn("{s}: skipping existing file", .{quoted(path)});
            return false;
        },
        .keep => {
            cannot(path, "open", .EXIST);
            return false;
        },
        .newer => if (!older(.{ .sec = st.mtime, .nsec = st.mtime_nsec }, e.mtime)) {
            warn("Current {s} is newer or same age", .{quoted(path)});
            return false;
        },
        .overwrite => if (st.mode & S.IFMT == S.IFREG and e.isFile()) return true,
        else => {},
    }
    if (o.backup) |how| if (st.mode & S.IFMT != S.IFDIR) {
        const to = cpmv.backupOf(path, how, o.suffix) orelse return false;
        const rn = linux.rename(u.zstr(path), u.zstr(to));
        if (!u.ok(rn)) {
            fail("{s}: Cannot rename to {s}: {s}", .{ quoted(path), quoted(to), u.strerr(u.errno(rn)) });
            return false;
        }
        if (o.verbose > 0) {
            const curly = u.utf8Locale();
            const left = if (curly) "‘" else "'";
            const right = if (curly) "’" else "'";
            for ([_][]const u8{ "Renaming ", left, quoted(path), right, " to ", left, quoted(to), right, "\n" }) |x| say(x);
        }
        return true;
    };
    const rc = if (st.mode & S.IFMT == S.IFDIR) linux.rmdir(u.zstr(path)) else linux.unlink(u.zstr(path));
    if (!u.ok(rc)) {
        cannot(path, if (st.mode & S.IFMT == S.IFDIR) "open" else "unlink", if (st.mode & S.IFMT == S.IFDIR) .EXIST else u.errno(rc));
        return false;
    }
    return true;
}
/// Retry an operation after making the directories above.
fn made(path: []const u8, first: usize, again: anytype) usize {
    if (u.errno(first) != .NOENT) return first;
    parents(path);
    return again.f(path);
}
fn copyOut(r: *Reader, e: *const Entry, fd: i32, path: []const u8, seekable: bool) void {
    var left = e.stored;
    var bad = false;
    const whole = [1]Hole{.{ .off = 0, .len = e.stored }};
    var at: u64 = 0;
    for (e.sparse orelse &whole) |p| {
        if (p.off > at) {
            if (seekable) _ = u.seek(fd, @intCast(p.off), linux.SEEK.SET) else zeros(fd, p.off - at);
        }
        var n = p.len;
        at = p.off + n;
        while (n > 0) {
            const d = r.some(n);
            n -= d.len;
            left -= d.len;
            if (!bad and !(u.File{ .fd = fd }).write(d)) {
                bad = true;
                fail("{s}: Cannot write: {s}", .{ quoted(path), "No space left on device" });
            }
        }
    }
    if (e.sparse != null and e.size > at) {
        if (!seekable) zeros(fd, e.size - at);
    }
    if (e.sparse != null and seekable) _ = linux.ftruncate(fd, @intCast(e.size));
    r.skip(left + e.padded() - e.stored);
}
fn zeros(fd: i32, count: u64) void {
    const z = &u.zeros;
    var n = count;
    while (n > 0) {
        const k: usize = @intCast(@min(n, z.len));
        if (!(u.File{ .fd = fd }).write(z[0..k])) return;
        n -= k;
    }
}
fn asked(what: []const u8, name: []const u8) bool {
    u.flush();
    u.errf("{s} {s}?", .{ what, quoted(name) });
    var b: [256]u8 = undefined;
    const tty = u.File.open("/dev/tty", .{ .ACCMODE = .RDONLY }, 0);
    const n = (tty orelse u.File{ .fd = 0 }).read(&b);
    return n > 0 and (b[0] == 'y' or b[0] == 'Y');
}
fn extract(r: *Reader) void {
    while (next(r)) |*e| {
        if (!select(e)) {
            r.skip(e.padded());
            continue;
        }
        var path = transform(e.name, .name);
        if (o.ask and !asked("extract", e.name)) {
            r.skip(e.padded());
            continue;
        }
        path = strip(path) orelse {
            r.skip(e.padded());
            continue;
        };
        if (!o.absolute) {
            if (hasDotDot(path)) {
                fail("{s}: Member name contains '..'", .{quoted(path)});
                r.skip(e.padded());
                continue;
            }
            path = relative(path, false);
        }
        if (o.top) |top| if (!std.mem.startsWith(u8, path, top) or path.len > top.len and path[top.len] != '/') {
            path = u.allocPrint(u.alloc, "{s}/{s}", .{ top, path }) catch @panic("oom");
        };
        if (o.verbose > 0) show(e, if (o.show_transformed) path else e.name);
        const plain = std.mem.trimEnd(u8, path, "/");
        one(r, e, if (plain.len == 0) "/" else plain);
    }
    finish();
}
fn one(r: *Reader, e: *const Entry, path: []const u8) void {
    const z = u.zstr(path);
    if (o.command) |cmd| {
        if (e.isFile()) toCommand(r, e, cmd, path) else r.skip(e.padded());
        return;
    }
    if (o.stdout) {
        if (e.isFile() or e.kind == '1' and e.stored > 0) {
            u.flush();
            copyOut(r, e, 1, path, false);
        } else r.skip(e.padded());
        return;
    }
    switch (e.kind) {
        '5', 'D' => {
            r.skip(e.padded());
            const op = struct {
                fn f(p: []const u8) usize {
                    return linux.mkdir(u.zstr(p), 0o700);
                }
            };
            var rc = made(path, op.f(path), op);
            if (u.errno(rc) == .EXIST) {
                const st = u.stat(path, false);
                const real = st != null and st.?.mode & S.IFMT == S.IFDIR;
                if (real or (o.keep_dir_link or u.same(path, ".")) and u.isDir(path)) {
                    if (o.old == .skip or o.old == .keep) return;
                    rc = 0;
                    // writable for us until all is done
                    if (st.?.mode & 0o700 != 0o700) _ = linux.chmod(z, st.?.mode & 0o7777 | 0o700);
                } else {
                    if (!room(path, e)) return;
                    rc = op.f(path);
                }
            }
            if (!u.ok(rc)) return cannot(path, "mkdir", u.errno(rc));
            late_dirs.push(.{ .path = path, .e = e.* });
        },
        '1' => {
            r.skip(e.padded());
            var target = transform(e.link, .hardlink);
            target = strip(target) orelse return;
            if (!o.absolute and hasDotDot(target)) return fail("{s}: Member name contains '..'", .{quoted(target)});
            target = relative(target, true);
            if (o.top) |top| if (!std.mem.startsWith(u8, target, top) or target.len > top.len and target[top.len] != '/') {
                target = u.allocPrint(u.alloc, "{s}/{s}", .{ top, target }) catch @panic("oom");
            };
            const from = u.stat(target, false);
            const here = u.stat(path, false);
            if (from != null and here != null and from.?.ino == here.?.ino and from.?.dev == here.?.dev) return;
            if (!room(path, e)) return;
            var rc = linux.linkat(linux.AT.FDCWD, u.zstr(target), linux.AT.FDCWD, z, 0);
            if (u.errno(rc) == .NOENT and from != null) {
                parents(path);
                rc = linux.linkat(linux.AT.FDCWD, u.zstr(target), linux.AT.FDCWD, z, 0);
            }
            if (!u.ok(rc)) return fail("{s}: Cannot hard link to '{s}': {s}", .{ quoted(path), quoted(target), u.strerr(u.errno(rc)) });
            for (placeholders.items) |*p| if (from.?.ino == p.ino and from.?.dev == p.dev) p.more.push(path);
        },
        '2' => {
            r.skip(e.padded());
            const target = transform(e.link, .symlink);
            if (!room(path, e)) return;
            if (!o.absolute and (target.len > 0 and target[0] == '/' or hasDotDot(target))) {
                // nothing may be written through it: an empty file holds its place until the end
                const op = struct {
                    fn f(p: []const u8) usize {
                        return u.open(u.zstr(p), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0);
                    }
                };
                const rc = made(path, op.f(path), op);
                if (!u.ok(rc)) return cannot(path, "open", u.errno(rc));
                const st = u.statFd(@intCast(rc));
                _ = linux.close(@intCast(rc));
                if (st) |x| placeholders.push(.{ .path = path, .dev = x.dev, .ino = x.ino, .target = target, .e = e.*, .more = .init(u.alloc) });
                return;
            }
            var rc = linux.symlink(u.zstr(target), z);
            if (u.errno(rc) == .NOENT) {
                parents(path);
                rc = linux.symlink(u.zstr(target), z);
            }
            if (!u.ok(rc)) return fail("{s}: Cannot create symlink to '{s}': {s}", .{ quoted(path), quoted(target), u.strerr(u.errno(rc)) });
            attributes(path, e, true);
        },
        '3', '4', '6' => {
            r.skip(e.padded());
            if (!room(path, e)) return;
            const dev: u32 = @truncate((e.minor & 0xff) | (e.major << 8) | (@as(u64, e.minor & ~@as(u32, 0xff)) << 12));
            var rc = linux.mknod(z, e.fullMode() & (S.IFMT | 0o700), dev);
            if (u.errno(rc) == .NOENT) {
                parents(path);
                rc = linux.mknod(z, e.fullMode() & (S.IFMT | 0o700), dev);
            }
            if (!u.ok(rc)) return cannot(path, if (e.kind == '6') "mkfifo" else "mknod", u.errno(rc));
            attributes(path, e, false);
        },
        'V', 'M' => r.skip(e.padded()),
        else => {
            if (!std.ascii.isDigit(e.kind) and e.kind != 'S') warn("{s}: Unknown file type '{c}', extracted as normal file", .{ quoted(path), e.kind });
            if (!room(path, e)) return r.skip(e.padded());
            const op = struct {
                fn f(p: []const u8) usize {
                    return u.open(u.zstr(p), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = o.old != .overwrite, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
                }
            };
            const rc = made(path, op.f(path), op);
            if (!u.ok(rc)) {
                cannot(path, "open", u.errno(rc));
                return r.skip(e.padded());
            }
            const fd: i32 = @intCast(rc);
            copyOut(r, e, fd, path, true);
            _ = linux.close(fd);
            attributes(path, e, false);
        },
    }
}
/// --to-command: a shell command with the file as its input, and what is known of it in the environment.
fn toCommand(r: *Reader, e: *const Entry, cmd: []const u8, path: []const u8) void {
    const m = linux.memfd_create("tar", linux.MFD.CLOEXEC);
    if (!u.ok(m)) fatal("Cannot make a temporary file", .{});
    const fd: i32 = @intCast(m);
    defer _ = linux.close(fd);
    copyOut(r, e, fd, path, false);
    _ = u.seek(fd, 0, linux.SEEK.SET);
    u.flush();
    const pid = linux.fork();
    if (!u.ok(pid)) fatal("Cannot fork: {s}", .{u.strerr(u.errno(pid))});
    if (pid == 0) {
        _ = linux.dup2(fd, 0);
        const f = u.allocPrint;
        const a = u.alloc;
        const env = [_][]const u8{
            f(a, "TAR_FILENAME={s}", .{path}) catch "",
            f(a, "TAR_REALNAME={s}", .{e.name}) catch "",
            "TAR_FILETYPE=f",
            f(a, "TAR_MODE=0{o}", .{e.mode}) catch "",
            f(a, "TAR_SIZE={d}", .{e.size}) catch "",
            f(a, "TAR_UID={d}", .{e.uid}) catch "",
            f(a, "TAR_GID={d}", .{e.gid}) catch "",
            f(a, "TAR_UNAME={s}", .{e.uname}) catch "",
            f(a, "TAR_GNAME={s}", .{e.gname}) catch "",
            f(a, "TAR_MTIME={d}", .{e.mtime.sec}) catch "",
            f(a, "TAR_ARCHIVE={s}", .{o.file.?}) catch "",
            f(a, "TAR_BLOCKING_FACTOR={d}", .{o.block}) catch "",
            "TAR_VERSION=1.35",
        };
        _ = linux.execve("/bin/sh", u.argvp(&.{ "/bin/sh", "-c", u.zstr(cmd) }), u.envp(&env));
        linux.exit_group(127);
    }
    const rc = proc.wait(pid);
    if (rc != 0) fail("{d}: Child returned status {d}", .{ pid, rc });
}
fn finish() void {
    for (placeholders.items) |*p| {
        p.more.push(p.path);
        var first: ?[]const u8 = null;
        for (p.more.items) |path| {
            const st = u.stat(path, false) orelse continue;
            if (st.ino != p.ino or st.dev != p.dev) continue; // replaced meanwhile
            _ = linux.unlink(u.zstr(path));
            if (first) |f| if (u.ok(linux.linkat(linux.AT.FDCWD, u.zstr(f), linux.AT.FDCWD, u.zstr(path), 0))) continue;
            const rc = linux.symlink(u.zstr(p.target), u.zstr(path));
            if (!u.ok(rc)) {
                fail("{s}: Cannot create symlink to '{s}': {s}", .{ quoted(path), quoted(p.target), u.strerr(u.errno(rc)) });
                continue;
            }
            attributes(path, &p.e, true);
            first = path;
        }
    }
    var i = late_dirs.items.len;
    while (i > 0) {
        i -= 1;
        const d = &late_dirs.items[i];
        const st = u.stat(d.path, o.keep_dir_link) orelse continue;
        if (st.mode & S.IFMT == S.IFDIR) attributes(d.path, &d.e, false);
    }
}

// ---------------------------------------------------------------- comparing
fn differ(e: *const Entry, comptime what: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    say(quoted(e.name));
    say(": ");
    say(u.bufPrint(&buf, what, args) catch "");
    say("\n");
    if (status == 0) status = 1;
}
fn compare(r: *Reader) void {
    while (next(r)) |*e| {
        if (!select(e)) {
            r.skip(e.padded());
            continue;
        }
        if (o.verbose > 0) show(e, e.name);
        const path = if (o.absolute) e.name else relative(e.name, false);
        const st = u.stat(path, o.deref) orelse {
            warn("{s}: Warning: Cannot stat: No such file or directory", .{quoted(e.name)});
            if (status == 0) status = 1;
            r.skip(e.padded());
            continue;
        };
        const same_kind = st.mode & S.IFMT == e.fullMode() & S.IFMT;
        if (e.kind == '1') {
            r.skip(e.padded());
            const to = u.stat(if (o.absolute) e.link else relative(e.link, true), false);
            if (to == null or to.?.ino != st.ino or to.?.dev != st.dev) differ(e, "Not linked to {s}", .{quoted(e.link)});
            continue;
        }
        if (!same_kind) {
            differ(e, "File type differs", .{});
            r.skip(e.padded());
            continue;
        }
        if (e.kind == '2') {
            var b: [4096]u8 = undefined;
            const n = linux.readlink(u.zstr(path), &b, b.len);
            if (!u.ok(n) or !u.same(b[0..n], e.link)) differ(e, "Symlink differs", .{});
            r.skip(e.padded());
            continue;
        }
        if (st.mode & 0o7777 != e.mode & 0o7777) differ(e, "Mode differs", .{});
        if (e.isDir()) {
            r.skip(e.padded());
            continue;
        }
        if (st.uid != e.uid) differ(e, "Uid differs", .{});
        if (st.gid != e.gid) differ(e, "Gid differs", .{});
        if (st.mtime != e.mtime.sec or e.mtime.nsec != 0 and e.mtime.nsec != st.mtime_nsec) differ(e, "Mod time differs", .{});
        if (!e.isFile()) {
            if (e.kind != '6' and st.rdev != (e.minor & 0xff | @as(u64, e.major) << 8 | @as(u64, e.minor & ~@as(u32, 0xff)) << 12)) differ(e, "Device number differs", .{});
            r.skip(e.padded());
            continue;
        }
        if (st.size != e.size) {
            differ(e, "Size differs", .{});
            r.skip(e.padded());
            continue;
        }
        const f = u.File.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse {
            fail("{s}: Cannot open: Permission denied", .{quoted(path)});
            r.skip(e.padded());
            continue;
        };
        defer f.close();
        const whole = [1]Hole{.{ .off = 0, .len = e.stored }};
        var equal = true;
        var left = e.stored;
        var at: u64 = 0;
        for (e.sparse orelse &whole) |p| {
            equal = equal and same(f.fd, at, p.off - @min(p.off, at), null);
            var n = p.len;
            at = p.off;
            while (n > 0) {
                const d = r.some(n);
                equal = equal and same(f.fd, at, d.len, d);
                at += d.len;
                n -= d.len;
                left -= d.len;
            }
        }
        if (e.size > at) equal = equal and same(f.fd, at, e.size - at, null);
        if (!equal) differ(e, "Contents differ", .{});
        r.skip(left + e.padded() - e.stored);
    }
}
/// Does the file have `data` (or zeros) there?
fn same(fd: i32, off: u64, count: u64, data: ?[]const u8) bool {
    var b: [16384]u8 = undefined;
    var at: u64 = 0;
    while (at < count) {
        const k: usize = @intCast(@min(count - at, b.len));
        if (!@import("arcutil.zig").preadAll(fd, b[0..k], off + at)) return false;
        if (data) |d| {
            if (!std.mem.eql(u8, d[@intCast(at)..][0..k], b[0..k])) return false;
        } else if (!std.mem.allEqual(u8, b[0..k], 0)) return false;
        at += k;
    }
    return true;
}

// ---------------------------------------------------------------- writing
const Writer = struct {
    fd: i32,
    pid: usize = 0,
    buf: []u8,
    n: usize = 0,
    total: u64 = 0,

    fn init(fd: i32) Writer {
        return .{ .fd = fd, .buf = u.alloc.alloc(u8, o.block * 512) catch @panic("oom") };
    }
    fn put(self: *Writer, data: []const u8) void {
        var d = data;
        self.total += d.len;
        while (d.len > 0) {
            const k = @min(d.len, self.buf.len - self.n);
            @memcpy(self.buf[self.n..][0..k], d[0..k]);
            self.n += k;
            d = d[k..];
            if (self.n == self.buf.len) self.flush();
        }
    }
    fn flush(self: *Writer) void {
        if (self.n > 0 and !(u.File{ .fd = self.fd }).write(self.buf[0..self.n])) {
            if (self.pid != 0) {
                _ = linux.close(self.fd);
                const rc = proc.wait(self.pid);
                if (rc != 0) warn("Child returned status {d}", .{rc});
            }
            fatal("{s}: Wrote only 0 of {d} bytes", .{ quoted(o.file.?), self.n });
        }
        self.n = 0;
    }
    fn pad(self: *Writer) void {
        const z: [512]u8 = @splat(0);
        self.put(z[0..@intCast((512 - self.total % 512) % 512)]);
    }
    fn finish(self: *Writer) void {
        const z: [512]u8 = @splat(0);
        self.put(&z);
        self.put(&z);
        while (self.total % self.buf.len != 0) self.put(&z);
        self.flush();
        if (self.fd != 1) _ = linux.close(self.fd);
        if (self.pid != 0) {
            const rc = proc.wait(self.pid);
            if (rc != 0) {
                fatal("Child returned status {d}", .{rc});
            }
        }
        if (o.totals) {
            u.flush();
            u.errf("Total bytes written: {d}\n", .{self.total});
        }
    }
    /// A number: octal, or base 256 if it is too big (GNU). False if it does not fit.
    fn putNum(dst: []u8, value: i64) bool {
        const digits = dst.len - 1;
        if (value >= 0 and (digits * 3 >= 63 or value >> @intCast(digits * 3) == 0)) {
            var v = value;
            var i = digits;
            while (i > 0) {
                i -= 1;
                dst[i] = '0' + @as(u8, @intCast(v & 7));
                v >>= 3;
            }
            dst[digits] = 0;
            return true;
        }
        if (o.format != .gnu) {
            @memset(dst[0..digits], '0');
            dst[digits] = 0;
            return false;
        }
        var v: i128 = value;
        var i = dst.len;
        while (i > 0) {
            i -= 1;
            dst[i] = @truncate(@as(u128, @bitCast(v)));
            v >>= 8;
        }
        dst[0] |= 0x80;
        return true;
    }
    fn field(dst: []u8, s: []const u8) void {
        const n = @min(dst.len, s.len);
        @memcpy(dst[0..n], s[0..n]);
    }
    fn sum(h: *[512]u8) void {
        @memset(h[148..156], ' ');
        var t: i64 = 0;
        for (h) |b| t += b;
        _ = putNum(h[148..155], t);
        h[155] = ' ';
    }
    /// GNU: a name that does not fit is the contents of a member of its own before the real one.
    fn long(self: *Writer, kind: u8, name: []const u8) void {
        var h: [512]u8 = @splat(0);
        field(h[0..100], "././@LongLink");
        _ = putNum(h[100..108], 0o644);
        _ = putNum(h[108..116], 0);
        _ = putNum(h[116..124], 0);
        _ = putNum(h[124..136], @intCast(name.len + 1));
        _ = putNum(h[136..148], 0);
        h[156] = kind;
        field(h[257..265], "ustar  ");
        if (!o.numeric) {
            field(h[265..297], nameOf(0, false));
            field(h[297..329], nameOf(0, true));
        }
        sum(&h);
        self.put(&h);
        self.put(name);
        self.put(&.{0});
        self.pad();
    }
    fn record(out: *u.Vec(u8), k: []const u8, v: []const u8) void {
        for (o.pax_delete.items) |x| if (cfn.fnmatch(u.zstr(x), u.zstr(k), 0) == 0) return;
        const len = k.len + v.len + 3;
        var digits: usize = 1;
        while (std.fmt.count("{d}", .{len + digits}) > digits) digits += 1;
        var b: [24]u8 = undefined;
        out.pushSlice(u.bufPrint(&b, "{d} ", .{len + digits}) catch "");
        out.pushSlice(k);
        out.push('=');
        out.pushSlice(v);
        out.push('\n');
    }
    fn stampText(t: datetime.Ts, b: []u8) []const u8 {
        if (t.nsec == 0) return u.bufPrint(b, "{d}", .{t.sec}) catch "";
        const s = u.bufPrint(b, "{d}.{d:0>9}", .{ t.sec, @as(u64, @intCast(t.nsec)) }) catch "";
        return std.mem.trimEnd(u8, s, "0");
    }
    /// The header of a member. False: it cannot be stored in this format.
    fn header(self: *Writer, e: *const Entry, st: ?u.Stat, map: []const Hole) bool {
        var h: [512]u8 = @splat(0);
        var pax = u.Vec(u8).init(u.alloc);
        defer pax.deinit();
        const is_pax = o.format == .pax;
        var fits = e.name.len <= 100;
        if (!fits and (o.format == .ustar or is_pax)) {
            // the longest beginning that leaves a name of at most 100 bytes
            var at = @min(e.name.len - 1, 155);
            while (at > 0 and e.name[at] != '/') at -= 1;
            if (at > 0 and e.name.len - at - 1 <= 100 and e.name.len - at - 1 > 0) {
                field(h[345..500], e.name[0..at]);
                field(h[0..100], e.name[at + 1 ..]);
                fits = true;
            }
        } else field(h[0..100], e.name);
        if (!fits) switch (o.format) {
            .gnu => {},
            .pax => field(h[0..100], e.name),
            else => {
                fail("{s}: file name is too long (cannot be split); not dumped", .{quoted(e.name)});
                return false;
            },
        };
        if (is_pax and (!fits or !ascii(e.name))) record(&pax, "path", e.name);
        const link_max: usize = 100;
        if (e.link.len > link_max) switch (o.format) {
            .gnu => self.long('K', e.link),
            .pax => {},
            else => {
                fail("{s}: link name is too long; not dumped", .{quoted(e.link)});
                return false;
            },
        };
        if (is_pax and (e.link.len > link_max or !ascii(e.link))) record(&pax, "linkpath", e.link);
        if (o.format == .gnu and !fits) self.long('L', e.name);
        field(h[157..257], e.link);
        _ = putNum(h[100..108], @intCast(e.mode & 0o7777));
        var b: [48]u8 = undefined;
        inline for (.{ .{ "uid", 108, 116, e.uid }, .{ "gid", 116, 124, e.gid }, .{ "size", 124, 136, @as(i64, @intCast(e.stored)) } }) |f| {
            if (!putNum(h[f[1]..f[2]], f[3])) {
                if (!is_pax) {
                    fail("{s}: value {d} out of {s} range", .{ quoted(e.name), f[3], f[0] });
                    return false;
                }
                record(&pax, f[0], u.bufPrint(&b, "{d}", .{f[3]}) catch "");
            }
        }
        const whole = putNum(h[136..148], e.mtime.sec);
        if (is_pax and (!whole or e.mtime.nsec != 0)) record(&pax, "mtime", stampText(e.mtime, &b));
        if (is_pax) if (st) |s| {
            record(&pax, "atime", stampText(.{ .sec = s.atime, .nsec = s.atime_nsec }, &b));
            record(&pax, "ctime", stampText(.{ .sec = s.ctime, .nsec = s.ctime_nsec }, &b));
        };
        h[156] = e.kind;
        switch (o.format) {
            .gnu => field(h[257..265], "ustar  "),
            .v7 => {
                h[156] = switch (e.kind) {
                    '0' => 0,
                    '1', '2', '5' => e.kind,
                    else => {
                        fail("{s}: Unknown file type; file ignored", .{quoted(e.name)});
                        return false;
                    },
                };
            },
            else => field(h[257..265], "ustar\x0000"),
        }
        if (o.format != .v7) {
            field(h[265..297], if (e.uname.len > 31) "" else e.uname);
            field(h[297..329], if (e.gname.len > 31) "" else e.gname);
            if (is_pax and (e.uname.len > 31 or !ascii(e.uname))) record(&pax, "uname", e.uname);
            if (is_pax and (e.gname.len > 31 or !ascii(e.gname))) record(&pax, "gname", e.gname);
            if (e.kind == '3' or e.kind == '4') {
                _ = putNum(h[329..337], e.major);
                _ = putNum(h[337..345], e.minor);
            }
        }
        if (e.kind == 'S') {
            for (map[0..@min(4, map.len)], 0..) |p, i| hole(h[386 + 24 * i ..][0..24], p);
            h[482] = @intFromBool(map.len > 4);
            _ = putNum(h[483..495], @intCast(e.size));
        }
        if (pax.items.len > 0) {
            var x: [512]u8 = @splat(0);
            const slash = std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, e.name, "/"), '/');
            const base = std.mem.trimEnd(u8, if (slash) |s| e.name[s + 1 ..] else e.name, "/");
            field(x[0..100], u.allocPrint(u.alloc, "{s}/PaxHeaders/{s}", .{ if (slash) |s| e.name[0..s] else ".", base }) catch "");
            @memcpy(x[100..108], h[100..108]);
            _ = putNum(x[108..116], 0);
            _ = putNum(x[116..124], 0);
            _ = putNum(x[124..136], @intCast(pax.items.len));
            @memcpy(x[136..148], h[136..148]);
            x[156] = 'x';
            field(x[257..265], "ustar\x0000");
            sum(&x);
            self.put(&x);
            self.put(pax.items);
            self.pad();
        }
        sum(&h);
        self.put(&h);
        if (e.kind == 'S' and map.len > 4) {
            var rest = map[4..];
            while (rest.len > 0) {
                var x: [512]u8 = @splat(0);
                const k = @min(21, rest.len);
                for (rest[0..k], 0..) |p, i| hole(x[24 * i ..][0..24], p);
                rest = rest[k..];
                x[504] = @intFromBool(rest.len > 0);
                self.put(&x);
            }
        }
        return true;
    }
    fn hole(d: *[24]u8, p: Hole) void {
        _ = putNum(d[0..12], @intCast(p.off));
        _ = putNum(d[12..24], @intCast(p.len));
    }
};
fn ascii(s: []const u8) bool {
    for (s) |b| if (b >= 128) return false;
    return true;
}
const Id = struct { dev: u64, ino: u64 };
const Seen = struct { name: []const u8, left: u32 };
var links = std.AutoHashMap(Id, Seen).init(u.alloc);
var archive_id: ?Id = null;
var existing = std.StringHashMap(datetime.Ts).init(u.alloc); // --update

fn add(w: *Writer, path: []const u8, top: bool, dev: u64) void {
    if (excluded(path)) return;
    const st = u.stat(path, o.deref) orelse {
        if (o.ignore_failed) warn("{s}: Warning: Cannot stat: No such file or directory", .{quoted(path)}) else fail("{s}: Cannot stat: {s}", .{ quoted(path), "No such file or directory" });
        return;
    };
    const mode = st.mode;
    const kind = mode & S.IFMT;
    const mt = datetime.Ts{ .sec = st.mtime, .nsec = st.mtime_nsec };
    if (o.newer) |n| if (kind != S.IFDIR and older(mt, n) and !(o.newer_ctime and st.ctime >= n.sec)) return;
    if (o.ask and !asked("add", path)) return;
    var e = Entry{ .mode = mode & 0o7777, .uid = st.uid, .gid = st.gid, .mtime = mt };
    if (o.chmod) |x| e.mode = @import("mode.zig").apply(x, e.mode, kind == S.IFDIR, mask) orelse e.mode;
    if (o.uid) |x| e.uid = x;
    if (o.gid) |x| e.gid = x;
    if (!o.numeric) {
        e.uname = o.uname orelse nameOf(@intCast(e.uid), false);
        e.gname = o.gname orelse nameOf(@intCast(e.gid), true);
    }
    if (o.mtime) |t| if (!o.clamp or older(t, mt)) {
        e.mtime = t;
    };
    var full = path;
    if (kind == S.IFDIR and !std.mem.endsWith(u8, path, "/")) full = u.allocPrint(u.alloc, "{s}/", .{path}) catch @panic("oom");
    e.name = transform(relative(full, false), .name);
    if (o.mode == .update) if (existing.get(std.mem.trimEnd(u8, e.name, "/"))) |t| if (kind != S.IFDIR and st.mtime <= t.sec) return;
    const id = Id{ .dev = st.dev, .ino = st.ino };
    if (archive_id) |a| if (a.dev == id.dev and a.ino == id.ino) {
        warn("{s}: archive cannot contain itself; not dumped", .{quoted(path)});
        return;
    };
    if (kind != S.IFDIR and st.nlink > 1 and !o.hard_deref) {
        if (links.getPtr(id)) |seen| {
            e.kind = '1';
            e.link = transform(seen.name, .hardlink);
            if (o.verbose > 0) show(&e, path);
            _ = w.header(&e, st, &.{});
            if (o.remove) _ = linux.unlink(u.zstr(path));
            return;
        }
        links.put(id, .{ .name = u.alloc.dupe(u8, relative(path, true)) catch @panic("oom"), .left = st.nlink }) catch @panic("oom");
    }
    switch (kind) {
        S.IFDIR => {
            e.kind = '5';
            if (tagged(path)) |x| if (x.how == .all) {
                if (o.verbose > 0) warn("{s}: contains a {s}{s}; directory not dumped", .{ quoted(full), if (x.cache) "cache directory tag " else "", x.name });
                return;
            };
            const known = o.mode == .update and existing.contains(std.mem.trimEnd(u8, e.name, "/"));
            if (o.verbose > 0 and !known) show(&e, full);
            if (!known and !w.header(&e, st, &.{}) or !o.recurse) return;
            if (o.one_fs and !top and st.dev != dev) return;
            if (tagged(path)) |x| {
                const what = if (x.cache) "cache directory tag " else "";
                if (x.how == .contents) {
                    if (o.verbose > 0) warn("{s}: contains a {s}{s}; contents not dumped", .{ quoted(full), what, x.name });
                    add(w, u.joinPath(path, x.name), false, dev);
                } else if (o.verbose > 0) warn("{s}: contains a {s}{s}; contents not dumped", .{ quoted(full), what, x.name });
                return;
            }
            var ents = u.Vec(u.DirEnt).init(u.alloc);
            defer u.freeDir(&ents);
            const good = if (o.sort == .name) u.listDir(path, &ents) else u.listDirRaw(path, &ents);
            if (!good) {
                fail("{s}: Cannot open: Permission denied", .{quoted(path)});
                return;
            }
            for (ents.items) |x| {
                const child = std.mem.concat(u.alloc, u8, &.{ full, x.name }) catch @panic("oom");
                add(w, child, false, if (top) st.dev else dev);
            }
            if (o.remove) _ = linux.rmdir(u.zstr(path));
        },
        S.IFLNK => {
            e.kind = '2';
            var b: [4096]u8 = undefined;
            const n = linux.readlink(u.zstr(path), &b, b.len);
            if (!u.ok(n)) return fail("{s}: Cannot readlink: {s}", .{ quoted(path), u.strerr(u.errno(n)) });
            e.link = transform(u.alloc.dupe(u8, b[0..n]) catch @panic("oom"), .symlink);
            if (o.verbose > 0) show(&e, path);
            if (w.header(&e, st, &.{}) and o.remove) _ = linux.unlink(u.zstr(path));
        },
        S.IFREG => file(w, path, &e, st),
        S.IFSOCK => warn("{s}: socket ignored", .{quoted(path)}),
        else => {
            e.kind = if (kind == S.IFCHR) '3' else if (kind == S.IFBLK) '4' else '6';
            if (kind != S.IFIFO) {
                e.major = @truncate(st.rdev >> 8 & 0xfff);
                e.minor = @truncate(st.rdev & 0xff | st.rdev >> 12 & 0xffffff00);
            }
            if (o.verbose > 0) show(&e, path);
            if (w.header(&e, st, &.{}) and o.remove) _ = linux.unlink(u.zstr(path));
        },
    }
}
fn nameOf(id: u32, group: bool) []const u8 {
    const n = tree.idName(id, group);
    var b: [16]u8 = undefined;
    return if (u.same(n, u.bufPrint(&b, "{d}", .{id}) catch "")) "" else n;
}
fn file(w: *Writer, path: []const u8, e: *Entry, st: u.Stat) void {
    const rc = u.open(u.zstr(path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (!u.ok(rc)) {
        if (o.ignore_failed) warn("{s}: Warning: Cannot open: {s}", .{ quoted(path), u.strerr(u.errno(rc)) }) else cannot(path, "open", u.errno(rc));
        return;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    e.size = st.size;
    e.stored = st.size;
    var map = u.Vec(Hole).init(u.alloc);
    defer map.deinit();
    if (o.sparse and o.format == .gnu and st.blocks * 512 < st.size) {
        var at: u64 = 0;
        while (at < st.size) {
            const from = u.seek(fd, @intCast(at), 3) orelse break; // SEEK_DATA
            const to = u.seek(fd, @intCast(from), 4) orelse st.size; // SEEK_HOLE
            map.push(.{ .off = from, .len = @min(to, st.size) - from });
            at = to;
        }
        _ = u.seek(fd, 0, linux.SEEK.SET);
        if (map.items.len == 0 or map.items[map.items.len - 1].off + map.items[map.items.len - 1].len < st.size) map.push(.{ .off = st.size, .len = 0 });
        e.kind = 'S';
        e.stored = 0;
        for (map.items) |p| e.stored += p.len;
    }
    if (o.verbose > 0) show(e, path);
    if (!w.header(e, st, map.items)) return;
    const whole = [1]Hole{.{ .off = 0, .len = st.size }};
    const buf = struct {
        var b: [1 << 16]u8 = undefined;
    };
    for (if (e.kind == 'S') map.items else &whole) |p| {
        if (e.kind == 'S') _ = u.seek(fd, @intCast(p.off), linux.SEEK.SET);
        var n = p.len;
        while (n > 0) {
            const got = linux.read(fd, &buf.b, @intCast(@min(n, buf.b.len)));
            if (u.errno(got) == .INTR) continue;
            if (!u.ok(got) or got == 0) {
                if (!u.ok(got)) fail("{s}: Read error at byte {d}, while reading {d} bytes: {s}", .{ quoted(path), p.len - n, @min(n, 10240), u.strerr(u.errno(got)) }) else {
                    warn("{s}: File shrank by {d} bytes; padding with zeros", .{ quoted(path), n });
                    if (status == 0) status = 1;
                }
                const z: [512]u8 = @splat(0);
                while (n > 0) {
                    const k: usize = @intCast(@min(n, 512));
                    w.put(z[0..k]);
                    n -= k;
                }
                break;
            }
            w.put(buf.b[0..got]);
            n -= got;
        }
    }
    w.pad();
    if (u.statFd(fd)) |now| if (now.ctime != st.ctime or now.size != st.size or now.ctime_nsec != st.ctime_nsec and now.mtime_nsec != st.mtime_nsec) {
        warn("{s}: file changed as we read it", .{quoted(path)});
        if (status == 0) status = 1;
    };
    if (o.remove) {
        const r2 = linux.unlink(u.zstr(path));
        if (!u.ok(r2)) cannot(path, "unlink", u.errno(r2));
    }
}
fn cd(at: *usize, to: usize) void {
    while (at.* < to) : (at.* += 1) {
        const rc = linux.chdir(u.zstr(dirs.items[at.*]));
        if (!u.ok(rc)) fatal("{s}: Cannot open: {s}", .{ quoted(dirs.items[at.*]), u.strerr(u.errno(rc)) });
    }
}
fn openOut(name: []const u8, flags: std.posix.O) i32 {
    const rc = u.open(u.zstr(name), flags, 0o666);
    if (!u.ok(rc)) fatal("{s}: Cannot open: {s}", .{ quoted(name), u.strerr(u.errno(rc)) });
    return @intCast(rc);
}
fn create() void {
    const name = o.file.?;
    const standard = u.same(name, "-");
    if (standard and u.isTty(1)) fatal("Refusing to write archive contents to terminal (missing -f option?)", .{});
    if (standard) say_fd = 2;
    const fd = if (standard) 1 else openOut(name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    if (u.statFd(fd)) |st| if (st.mode & S.IFMT == S.IFREG) {
        archive_id = .{ .dev = st.dev, .ino = st.ino };
    };
    var w = Writer.init(fd);
    if (o.program) |p| {
        var fds: [2]i32 = undefined;
        if (!u.ok(linux.pipe2(&fds, .{ .CLOEXEC = true }))) fatal("Cannot make a pipe", .{});
        w.pid = filter(p, false, fds[0], fd, fds[1]);
        _ = linux.close(fds[0]);
        if (fd != 1) _ = linux.close(fd);
        w.fd = fds[1];
    }
    if (o.label) |l| {
        const e = Entry{ .kind = 'V', .name = l, .mtime = .{ .sec = u.nowSecs() } };
        if (o.verbose > 0) show(&e, l);
        _ = w.header(&e, null, &.{});
    }
    addAll(&w);
    w.finish();
}
fn addAll(w: *Writer) void {
    var at: usize = 0;
    if (o.mode == .concat) {
        for (names.items) |n| {
            cd(&at, n.dir);
            var r = Reader.open(n.text);
            while (next(&r)) |e| {
                if (o.verbose > 0) show(&e, e.name);
                copyMember(w, &r, &e);
            }
            r.close();
        }
        return;
    }
    for (names.items) |n| {
        cd(&at, n.dir);
        add(w, n.text, true, 0);
    }
}
fn copyMember(w: *Writer, r: *Reader, e: *const Entry) void {
    var x = e.*;
    if (x.sparse != null and x.kind != 'S') x.kind = 'S';
    const map = x.sparse orelse &.{};
    const ok = w.header(&x, null, map);
    var n = e.stored;
    while (n > 0) {
        const d = r.some(n);
        if (ok) w.put(d);
        n -= d.len;
    }
    r.skip(e.padded() - e.stored);
    w.pad();
}
/// -r -u -A --delete: change an archive in place.
fn change() void {
    const name = o.file.?;
    if (o.program != null) fatal("Cannot update compressed archives", .{});
    if (u.same(name, "-")) fatal("Options '-Aru' are incompatible with '-f -'", .{});
    if (o.mode != .delete and u.stat(name, true) == null) return create();
    var end: u64 = 0;
    var r = Reader.open(name);
    if (r.pid != 0) fatal("Cannot update compressed archives", .{});
    const fd = openOut(name, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (u.statFd(fd)) |st| archive_id = .{ .dev = st.dev, .ino = st.ino };
    var w = Writer.init(fd);
    var shift = false;
    while (next(&r)) |*e| {
        if (o.mode == .update) existing.put(std.mem.trimEnd(u8, e.name, "/"), e.mtime) catch {};
        if (o.mode == .delete) {
            if (wanted(e.name) != null) {
                if (!shift) {
                    end = e.start;
                    shift = true;
                }
                r.skip(e.padded());
                continue;
            }
            if (shift) { // move it down, headers and all
                const len = r.offset + e.padded() - e.start;
                move(fd, e.start, end, len);
                end += len;
            }
        }
        r.skip(e.padded());
    }
    if (!shift) end = r.offset;
    r.close();
    if (o.mode == .delete) {
        missing();
        if (!shift) return;
    }
    // whole records: begin with the part of the last one that stays
    const keep: usize = @intCast(end % w.buf.len);
    _ = @import("arcutil.zig").preadAll(fd, w.buf[0..keep], end - keep);
    _ = u.seek(fd, @intCast(end - keep), linux.SEEK.SET);
    w.n = keep;
    w.total = keep;
    if (o.mode != .delete) addAll(&w);
    const z: [512]u8 = @splat(0);
    w.put(&z);
    w.put(&z);
    while (w.total % w.buf.len != 0) w.put(&z);
    w.flush();
    _ = linux.ftruncate(fd, @intCast(end - keep + w.total));
    _ = linux.close(fd);
}
fn move(fd: i32, from: u64, to: u64, len: u64) void {
    const util = @import("arcutil.zig");
    var b: [1 << 16]u8 = undefined;
    var at: u64 = 0;
    while (at < len) {
        const k: usize = @intCast(@min(len - at, b.len));
        if (!util.preadAll(fd, b[0..k], from + at) or !util.pwriteAll(fd, b[0..k], to + at)) fatal("{s}: Cannot write", .{quoted(o.file.?)});
        at += k;
    }
}

// ---------------------------------------------------------------- options
fn owner(value: []const u8, group: bool) bool {
    const colon = std.mem.indexOfScalar(u8, value, ':');
    const name = value[0 .. colon orelse value.len];
    var id: ?u32 = null;
    if (colon) |c| id = std.fmt.parseInt(u32, value[c + 1 ..], 10) catch return false;
    var show_name: ?[]const u8 = if (name.len > 0) name else null;
    if (id == null) {
        id = if (group) u.findGroup(name) else u.findUser(name);
        if (id == null) {
            if (std.fmt.parseInt(u32, if (name.len > 0 and name[0] == '+') "" else name, 10)) |v| {
                id = v;
                show_name = nameOf(v, group);
            } else |_| if (name.len > 0) id = null;
        }
    }
    if (group) {
        o.gid = id;
        o.gname = show_name;
    } else {
        o.uid = id;
        o.uname = show_name;
    }
    return true;
}
fn date(value: []const u8) ?datetime.Ts {
    if (value.len > 0 and (value[0] == '/' or value[0] == '.')) {
        const st = u.stat(value, true) orelse {
            fail("{s}: Cannot stat: No such file or directory", .{quoted(value)});
            return null;
        };
        return .{ .sec = st.mtime, .nsec = st.mtime_nsec };
    }
    return datetime.parse(value, .{ .sec = u.nowSecs() }) orelse {
        fail("Invalid date format '{s}'", .{value});
        return null;
    };
}
fn setMode(m: Mode) bool {
    if (o.mode != .none and o.mode != m) {
        _ = hint("You may not specify more than one '-Acdtrux', '--delete' or  '--test-label' option", .{});
        return false;
    }
    o.mode = m;
    return true;
}
const K = enum(u8) {
    delete = 128,
    lzma,
    zstd,
    null_,
    exclude,
    vcs,
    caches,
    anchored,
    no_anchored,
    wildcards,
    no_wildcards,
    slash,
    no_slash,
    strip,
    transform,
    hard,
    no_recursion,
    recursion,
    one_fs,
    sort,
    owner,
    group,
    mode,
    mtime,
    clamp,
    no_perms,
    same_owner,
    numeric,
    skip_old,
    keep_newer,
    overwrite,
    keep_link,
    top,
    totals,
    remove,
    full_time,
    utc,
    index,
    ignore_failed,
    shown,
    nothing,
    nothing_arg,
    owner_first,
    old_archive,
    posix,
    no_overwrite_dir,
    no_auto,
    newer_mtime,
    icase,
    no_icase,
    backups,
    caches_all,
    caches_under,
    tag,
    tag_all,
    tag_under,
    add_file,
    pax_option,
    quoting,
    test_label,
    lzip,
    lzop,
    backup,
    suffix,
    command,
    defaults,
    usage_,
};
const Tag = struct { name: []const u8, how: enum { contents, all, under }, cache: bool = false };
var tags = u.Vec(Tag).init(u.alloc);
/// Does the directory hold a file that keeps it, or what is in it, out of the archive?
fn tagged(path: []const u8) ?Tag {
    for (tags.items) |x| {
        const marker = u.joinPath(path, x.name);
        if (!x.cache) {
            if (u.stat(marker, true) != null) return x;
            continue;
        }
        const f = u.File.open(marker, .{ .ACCMODE = .RDONLY }, 0) orelse continue;
        defer f.close();
        var b: [43]u8 = undefined;
        if (f.read(&b) == 43 and u.same(&b, "Signature: 8a477f597d28d172789f06886806bc55")) return x;
    }
    return null;
}
pub fn run(args_in: []const []const u8) u8 {
    // "tar czf x.tgz dir": the letters are options, their values follow in order
    var args = u.Vec([]const u8).init(u.alloc);
    if (args_in.len > 0 and args_in[0].len > 0 and args_in[0][0] != '-') {
        var from: usize = 1;
        for (args_in[0]) |ch| {
            args.push(u.allocPrint(u.alloc, "-{c}", .{ch}) catch return 2);
            if (std.mem.indexOfScalar(u8, "fbCTXNIHgKVFL", ch) != null) {
                if (from >= args_in.len) return hint("Old option '{c}' requires an argument.", .{ch});
                args.push(args_in[from]);
                from += 1;
            }
        }
        args.pushSlice(args_in[from..]);
    } else args.pushSlice(args_in);
    const k = struct {
        fn f(x: K) u8 {
            return @intFromEnum(x);
        }
    }.f;
    const opts = [_]g.Opt{
        .{ .name = "ignore-case", .key = k(.icase) },
        .{ .name = "no-ignore-case", .key = k(.no_icase) },
        .{ .name = "exclude-backups", .key = k(.backups) },
        .{ .name = "exclude-caches-all", .key = k(.caches_all) },
        .{ .name = "exclude-caches-under", .key = k(.caches_under) },
        .{ .name = "exclude-tag", .key = k(.tag), .arg = .req },
        .{ .name = "exclude-tag-all", .key = k(.tag_all), .arg = .req },
        .{ .name = "exclude-tag-under", .key = k(.tag_under), .arg = .req },
        .{ .name = "add-file", .key = k(.add_file), .arg = .req },
        .{ .name = "pax-option", .key = k(.pax_option), .arg = .req },
        .{ .name = "quoting-style", .key = k(.quoting), .arg = .req },
        .{ .name = "restrict", .key = k(.nothing) },
        .{ .name = "verbatim-files-from", .key = k(.nothing) },
        .{ .name = "no-verbatim-files-from", .key = k(.nothing) },
        .{ .name = "unquote", .key = k(.nothing) },
        .{ .name = "no-unquote", .key = k(.nothing) },
        .{ .name = "check-links", .key = k(.nothing) },
        .{ .name = "block-number", .key = k(.nothing) },
        .{ .name = "show-omitted-dirs", .key = k(.nothing) },
        .{ .name = "ignore-command-error", .key = k(.nothing) },
        .{ .name = "no-ignore-command-error", .key = k(.nothing) },
        .{ .name = "xattrs-include", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "xattrs-exclude", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "hole-detection", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "sparse-version", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "checkpoint-action", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "no-quote-chars", .key = k(.nothing_arg), .arg = .req },
        .{ .key = 'l' },
        .{ .key = 'R' },
        .{ .name = "label", .key = 'V', .arg = .req },
        .{ .name = "test-label", .key = k(.test_label) },
        .{ .name = "compress", .key = 'Z' },
        .{ .name = "uncompress", .key = 'Z' },
        .{ .name = "lzip", .key = k(.lzip) },
        .{ .name = "lzop", .key = k(.lzop) },
        .{ .name = "starting-file", .key = 'K', .arg = .req },
        .{ .name = "backup", .key = k(.backup), .arg = .opt },
        .{ .name = "suffix", .key = k(.suffix), .arg = .req },
        .{ .name = "to-command", .key = k(.command), .arg = .req },
        .{ .name = "show-defaults", .key = k(.defaults) },
        .{ .name = "usage", .key = k(.usage_) },
        .{ .name = "create", .key = 'c' },
        .{ .name = "list", .key = 't' },
        .{ .name = "extract", .key = 'x' },
        .{ .name = "get", .key = 'x' },
        .{ .name = "append", .key = 'r' },
        .{ .name = "update", .key = 'u' },
        .{ .name = "diff", .key = 'd' },
        .{ .name = "compare", .key = 'd' },
        .{ .name = "catenate", .key = 'A' },
        .{ .name = "concatenate", .key = 'A' },
        .{ .name = "delete", .key = k(.delete) },
        .{ .name = "file", .key = 'f', .arg = .req },
        .{ .name = "gzip", .key = 'z' },
        .{ .name = "gunzip", .key = 'z' },
        .{ .name = "ungzip", .key = 'z' },
        .{ .name = "bzip2", .key = 'j' },
        .{ .name = "xz", .key = 'J' },
        .{ .name = "lzma", .key = k(.lzma) },
        .{ .name = "zstd", .key = k(.zstd) },
        .{ .name = "auto-compress", .key = 'a' },
        .{ .name = "no-auto-compress", .key = k(.no_auto) },
        .{ .name = "use-compress-program", .key = 'I', .arg = .req },
        .{ .name = "blocking-factor", .key = 'b', .arg = .req },
        .{ .name = "record-size", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "read-full-records", .key = 'B' },
        .{ .name = "format", .key = 'H', .arg = .req },
        .{ .name = "old-archive", .key = k(.old_archive) },
        .{ .name = "portability", .key = k(.old_archive) },
        .{ .name = "posix", .key = k(.posix) },
        .{ .name = "ignore-zeros", .key = 'i' },
        .{ .name = "directory", .key = 'C', .arg = .req },
        .{ .name = "files-from", .key = 'T', .arg = .req },
        .{ .name = "null", .key = k(.null_) },
        .{ .name = "no-null", .key = k(.nothing) },
        .{ .name = "exclude", .key = k(.exclude), .arg = .req },
        .{ .name = "exclude-from", .key = 'X', .arg = .req },
        .{ .name = "exclude-vcs", .key = k(.vcs) },
        .{ .name = "exclude-caches", .key = k(.caches) },
        .{ .name = "anchored", .key = k(.anchored) },
        .{ .name = "no-anchored", .key = k(.no_anchored) },
        .{ .name = "wildcards", .key = k(.wildcards) },
        .{ .name = "no-wildcards", .key = k(.no_wildcards) },
        .{ .name = "wildcards-match-slash", .key = k(.slash) },
        .{ .name = "no-wildcards-match-slash", .key = k(.no_slash) },
        .{ .name = "strip-components", .key = k(.strip), .arg = .req },
        .{ .name = "transform", .key = k(.transform), .arg = .req },
        .{ .name = "xform", .key = k(.transform), .arg = .req },
        .{ .name = "dereference", .key = 'h' },
        .{ .name = "hard-dereference", .key = k(.hard) },
        .{ .name = "no-recursion", .key = k(.no_recursion) },
        .{ .name = "recursion", .key = k(.recursion) },
        .{ .name = "one-file-system", .key = k(.one_fs) },
        .{ .name = "sort", .key = k(.sort), .arg = .req },
        .{ .name = "absolute-names", .key = 'P' },
        .{ .name = "sparse", .key = 'S' },
        .{ .name = "owner", .key = k(.owner), .arg = .req },
        .{ .name = "group", .key = k(.group), .arg = .req },
        .{ .name = "mode", .key = k(.mode), .arg = .req },
        .{ .name = "mtime", .key = k(.mtime), .arg = .req },
        .{ .name = "clamp-mtime", .key = k(.clamp) },
        .{ .name = "newer", .key = 'N', .arg = .req },
        .{ .name = "after-date", .key = 'N', .arg = .req },
        .{ .name = "newer-mtime", .key = k(.newer_mtime), .arg = .req },
        .{ .name = "preserve-permissions", .key = 'p' },
        .{ .name = "same-permissions", .key = 'p' },
        .{ .name = "no-same-permissions", .key = k(.no_perms) },
        .{ .name = "same-owner", .key = k(.same_owner) },
        .{ .name = "no-same-owner", .key = 'o' },
        .{ .name = "numeric-owner", .key = k(.numeric) },
        .{ .name = "same-order", .key = 's' },
        .{ .name = "preserve-order", .key = 's' },
        .{ .name = "touch", .key = 'm' },
        .{ .name = "to-stdout", .key = 'O' },
        .{ .name = "keep-old-files", .key = 'k' },
        .{ .name = "skip-old-files", .key = k(.skip_old) },
        .{ .name = "keep-newer-files", .key = k(.keep_newer) },
        .{ .name = "overwrite", .key = k(.overwrite) },
        .{ .name = "no-overwrite-dir", .key = k(.no_overwrite_dir) },
        .{ .name = "overwrite-dir", .key = k(.nothing) },
        .{ .name = "unlink-first", .key = 'U' },
        .{ .name = "recursive-unlink", .key = k(.nothing) },
        .{ .name = "keep-directory-symlink", .key = k(.keep_link) },
        .{ .name = "one-top-level", .key = k(.top), .arg = .opt },
        .{ .name = "verbose", .key = 'v' },
        .{ .name = "totals", .key = k(.totals), .arg = .opt },
        .{ .name = "remove-files", .key = k(.remove) },
        .{ .name = "full-time", .key = k(.full_time) },
        .{ .name = "utc", .key = k(.utc) },
        .{ .name = "index-file", .key = k(.index), .arg = .req },
        .{ .name = "interactive", .key = 'w' },
        .{ .name = "confirmation", .key = 'w' },
        .{ .name = "verify", .key = 'W' },
        .{ .name = "ignore-failed-read", .key = k(.ignore_failed) },
        .{ .name = "show-transformed-names", .key = k(.shown) },
        .{ .name = "show-stored-names", .key = k(.shown) },
        .{ .name = "seek", .key = 'n' },
        .{ .name = "no-seek", .key = k(.nothing) },
        .{ .name = "check-device", .key = k(.nothing) },
        .{ .name = "no-check-device", .key = k(.nothing) },
        .{ .name = "atime-preserve", .key = k(.nothing_arg), .arg = .opt },
        .{ .name = "delay-directory-restore", .key = k(.nothing) },
        .{ .name = "no-delay-directory-restore", .key = k(.nothing) },
        .{ .name = "force-local", .key = k(.nothing) },
        .{ .name = "warning", .key = k(.nothing_arg), .arg = .req },
        .{ .name = "checkpoint", .key = k(.nothing_arg), .arg = .opt },
        .{ .name = "xattrs", .key = k(.nothing) },
        .{ .name = "no-xattrs", .key = k(.nothing) },
        .{ .name = "acls", .key = k(.nothing) },
        .{ .name = "no-acls", .key = k(.nothing) },
        .{ .name = "selinux", .key = k(.nothing) },
        .{ .name = "no-selinux", .key = k(.nothing) },
        .{ .name = "occurrence", .key = k(.nothing_arg), .arg = .opt },
    } ++ g.help_version;
    var p = g.Parser.init("tar", args.items, &opts);
    var template = Exclude{ .pat = "" };
    var nuls = false;
    var done: usize = 0;
    var short_o = false;
    while (true) {
        const item = p.next() catch return 2;
        // -C applies to the names behind it
        for (p.operands.items[done..]) |n| names.push(.{ .text = n, .dir = dirs.items.len, .glob = o.wild });
        done = p.operands.items.len;
        const it = item orelse break;
        if (g.commonText("tar", it.key)) |rc| return rc;
        const v = it.val orelse "";
        switch (it.key) {
            'c' => if (!setMode(.create)) return 2,
            't' => if (!setMode(.list)) return 2,
            'x' => if (!setMode(.extract)) return 2,
            'r' => if (!setMode(.append)) return 2,
            'u' => if (!setMode(.update)) return 2,
            'd' => if (!setMode(.diff)) return 2,
            'A' => if (!setMode(.concat)) return 2,
            'f' => o.file = v,
            'z' => o.program = "gzip",
            'j' => o.program = "bzip2",
            'Z' => o.program = "compress",
            'V' => o.label = v,
            'K' => names.push(.{ .text = v, .dir = dirs.items.len }),
            'J' => o.program = "xz",
            'a' => o.auto = true,
            'I' => o.program = v,
            'b' => {
                o.block = std.fmt.parseInt(usize, v, 10) catch 0;
                if (o.block == 0 or o.block > 1 << 20) return hint("Invalid blocking factor", .{});
            },
            'H' => o.format = if (u.same(v, "gnu") or u.same(v, "oldgnu")) .gnu else if (u.same(v, "pax") or u.same(v, "posix")) .pax else if (u.same(v, "ustar")) .ustar else if (u.same(v, "v7")) .v7 else return hint("{s}: Invalid archive format", .{v}),
            'i' => o.ignore_zeros = true,
            'C' => dirs.push(v),
            'T' => {
                const data = (if (u.same(v, "-")) @import("input.zig").readFd(0) else @import("input.zig").readFile(v, false)) orelse fatal("{s}: Cannot open: No such file or directory", .{quoted(v)});
                const sep: u8 = if (nuls or std.mem.indexOfScalar(u8, data, 0) != null) 0 else '\n';
                var lines = std.mem.splitScalar(u8, data, sep);
                while (lines.next()) |line| {
                    if (line.len == 0) continue;
                    if (sep == '\n' and line.len > 1 and line[0] == '-') {
                        if (std.mem.startsWith(u8, line, "-C")) {
                            dirs.push(std.mem.trim(u8, line[2..], " \t"));
                            continue;
                        }
                        if (std.mem.startsWith(u8, line, "--exclude=")) {
                            var e = template;
                            e.pat = line[10..];
                            excludes.push(e);
                            continue;
                        }
                    }
                    names.push(.{ .text = line, .dir = dirs.items.len, .glob = o.wild });
                }
                o.null_names = true; // names were asked for, even if there are none
            },
            'X' => {
                const data = (if (u.same(v, "-")) @import("input.zig").readFd(0) else @import("input.zig").readFile(v, false)) orelse fatal("{s}: Cannot open: No such file or directory", .{quoted(v)});
                var lines = std.mem.splitScalar(u8, data, '\n');
                while (lines.next()) |line| if (line.len > 0) {
                    var e = template;
                    e.pat = std.mem.trimEnd(u8, line, " \t");
                    excludes.push(e);
                };
            },
            'h' => o.deref = true,
            'P' => o.absolute = true,
            'S' => o.sparse = true,
            'N' => {
                o.newer = date(v) orelse return 2;
                o.newer_ctime = true;
            },
            'p' => o.perms = true,
            'o' => short_o = true,
            'm' => o.touch = true,
            'O' => o.stdout = true,
            'k' => o.old = .keep,
            'U' => o.old = .first,
            'v' => o.verbose += 1,
            'w' => o.ask = true,
            'R' => o.block_numbers = true,
            'W', 'B', 's', 'n', 'l' => {},
            else => switch (@as(K, @enumFromInt(it.key))) {
                .delete => if (!setMode(.delete)) return 2,
                .lzma => o.program = "lzma",
                .zstd => o.program = "zstd",
                .lzip => o.program = "lzip",
                .lzop => o.program = "lzop",
                .test_label => if (!setMode(.test_label)) return 2,
                .command => o.command = v,
                .suffix => {
                    o.suffix = v;
                    if (o.backup == null) o.backup = .existing;
                },
                .backup => {
                    const how = if (v.len > 0) v else u.getEnv("VERSION_CONTROL") orelse "existing";
                    o.backup = if (u.same(how, "none") or u.same(how, "off")) null else if (u.same(how, "t") or u.same(how, "numbered")) .numbered else if (u.same(how, "simple") or u.same(how, "never")) .simple else if (u.same(how, "nil") or u.same(how, "existing")) .existing else return hint("invalid argument '{s}' for 'backup type'", .{how});
                },
                .defaults => {
                    u.out("--format=gnu -f- -b20 --quoting-style=escape --rmt-command=/usr/sbin/rmt --rsh-command=/usr/bin/ssh\n");
                    return 0;
                },
                .usage_ => {
                    u.out(u.helpText("tar"));
                    return 0;
                },
                .null_ => nuls = true,
                .exclude => {
                    var e = template;
                    e.pat = v;
                    excludes.push(e);
                },
                .vcs => for ([_][]const u8{ "CVS", ".cvsignore", "RCS", "SCCS", ".git", ".gitignore", ".gitmodules", ".gitattributes", ".svn", ".arch-ids", "{arch}", "=RELEASE-ID", "=meta-update", "=update", ".bzr", ".bzrignore", ".bzrtags", ".hg", ".hgignore", ".hgtags", "_darcs" }) |n| excludes.push(.{ .pat = n, .wild = false }),
                .caches => tags.push(.{ .name = "CACHEDIR.TAG", .how = .contents, .cache = true }),
                .caches_all => tags.push(.{ .name = "CACHEDIR.TAG", .how = .all, .cache = true }),
                .caches_under => tags.push(.{ .name = "CACHEDIR.TAG", .how = .under, .cache = true }),
                .tag => tags.push(.{ .name = v, .how = .contents }),
                .tag_all => tags.push(.{ .name = v, .how = .all }),
                .tag_under => tags.push(.{ .name = v, .how = .under }),
                .backups => for ([_][]const u8{ ".#*", "*~", "#*#" }) |n| excludes.push(.{ .pat = n }),
                .icase => template.icase = true,
                .no_icase => template.icase = false,
                .add_file => names.push(.{ .text = v, .dir = dirs.items.len, .glob = o.wild }),
                .pax_option => {
                    var it2 = std.mem.splitScalar(u8, v, ',');
                    while (it2.next()) |x| if (std.mem.startsWith(u8, x, "delete=")) o.pax_delete.push(x[7..]) else if (!u.same(x, "exthdr.name=%d/PaxHeaders/%f")) return hint("--pax-option: '{s}' is not supported", .{x});
                },
                .quoting => if (!u.same(v, "escape")) return hint("--quoting-style: '{s}' is not supported", .{v}),
                .anchored => template.anchored = true,
                .no_anchored => template.anchored = false,
                .wildcards => {
                    template.wild = true;
                    o.wild = true;
                },
                .no_wildcards => {
                    template.wild = false;
                    o.wild = false;
                },
                .slash => template.slash = true,
                .no_slash => template.slash = false,
                .strip => o.strip = std.fmt.parseInt(usize, v, 10) catch return hint("{s}: Invalid number of elements", .{v}),
                .transform => if (!addTransform(v)) return hint("Invalid transform expression", .{}),
                .hard => o.hard_deref = true,
                .no_recursion => o.recurse = false,
                .recursion => o.recurse = true,
                .one_fs => o.one_fs = true,
                .sort => o.sort = std.meta.stringToEnum(@TypeOf(o.sort), v) orelse return hint("invalid argument '{s}' for '--sort'", .{v}),
                .owner => if (!owner(v, false)) return hint("Invalid owner", .{}),
                .group => if (!owner(v, true)) return hint("Invalid group", .{}),
                .mode => o.chmod = v,
                .mtime => o.mtime = date(v) orelse return 2,
                .newer_mtime => o.newer = date(v) orelse return 2,
                .clamp => o.clamp = true,
                .no_perms => o.perms = false,
                .same_owner => o.owner = true,
                .numeric => o.numeric = true,
                .skip_old => o.old = .skip,
                .keep_newer => o.old = .newer,
                .overwrite => o.old = .overwrite,
                .keep_link => o.keep_dir_link = true,
                .top => {
                    o.top = it.val;
                    o.top_auto = it.val == null;
                },
                .totals => o.totals = true,
                .remove => o.remove = true,
                .full_time => o.full_time = true,
                .utc => datetime.setUtc(),
                .index => say_fd = openOut(v, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }),
                .ignore_failed => o.ignore_failed = true,
                .shown => o.show_transformed = true,
                .old_archive => o.format = .v7,
                .posix => o.format = .pax,
                else => {},
            },
        }
    }
    if (o.mode == .none) return hint("You must specify one of the '-Acdtrux', '--delete' or '--test-label' options", .{});
    if (short_o) {
        if (o.mode == .create or o.mode == .append or o.mode == .update) o.format = .v7 else o.owner = false;
    }
    if (o.file == null) o.file = u.getEnv("TAPE") orelse "-";
    is_root = linux.geteuid() == 0;
    mask = u.umask(0);
    _ = u.umask(mask);
    if (o.top_auto) {
        var base = u.basename(o.file.?);
        for ([_][]const u8{ ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lzma", ".tgz", ".tbz2", ".tbz", ".txz", ".tzst", ".tar" }) |x| if (std.mem.endsWith(u8, base, x)) {
            base = base[0 .. base.len - x.len];
            break;
        };
        o.top = base;
    }
    if (o.mode == .create and o.auto and o.program == null) o.program = byName(o.file.?);
    // an archive on the way to standard output, and files going there, leave no room for names
    if (o.stdout and say_fd == 1) say_fd = 2;
    var at: usize = 0;
    switch (o.mode) {
        .create => {
            if (names.items.len == 0 and !o.null_names) return hint("Cowardly refusing to create an empty archive", .{});
            create();
        },
        .append, .update, .concat, .delete => change(),
        else => {
            var r = Reader.open(o.file.?);
            if (o.mode != .list and o.mode != .test_label) {
                cd(&at, dirs.items.len);
                if (o.top) |t| parents(u.allocPrint(u.alloc, "{s}/", .{t}) catch return 2);
            }
            if (o.mode == .test_label) {
                const e = next(&r);
                const l: ?[]const u8 = if (e) |x| (if (x.kind == 'V') x.name else null) else null;
                if (names.items.len == 0) {
                    if (l) |t| u.outf("{s}\n", .{t});
                    return status;
                }
                for (names.items) |n| if (l != null and (u.same(n.text, l.?) or n.glob and u.matchPat(n.text, l.?))) return 0;
                return 1;
            }
            if (o.null_names and names.items.len == 0) {} else if (o.mode == .list) list(&r) else if (o.mode == .diff) compare(&r) else extract(&r);
            r.close();
            missing();
        },
    }
    u.flush();
    if (status == 2) u.err("tar: Exiting with failure status due to previous errors\n");
    return status;
}
