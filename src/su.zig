// Copyright © 2026-2027 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// su - util-linux style, with /etc/shadow and without PAM.
// It works for others than root from a file of its own that is setuid root (main.zig drops the privilege for every other applet):
//   install -m 4755 cmdbox /usr/bin/su
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const g = @import("getopt.zig");
const pass = @import("passwd.zig");
const c = @cImport({
    @cInclude("unistd.h");
    @cInclude("pwd.h");
    @cInclude("grp.h");
    @cInclude("stdlib.h");
});

const eql = std.mem.eql;
const root_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin";
const user_path = "/usr/local/bin:/usr/bin";

const help =
    \\
    \\Usage:
    \\ su [options] [-] [<user> [<argument>...]]
    \\
    \\Change the effective user ID and group ID to that of <user>.
    \\A mere - implies -l.  If <user> is not given, root is assumed.
    \\
    \\Options:
    \\ -m, -p, --preserve-environment  do not reset environment variables
    \\ -, -l, --login                  make the shell a login shell
    \\ -c, --command <command>         pass a single command to the shell with -c
    \\ -s, --shell <shell>             run <shell> if /etc/shells allows it
    \\
    \\ -h, --help                      display this help
    \\
    \\
;

/// Whoever starts a setuid file chooses its descriptors, limits and environment.
fn settle() void {
    while (true) {
        const rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (!u.ok(rc)) break;
        if (rc > 2) {
            _ = linux.close(@intCast(rc));
            break;
        }
    }
    const all = linux.rlimit{ .cur = linux.RLIM.INFINITY, .max = linux.RLIM.INFINITY };
    _ = linux.setrlimit(.FSIZE, &all);
    _ = linux.syscall1(.umask, 0o022);
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    return d == 0;
}

fn refuse() u8 {
    const t = linux.timespec{ .sec = 2, .nsec = 0 };
    _ = linux.nanosleep(&t, null);
    u.err("su: Authentication failure\n");
    return 1;
}

/// The password of a user who has none yet, where the system allows to choose it here: /etc/su-first-password is there,
/// it is root and its entry says that nobody has set one ("!unprovisioned").
fn first(user: []const u8, acct: pass.Acct, fields: [][]const u8) bool {
    if (!eql(u8, user, "root") or !eql(u8, fields[1], "!unprovisioned") or fields.len < 3) return false;
    const st = u.stat("/etc/su-first-password", false) orelse return false;
    if (st.uid != 0 or c.isatty(0) == 0) return false;
    u.err("There is no password for root yet.  Choose one; su asks for it from now on.\n");
    const a = pass.readPassword("New password: ") orelse return false;
    const b = pass.readPassword("Retype new password: ") orelse return false;
    if (a.len == 0 or !eql(u8, a, b)) {
        u.err(if (a.len == 0) "su: No password supplied\n" else "Sorry, passwords do not match.\n");
        return false;
    }
    fields[1] = pass.hashPassword(a, .sha512, null) orelse return false;
    fields[2] = u.allocPrint(u.alloc, "{d}", .{pass.today()}) catch return false;
    // Another su may have set one in the meantime.
    const now = pass.loadAcct("");
    if (!eql(u8, now.shadow_data, acct.shadow_data)) return false;
    if (pass.writeAtomic("/etc/shadow", pass.replaceLine(now.shadow_data, user, pass.joinFields(fields)))) return true;
    u.err("su: cannot write /etc/shadow\n");
    return false;
}

fn allowed(user: []const u8) bool {
    const acct = pass.loadAcct("");
    const line = pass.findLine(acct.shadow_data, user) orelse return false;
    const f = pass.splitFields(line);
    if (f.len < 2) return false;
    if (first(user, acct, f)) return true;
    if (eql(u8, f[1], "!unprovisioned") and u.stat("/etc/su-first-password", false) != null and c.isatty(0) != 0) return false;
    const pw = pass.readPassword("Password: ") orelse return false;
    if (f[1].len == 0 or f[1][0] == '!' or f[1][0] == '*') return false;
    const h = pass.crypt(u.zstr(pw).ptr, u.zstr(f[1]).ptr) orelse return false;
    return same(std.mem.span(h), f[1]);
}

fn listedShell(shell: []const u8) bool {
    const data = @import("mount.zig").readFile("/etc/shells") orelse return false;
    var it = std.mem.tokenizeAny(u8, data, "\r\n");
    while (it.next()) |l| if (l[0] == '/' and eql(u8, l, shell)) return true;
    return false;
}

/// What the dynamic loader drops for a setuid file, and what makes a shell run or split things on its own.
fn dangerous(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "BASH_FUNC_")) return true;
    for ([_][]const u8{ "BASH_ENV", "ENV", "IFS", "PS4", "SHELLOPTS", "BASHOPTS", "ZDOTDIR", "GCONV_PATH", "LOCPATH", "NLSPATH", "TMPDIR", "MALLOC_TRACE" }) |x| {
        if (eql(u8, x, name)) return true;
    }
    return false;
}

