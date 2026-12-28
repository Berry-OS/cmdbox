// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// flock - hold a file lock while a command runs; setsid - run a command in a new session
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const proc = @import("proc.zig");
const linux = std.os.linux;
const LOCK = struct {
    const SH = 1;
    const EX = 2;
    const NB = 4;
    const UN = 8;
};

pub fn flock(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "shared", .key = 's' },
        .{ .name = "exclusive", .key = 'x' },
        .{ .key = 'e' },
        .{ .name = "unlock", .key = 'u' },
        .{ .name = "nonblock", .key = 'n' },
        .{ .name = "nonblocking", .key = 'n' },
        .{ .name = "nb", .key = 'n' },
        .{ .name = "timeout", .key = 'w', .arg = .req },
        .{ .name = "wait", .key = 'w', .arg = .req },
        .{ .name = "conflict-exit-code", .key = 'E', .arg = .req },
        .{ .name = "close", .key = 'o' },
        .{ .name = "no-fork", .key = 'F' },
        .{ .name = "fcntl", .key = 128 },
        .{ .name = "verbose", .key = 129 },
        .{ .name = "help", .key = 'h' },
        .{ .name = "version", .key = 'V' },
    };
    var p = g.Parser.init("flock", args, &opts);
    p.stop_at_operand = true;
    var how: i32 = LOCK.EX;
    var nonblock = false;
    var limit: ?f64 = null;
    var conflict: u8 = 1;
    var close = false;
    var no_fork = false;
    var ofd = false;
    var verbose = false;
    while (p.next() catch return 64) |it| switch (it.key) {
        's' => how = LOCK.SH,
        'x', 'e' => how = LOCK.EX,
        'u' => how = LOCK.UN,
        'n' => nonblock = true,
        'w' => limit = std.fmt.parseFloat(f64, it.val.?) catch return fail("invalid timeout value: '{s}'", .{it.val.?}, 64),
        'E' => conflict = std.fmt.parseInt(u8, it.val.?, 10) catch return fail("exit code out of range (expected 0 to 255)", .{}, 64),
        'o' => close = true,
        'F' => no_fork = true,
        128 => ofd = true,
        129 => verbose = true,
        'h' => {
            u.out("Usage: flock [options] FILE|DIRECTORY COMMAND [ARGUMENT...]\n       flock [options] FILE|DIRECTORY -c COMMAND\n       flock [options] FD\nHold a file lock while a command runs.\n\n  -s, --shared                  get a shared lock\n  -x, --exclusive               get an exclusive lock (default)\n  -u, --unlock                  remove a lock\n  -n, --nonblock                fail rather than wait\n  -w, --timeout=SECS            wait for a limited time\n  -E, --conflict-exit-code=N    exit code after a conflict or timeout (1)\n  -o, --close                   the command does not inherit the lock\n  -c, --command=COMMAND         run a string with the shell\n  -F, --no-fork                 run the command in this process\n      --fcntl                   use fcntl(F_OFD_SETLK)\n      --verbose                 say what happens\n");
            return 0;
        },
        else => {
            u.out("flock (cmdbox)\n");
            return 0;
        },
    };
    const rest = p.rest();
    if (rest.len == 0) return fail("not enough arguments", .{}, 64);
    if (no_fork and close) return fail("the --no-fork and --close options are incompatible", .{}, 64);
    var cmd = rest[1..];
    if (cmd.len > 0 and (u.same(cmd[0], "-c") or u.same(cmd[0], "--command"))) {
        if (cmd.len != 2) return fail("{s} requires exactly one command argument", .{cmd[0]}, 64);
        const sh = u.getEnv("SHELL") orelse "/bin/sh";
        const full = u.alloc.dupe([]const u8, &.{ if (sh.len > 0) sh else "/bin/sh", "-c", cmd[1] }) catch return 71;
        cmd = full;
    }
    var fd: i32 = undefined;
    if (cmd.len == 0) fd = std.fmt.parseInt(i32, rest[0], 10) catch return fail("bad file descriptor: '{s}'", .{rest[0]}, 64) else {
        const path = u.zstr(rest[0]);
        var rc = u.open(path, .{ .ACCMODE = if (ofd) .RDWR else .RDONLY, .CREAT = true, .NOCTTY = true }, 0o666);
        if (u.errno(rc) == .ISDIR) rc = u.open(path, .{ .ACCMODE = .RDONLY, .NOCTTY = true }, 0);
        if (!u.ok(rc)) return fail("cannot open lock file {s}: {s}", .{ rest[0], u.strerr(u.errno(rc)) }, if (u.errno(rc) == .NOENT or u.errno(rc) == .ACCES) 66 else 73);
        fd = @intCast(rc);
    }
    const start = u.nowMonoNanos();
    const until: ?i64 = if (limit) |s| start + @as(i64, @intFromFloat(@min(s, 1e9) * 1e9)) else null;
    while (true) {
        const wait = !nonblock and until == null;
        const e = lock(fd, how, ofd, wait);
        if (e == .SUCCESS) break;
        if (e == .INTR) continue;
        if (e != .AGAIN) return fail("{s}: {s}", .{ rest[0], u.strerr(e) }, if (e == .NOLCK or e == .NOMEM) 71 else 65);
        if (nonblock) {
            if (verbose) u.err("flock: failed to get lock\n");
            return conflict;
        }
        if (u.nowMonoNanos() >= until.?) {
            if (verbose) u.err("flock: timeout while waiting to get lock\n");
            return conflict;
        }
        var ts = linux.timespec{ .sec = 0, .nsec = 10_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    if (verbose) u.errf("flock: getting lock took {d}.{d:0>6} seconds\n", .{ @as(u64, @intCast(@divTrunc(u.nowMonoNanos() - start, 1_000_000_000))), @as(u64, @intCast(@mod(@divTrunc(u.nowMonoNanos() - start, 1000), 1_000_000))) });
    if (cmd.len == 0) return 0;
    if (verbose) u.errf("flock: executing {s}\n", .{cmd[0]});
    if (no_fork) return proc.exec("flock", cmd);
    const pid = linux.fork();
    if (!u.ok(pid)) return fail("fork failed", .{}, 71);
    if (pid == 0) {
        if (close) _ = linux.close(fd);
        linux.exit_group(if (proc.exec("flock", cmd) == 127) 69 else 126);
    }
    return proc.wait(pid);
}
fn lock(fd: i32, how: i32, ofd: bool, wait: bool) linux.E {
    if (!ofd) return u.errno(linux.flock(fd, how | @as(i32, if (wait) 0 else LOCK.NB)));
    // struct flock64, also on 32 bit
    const Lock = extern struct { type: i16, whence: i16 = 0, start: i64 = 0, len: i64 = 0, pid: i32 = 0 };
    var l = Lock{ .type = if (how == LOCK.SH) 0 else if (how == LOCK.UN) 2 else 1 };
    const cmd: usize = if (wait) 38 else 37; // F_OFD_SETLKW, F_OFD_SETLK
    const rc = linux.syscall3(if (@sizeOf(usize) == 4) .fcntl64 else .fcntl, @bitCast(@as(isize, fd)), cmd, @intFromPtr(&l));
    return if (u.errno(rc) == .ACCES) .AGAIN else u.errno(rc);
}
fn fail(comptime fmt: []const u8, args: anytype, rc: u8) u8 {
    u.errf("flock: " ++ fmt ++ "\n", args);
    return rc;
}

pub fn setsid(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "ctty", .key = 'c' },
        .{ .name = "fork", .key = 'f' },
        .{ .name = "wait", .key = 'w' },
        .{ .name = "help", .key = 'h' },
        .{ .name = "version", .key = 'V' },
    };
    var p = g.Parser.init("setsid", args, &opts);
    p.stop_at_operand = true;
    var ctty = false;
    var fork = false;
    var wait = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        'c' => ctty = true,
        'f' => fork = true,
        'w' => wait = true,
        'h' => {
            u.out("Usage: setsid [options] PROGRAM [ARGUMENT...]\nRun a program in a new session.\n\n  -c, --ctty   make the current terminal the controlling one\n  -f, --fork   always fork\n  -w, --wait   wait for the program and return its status\n");
            return 0;
        },
        else => {
            u.out("setsid (cmdbox)\n");
            return 0;
        },
    };
    const cmd = p.rest();
    if (cmd.len == 0) {
        u.err("setsid: no command specified\nTry 'setsid --help' for more information.\n");
        return 1;
    }
    if (fork or linux.syscall1(.getpgid, 0) == @as(usize, @intCast(linux.getpid()))) {
        const pid = linux.fork();
        if (!u.ok(pid)) return 1;
        if (pid != 0) return if (wait) proc.wait(pid) else 0;
    }
    if (!u.ok(linux.syscall0(.setsid))) {
        u.err("setsid: setsid failed\n");
        return 1;
    }
    if (ctty and !u.ok(linux.ioctl(0, linux.T.IOCSCTTY, 1))) {
        u.err("setsid: failed to set the controlling terminal\n");
        return 1;
    }
    return proc.exec("setsid", cmd);
}
