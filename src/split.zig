// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// split: cut the input into files, or into the standard input of commands.
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const bulk = @import("bulk.zig");
const linux = std.os.linux;

const usage =
    \\Usage: split [OPTION]... [FILE [PREFIX]]
    \\Output pieces of FILE to PREFIXaa, PREFIXab, ...;
    \\default size is 1000 lines, and default PREFIX is 'x'.
    \\
    \\  -a, --suffix-length=N   use suffixes of length N (default 2, longer when needed)
    \\      --additional-suffix=SUFFIX  append SUFFIX to the file names
    \\  -b, --bytes=SIZE        put SIZE bytes into each file
    \\  -C, --line-bytes=SIZE   put at most SIZE bytes of whole lines into each file
    \\  -d                      use numbers as suffixes, starting at 0
    \\      --numeric-suffixes[=FROM]  same as -d, but starting at FROM
    \\  -x                      use hexadecimal suffixes, starting at 0
    \\      --hex-suffixes[=FROM]  same as -x, but starting at FROM
    \\  -e, --elide-empty-files  do not create empty files with '-n'
    \\      --filter=COMMAND    write to a shell COMMAND; the file name is $FILE
    \\  -l, --lines=NUMBER      put NUMBER lines into each file
    \\  -n, --number=CHUNKS     make a number of files; see below
    \\  -t, --separator=SEP     use SEP instead of newline as the line separator; '\0' is NUL
    \\  -u, --unbuffered        copy at once from input to output with '-n r/...'
    \\      --verbose           say when a file is opened
    \\
    \\CHUNKS may be:
    \\  N       N files based on the size of the input
    \\  K/N     only the Kth of N, to standard output
    \\  l/N     N files without splitting lines
    \\  l/K/N   only the Kth of N of these
    \\  r/N     like 'l', but the lines are dealt out in turn
    \\  r/K/N   only the Kth of N of these
    \\
;

var kind: enum { letters, numeric, hex } = .letters;
var prefix: []const u8 = "x";
var extra: []const u8 = "";
var filter: ?[]const u8 = null;
var verbose = false;
var sep: u8 = '\n';
var len: usize = 2;
var auto = true; // longer suffixes when the short ones are used up
var first: u64 = 0;
var index: u64 = 0;
var input: ?u.Stat = null;
var old_pipe: linux.Sigaction = undefined;

fn digits() []const u8 {
    return switch (kind) {
        .letters => "abcdefghijklmnopqrstuvwxyz",
        .numeric => "0123456789",
        .hex => "0123456789abcdef",
    };
}
/// The name of the next file. Automatic suffixes go aa ... yz, zaaa ... zyzz, zzaaaa ...
fn nextName() []const u8 {
    const set = digits();
    var v = first +| index;
    index += 1;
    var width = len;
    var same: usize = 0;
    if (auto) {
        var room = (set.len - 1) * set.len;
        while (v >= room) {
            v -= room;
            room *|= set.len;
            same += 1;
            width += 1;
        }
    }
    var name = u.Vec(u8).init(u.alloc);
    name.pushSlice(prefix);
    name.pushN(set[set.len - 1], same);
    const start = name.items.len;
    name.pushN(set[0], width);
    var i = name.items.len;
    while (i > start) {
        i -= 1;
        name.items[i] = set[@intCast(v % set.len)];
        v /= set.len;
    }
    if (v > 0) bulk.fatal("output file suffixes exhausted", .{});
    name.pushSlice(extra);
    return name.items;
}