fn set(name: [*:0]const u8, value: []const u8) void {
    _ = c.setenv(name, u.zstr(value).ptr, 1);
}

pub fn su(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "command", .key = 'c', .arg = .req },
        .{ .name = "fast", .key = 'f' },
        .{ .name = "help", .key = 'h' },
        .{ .name = "login", .key = 'l' },
        .{ .name = "preserve-environment", .key = 'p' },
        .{ .key = 'm' },
        .{ .name = "shell", .key = 's', .arg = .req },
    };
    settle();
    const uid = c.getuid();
    var login = false;
    var keep = false;
    var command: ?[]const u8 = null;
    var shell: ?[]const u8 = null;
    var user: []const u8 = "root";
    // Options may follow a mere "-", too; what follows the user is for the shell.
    var left = args;
    while (true) {
        var p = g.Parser.init("su", left, &opts);
        p.stop_at_operand = true;
        while (p.next() catch return 1) |it| switch (it.key) {
            'c' => command = it.val,
            'h' => {
                u.out(help);
                return 0;
            },
            'l' => login = true,
            'm', 'p' => keep = true,
            's' => shell = it.val,
            else => {},
        };
        left = p.rest();
        if (left.len == 0 or !eql(u8, left[0], "-")) break;
        login = true;
        left = left[1..];
    }
    if (left.len > 0) {
        user = left[0];
        left = left[1..];
    }
    if (c.geteuid() != 0) {
        u.err("su: must be setuid root to work\n");
        return 1;
    }
    const entry = c.getpwnam(u.zstr(user).ptr);
    if (entry == null) {
        u.errf("su: user {s} does not exist\n", .{user});
        return 1;
    }
    const to_uid = entry.*.pw_uid;
    const to_gid = entry.*.pw_gid;
    const home = u.alloc.dupe(u8, std.mem.span(entry.*.pw_dir)) catch return 1;
    var own = u.alloc.dupe(u8, std.mem.span(entry.*.pw_shell)) catch return 1;
    if (own.len == 0) own = u.alloc.dupe(u8, "/bin/sh") catch return 1;

    if (uid != 0 and !allowed(user)) return refuse();

    // A user with a shell of its own kind (nologin) does not get another one.
    const restricted = uid != 0 and !listedShell(own);
    if (shell == null and keep and !login) if (c.getenv("SHELL")) |s| {
        shell = std.mem.span(s);
    };
    if (restricted or shell == null) shell = own;

    if (c.initgroups(u.zstr(user).ptr, to_gid) != 0 or c.setgid(to_gid) != 0 or c.setuid(to_uid) != 0 or c.getuid() != to_uid or c.geteuid() != to_uid) {
        u.err("su: cannot set user id\n");
        return 1;
    }

    const path = if (to_uid == 0) root_path else user_path;
    if (login) {
        const term: ?[]const u8 = if (c.getenv("TERM")) |t| (u.alloc.dupe(u8, std.mem.span(t)) catch null) else null;
        _ = c.clearenv();
        if (term) |t| set("TERM", t);
        if (!u.ok(linux.chdir(u.zstr(home).ptr))) {
            u.errf("su: warning: cannot change directory to {s}\n", .{home});
            _ = linux.chdir("/");
        }
    } else {
        var drop = u.Vec([]const u8).init(u.alloc);
        for (u.raw_env) |e| {
            const s = std.mem.span(e orelse break);
            const n = std.mem.indexOfScalar(u8, s, '=') orelse s.len;
            if (uid != 0 and dangerous(s[0..n])) drop.push(s[0..n]);
        }
        for (drop.items) |n| _ = c.unsetenv(u.zstr(n).ptr);
    }
    if (!keep or login) {
        set("HOME", home);
        set("SHELL", shell.?);
        if (to_uid != 0 or login) {
            set("USER", user);
            set("LOGNAME", user);
        }
    }
    // The places of the one who asked are not searched as root.
    if (login or to_uid != uid) set("PATH", path);

    const base = u.basename(shell.?);
    var argv = u.Vec(?[*:0]const u8).init(u.alloc);
    argv.push((if (login) u.zstr(u.allocPrint(u.alloc, "-{s}", .{base}) catch return 1) else u.zstr(base)).ptr);
    if (command) |x| {
        argv.push("-c");
        argv.push(u.zstr(x).ptr);
    }
    for (left) |x| argv.push(u.zstr(x).ptr);
    argv.push(null);
    _ = c.execv(u.zstr(shell.?).ptr, @ptrCast(@constCast(argv.items.ptr)));
    const e = std.c._errno().*;
    u.errf("su: failed to execute {s}: {s}\n", .{ shell.?, if (e == 2) "No such file or directory" else "Permission denied" });
    return if (e == 2) 127 else 126;
}