const Out = struct {
    fd: i32 = -1,
    pid: i32 = 0,
    name: []const u8 = "",
    open: bool = false,
    held: u.Vec(u8) = .init(u.alloc),

    fn begin(o: *Out) void {
        o.name = nextName();
        o.open = true;
        if (filter) |cmd| {
            if (verbose) u.outf("executing with FILE='{s}'\n", .{o.name});
            u.flush();
            u.setEnv("FILE", o.name);
            const env = u.envp(&.{});
            const given = u.getEnv("SHELL") orelse "";
            const sh = u.zstr(if (given.len > 0) given else "/bin/sh");
            const av = [_:null]?[*:0]const u8{ u.zstr(u.basename(sh)), "-c", u.zstr(cmd) };
            var fds: [2]i32 = undefined;
            const made = linux.pipe2(&fds, .{ .CLOEXEC = true });
            if (!u.ok(made)) bulk.fatal("failed to create pipe: {s}", .{u.strerr(u.errno(made))});
            const pid = linux.fork();
            if (!u.ok(pid)) bulk.fatal("fork system call failed: {s}", .{u.strerr(u.errno(pid))});
            if (pid == 0) {
                _ = linux.sigaction(.PIPE, &old_pipe, null);
                _ = linux.dup2(fds[0], 0);
                const rc = linux.execve(sh, &av, env);
                u.errf("split: failed to run command: \"{s} -c {s}\": {s}\n", .{ sh, cmd, u.strerr(u.errno(rc)) });
                linux.exit_group(1);
            }
            _ = linux.close(fds[0]);
            o.pid = @intCast(pid);
            o.fd = fds[1];
            return;
        }
        if (verbose) u.outf("creating file '{s}'\n", .{o.name});
        // not truncated before it is known to be another file than the input
        const rc = u.open(u.zstr(o.name), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o666);
        if (!u.ok(rc)) bulk.fatal("{s}: {s}", .{ o.name, u.strerr(u.errno(rc)) });
        o.fd = @intCast(rc);
        const st = u.statFd(o.fd) orelse return;
        if (input) |x| if (x.dev == st.dev and x.ino == st.ino) bulk.fatal("'{s}' would overwrite input; aborting", .{o.name});
        if (st.mode & linux.S.IFMT == linux.S.IFREG and st.size > 0) _ = linux.ftruncate(o.fd, 0);
    }
    fn write(o: *Out, data: []const u8) void {
        var n: usize = 0;
        while (n < data.len and o.fd >= 0) {
            const rc = linux.write(o.fd, data.ptr + n, data.len - n);
            switch (u.errno(rc)) {
                .SUCCESS => n += rc,
                .INTR => {},
                .PIPE => if (filter != null) { // the command wants no more
                    _ = linux.close(o.fd);
                    o.fd = -1;
                } else bulk.fatal("{s}: Broken pipe", .{o.name}),
                else => |e| bulk.fatal("{s}: {s}", .{ o.name, u.strerr(e) }),
            }
        }
    }
    fn part(o: *Out, text: *bulk.Text, from: u64, size: u64) void {
        var at = from;
        while (at < from + size) {
            const d = text.get(at, 1);
            const n: usize = @intCast(@min(d.len, from + size - at));
            o.write(d[0..n]);
            at += n;
        }
    }
    fn end(o: *Out) void {
        if (!o.open) return;
        o.open = false;
        if (o.fd >= 0) _ = linux.close(o.fd);
        o.fd = -1;
        if (o.pid == 0) return;
        var st: u32 = 0;
        while (u.errno(linux.waitpid(o.pid, &st, 0)) == .INTR) {}
        o.pid = 0;
        const sig = st & 0x7f;
        if (sig != 0 and sig != 13) bulk.fatal("with FILE={s}, signal {d} from command: {s}", .{ o.name, sig, filter.? });
        const code: u8 = @truncate(st >> 8);
        if (sig == 0 and code != 0) {
            bulk.trouble = code;
            bulk.fatal("with FILE={s}, exit {d} from command: {s}", .{ o.name, code, filter.? });
        }
    }
};

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    u.errf("split: " ++ fmt ++ "\n", args);
    return 1;
}
fn number(s: []const u8) ?u64 {
    const n = @import("fileutil.zig").parseNumberDd(s) orelse return null;
    return if (n == 0) null else n;
}

pub fn run(given: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "suffix-length", .key = 'a', .arg = .req },
        .{ .name = "bytes", .key = 'b', .arg = .req },
        .{ .name = "line-bytes", .key = 'C', .arg = .req },
        .{ .key = 'd' },
        .{ .name = "numeric-suffixes", .key = 130, .arg = .opt },
        .{ .name = "hex-suffixes", .key = 131, .arg = .opt },
        .{ .key = 'x' },
        .{ .name = "elide-empty-files", .key = 'e' },
        .{ .name = "filter", .key = 134, .arg = .req },
        .{ .name = "lines", .key = 'l', .arg = .req },
        .{ .name = "number", .key = 'n', .arg = .req },
        .{ .name = "additional-suffix", .key = 132, .arg = .req },
        .{ .name = "unbuffered", .key = 'u' },
        .{ .name = "verbose", .key = 133 },
        .{ .name = "separator", .key = 't', .arg = .req },
        .{ .name = "help", .key = 128 },
        .{ .name = "version", .key = 129 },
    };
    // the old form of -l: split -100 FILE
    const args = u.alloc.dupe([]const u8, given) catch bulk.exhausted();
    for (args) |*a| {
        if (u.same(a.*, "--")) break;
        if (a.len > 1 and a.*[0] == '-' and std.mem.indexOfNone(u8, a.*[1..], "0123456789") == null) a.* = std.mem.concat(u.alloc, u8, &.{ "-l", a.*[1..] }) catch bulk.exhausted();
    }
    var how: enum { lines, bytes, line_bytes, chunks, line_chunks, turns } = .lines;
    var ways: usize = 0;
    var each: u64 = 1000;
    var only: u64 = 0;
    var from: ?[]const u8 = null;
    var elide = false;
    var at_once = false;
    var p = g.Parser.init("split", args, &opts);
    while (p.next() catch return 1) |it| {
        const v = it.val orelse "";
        switch (it.key) {
            'a' => {
                len = std.fmt.parseInt(usize, v, 10) catch return fail("invalid suffix length: '{s}'", .{v});
                if (len > 255) return fail("invalid suffix length: '{s}'", .{v});
                auto = len == 0;
                if (auto) len = 2;
            },
            'b', 'C', 'l' => {
                each = number(v) orelse return fail("invalid number of {s}: '{s}'", .{ if (it.key == 'l') "lines" else "bytes", v });
                how = switch (it.key) {
                    'b' => .bytes,
                    'C' => .line_bytes,
                    else => .lines,
                };
                ways += 1;
            },
            'n' => {
                var s = v;
                how = .chunks;
                if (std.mem.startsWith(u8, s, "l/") or std.mem.startsWith(u8, s, "r/")) {
                    how = if (s[0] == 'l') .line_chunks else .turns;
                    s = s[2..];
                }
                const cut = std.mem.indexOfScalar(u8, s, '/');
                const n = if (cut) |x| s[x + 1 ..] else s;
                each = number(n) orelse return fail("invalid number of chunks: '{s}'", .{n});
                if (cut) |x| {
                    only = number(s[0..x]) orelse 0;
                    if (only == 0 or only > each) return fail("invalid chunk number: '{s}'", .{s[0..x]});
                }
                ways += 1;
            },
            'd', 130, 'x', 131 => {
                kind = if (it.key == 'd' or it.key == 130) .numeric else .hex;
                from = it.val;
                first = 0;
                if (it.val) |x| first = std.fmt.parseInt(u64, x, @intCast(digits().len)) catch return fail("'{s}': invalid start value for {s} suffix", .{ x, if (kind == .hex) "hexadecimal" else "numerical" });
            },
            'e' => elide = true,
            'u' => at_once = true,
            't' => {
                if (v.len == 0) return fail("empty record separator", .{});
                if (v.len > 1 and !u.same(v, "\\0")) return fail("multi-character separator '{s}'", .{v});
                sep = if (v.len > 1) 0 else v[0];
            },
            128 => {
                u.out(usage);
                return 0;
            },
            129 => {
                u.out("split (cmdbox)\n");
                return 0;
            },
            132 => {
                if (std.mem.indexOfScalar(u8, v, '/') != null) return fail("invalid suffix '{s}', contains directory separator", .{v});
                extra = v;
            },
            133 => verbose = true,
            else => filter = v,
        }
    }
    if (ways > 1) return fail("cannot split in more than one way", .{});
    const ops = p.operands.items;
    if (ops.len > 2) return fail("extra operand '{s}'\nTry 'split --help' for more information.", .{ops[2]});
    if (ops.len > 1) prefix = ops[1];
    if (filter != null and only > 0) return fail("--filter does not process a chunk extracted to standard output", .{});
    const chunked = how == .chunks or how == .line_chunks or how == .turns;
    if (chunked) {
        var need: usize = 1;
        var most = each - 1 + (if (first < each) first else 0);
        while (most >= digits().len) : (need += 1) most /= digits().len;
        if (!auto and len < need) return fail("the suffix length needs to be at least {d}", .{need});
        if (auto) len = @max(2, need);
    }
    if (chunked or from != null) auto = false;
    if (from) |x| if (x.len > len) return fail("numerical suffix start value is too large for the suffix length", .{});

    const name = if (ops.len > 0) ops[0] else "-";
    var fd: i32 = 0;
    if (!u.same(name, "-")) {
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (!u.ok(rc)) return fail("cannot open '{s}' for reading: {s}", .{ name, u.strerr(u.errno(rc)) });
        fd = @intCast(rc);
    }
    if (u.statFd(fd)) |st| if (st.mode & linux.S.IFMT == linux.S.IFREG) {
        input = st;
    };
    if (filter != null) {
        const ign = linux.Sigaction{ .handler = .{ .handler = @ptrFromInt(1) }, .mask = @splat(0), .flags = 0 };
        _ = linux.sigaction(.PIPE, &ign, &old_pipe);
    }
    switch (how) {
        .lines, .bytes => pieces(fd, each, how == .bytes),
        .turns => turns(fd, each, only, elide, at_once),
        else => {
            // these need to look ahead; a pipe goes to a temporary file if it is large
            var text = bulk.Text.open(fd, 1 << 20);
            defer text.deinit();
            if (how == .line_bytes) lineBytes(&text, each) else chunks(&text, each, only, how == .line_chunks, elide);
        },
    }
    return 0;
}

/// Files of so many lines or bytes.
fn pieces(fd: i32, each: u64, bytes: bool) void {
    const buf = u.alloc.alloc(u8, 128 * 1024) catch bulk.exhausted();
    var o = Out{};
    var left = each;
    while (true) {
        var rest: []const u8 = buf[0..bulk.readSome(fd, buf)];
        if (rest.len == 0) break;
        while (rest.len > 0) {
            if (!o.open) o.begin();
            var n: usize = 0;
            if (bytes) {
                n = @intCast(@min(left, rest.len));
                left -= n;
            } else while (left > 0) {
                n = if (std.mem.indexOfScalarPos(u8, rest, n, sep)) |at| at + 1 else {
                    n = rest.len;
                    break;
                };
                left -= 1;
            }
            o.write(rest[0..n]);
            rest = rest[n..];
            if (left == 0) {
                o.end();
                left = each;
            }
        }
    }
    o.end();
}
/// Whole lines up to a size; a line that does not fit is cut.
fn lineBytes(text: *bulk.Text, each: u64) void {
    var o = Out{};
    var at: u64 = 0;
    while (at < text.size) {
        var size = @min(text.size - at, each);
        if (size == each) {
            var to = at + size;
            while (to > at) {
                const n: usize = @intCast(@min(to - at, 1 << 16));
                to -= n;
                if (std.mem.lastIndexOfScalar(u8, text.slice(to, n), sep)) |x| {
                    size = to + x + 1 - at;
                    break;
                }
            }
        }
        o.begin();
        o.part(text, at, size);
        o.end();
        at += size;
    }
}
/// So many files of about the same size. A line belongs to the one that it begins in.
fn chunks(text: *bulk.Text, n: u64, only: u64, whole: bool, elide: bool) void {
    var o = Out{ .name = "standard output" };
    var at: u64 = 0;
    var bound: u64 = 0;
    var k: u64 = 0;
    while (k < n) : (k += 1) {
        bound += text.size / n + @intFromBool(k < text.size % n);
        var to = bound;
        if (whole and at >= bound) to = at else if (whole) {
            to -= 1;
            while (to < text.size) {
                const d = text.get(to, 1);
                if (std.mem.indexOfScalar(u8, d, sep)) |x| {
                    to += x + 1;
                    break;
                }
                to += d.len;
            }
        }
        if (only == k + 1) {
            o.fd = 1;
            o.part(text, at, to - at);
            return;
        }
        if (only == 0 and !(elide and to == at)) {
            o.begin();
            o.part(text, at, to - at);
            o.end();
        }
        at = to;
    }
}
/// The lines go to the files in turn.
fn turns(fd: i32, n: u64, only: u64, elide: bool, at_once: bool) void {
    const buf = u.alloc.alloc(u8, 128 * 1024) catch bulk.exhausted();
    const outs = u.alloc.alloc(Out, if (only > 0) 1 else std.math.cast(usize, n) orelse bulk.exhausted()) catch bulk.exhausted();
    @memset(outs, .{});
    if (only > 0) outs[0] = .{ .fd = 1, .name = "standard output", .open = true } else {
        // all of them are open at the same time
        var lim: linux.rlimit = undefined;
        if (u.ok(linux.getrlimit(.NOFILE, &lim))) {
            lim.cur = lim.max;
            _ = linux.setrlimit(.NOFILE, &lim);
        }
        if (!elide) for (outs) |*o| o.begin();
    }
    var k: u64 = 0;
    while (true) {
        var rest: []const u8 = buf[0..bulk.readSome(fd, buf)];
        if (rest.len == 0) break;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, sep);
            const line = rest[0..if (nl) |x| x + 1 else rest.len];
            rest = rest[line.len..];
            if (only == 0 or k == only - 1) {
                const o = &outs[if (only > 0) 0 else @intCast(k)];
                if (!o.open) o.begin();
                if (at_once) o.write(line) else {
                    o.held.pushSlice(line);
                    if (o.held.items.len >= 16 * 1024) {
                        o.write(o.held.items);
                        o.held.items.len = 0;
                    }
                }
            }
            if (nl != null) k = (k + 1) % n;
        }
    }
    for (outs) |*o| o.write(o.held.items);
    if (only == 0) for (outs) |*o| o.end();
}
