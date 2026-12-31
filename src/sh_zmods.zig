//! Commands of zsh modules: zselect, zpty, ztcp (zsh/net/tcp), zsocket (zsh/net/socket) and pcre_* (zsh/pcre).
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const G = @import("sh_glob.zig");
const C = @import("sh_zcmd.zig");
const P = @import("sh_parse.zig");
const inet = @import("inet.zig");

const Allocator = std.mem.Allocator;
const Args = []const []const u8;
const same = u.same;
const warn = C.warn;

const Flags = struct {
    on: std.StaticBitSet(128) = .initEmpty(),
    arg: []const u8 = "",
    args: Args,

    fn has(f: *const Flags, ch: u8) bool {
        return f.on.isSet(ch);
    }
};
/// Options of one letter; the one in `with` has an argument. Null: something was wrong and has been said.
fn options(name: []const u8, args0: Args, letters: []const u8, with: u8) ?Flags {
    var f = Flags{ .args = args0 };
    while (f.args.len > 0 and f.args[0].len > 1 and f.args[0][0] == '-') {
        const w = f.args[0];
        f.args = f.args[1..];
        if (same(w, "--")) break;
        for (w[1..], 2..) |ch, next| {
            if (ch >= 128 or std.mem.indexOfScalar(u8, letters, ch) == null) {
                _ = warn(name, "bad option: -{c}", .{ch});
                return null;
            }
            f.on.set(ch);
            if (ch != with) continue;
            if (next < w.len) f.arg = w[next..] else if (f.args.len > 0) {
                f.arg = f.args[0];
                f.args = f.args[1..];
            } else {
                _ = warn(name, "argument expected: -{c}", .{ch});
                return null;
            }
            break;
        }
    }
    return f;
}
fn number(s: []const u8) i32 {
    var end: usize = 0;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    return std.fmt.parseInt(i32, s[0..end], 10) catch 0;
}
fn drop(list: anytype, i: usize) void {
    for (i + 1..list.items.len) |k| list.items[k - 1] = list.items[k];
    list.items.len -= 1;
}
fn reply(a: Allocator, fd: i32) void {
    _ = S.setVar("REPLY", S.fmtU(a, @as(u32, @intCast(fd))));
}
/// To the wanted number, or out of the way of the numbers that scripts use. -1: no.
fn place(fd: i32, want: i32) i32 {
    if (want == fd) return fd;
    const rc = if (want > 0) linux.dup3(fd, want, 0) else linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 10);
    const e = u.ok(rc);
    _ = linux.close(fd);
    return if (e) @intCast(rc) else -1;
}
fn waiting(name: []const u8, fd: i32) ?bool {
    var p = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&p, 1, 0);
    if (u.ok(rc)) return rc > 0;
    _ = warn(name, "poll error: {s}", .{S.lowerErr(u.errno(rc))});
    return null;
}

// ----- zsh/zselect
pub fn zselect(a: Allocator, name: []const u8, args: Args) u8 {
    var into: []const u8 = "reply";
    var hash: ?[]const u8 = null;
    var fds = u.Vec(linux.pollfd).init(a);
    var kinds = u.Vec(u8).init(a);
    var kind: u8 = 'r';
    var wait: i32 = -1;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        var k: usize = 0;
        if (w.len > 0 and w[0] == '-') k = 1 else if (w.len == 0) return warn(name, "expecting file descriptor: {s}", .{w});
        while (k < w.len) {
            const ch = w[k];
            switch (ch) {
                'a', 'A', 't' => {
                    var x = w[k + 1 ..];
                    k = w.len;
                    if (x.len == 0) {
                        i += 1;
                        if (i >= args.len) return warn(name, "argument expected after -{c}", .{ch});
                        x = args[i];
                    }
                    if (ch != 't') {
                        if (x.len == 0 or std.ascii.isDigit(x[0]) or !P.Parser.validName(x)) return warn(name, "invalid array name: {s}", .{x});
                        if (ch == 'a') into = x else hash = x;
                        continue;
                    }
                    if (x.len == 0 or !std.ascii.isDigit(x[0])) return warn(name, "number expected after -t", .{});
                    const n = std.fmt.parseInt(i32, x, 10) catch return warn(name, "garbage after -t argument: {s}", .{std.mem.trimStart(u8, x, "0123456789")});
                    wait = n *| 10;
                },
                'r', 'w', 'e' => {
                    kind = ch;
                    k += 1;
                },
                else => {
                    if (!std.ascii.isDigit(ch)) return warn(name, "expecting file descriptor: {s}", .{w[k..]});
                    const fd = std.fmt.parseInt(i32, w[k..], 10) catch return warn(name, "garbage after file descriptor: {s}", .{std.mem.trimStart(u8, w[k..], "0123456789")});
                    fds.push(.{ .fd = fd, .events = if (kind == 'r') linux.POLL.IN else if (kind == 'w') linux.POLL.OUT else linux.POLL.PRI, .revents = 0 });
                    kinds.push(kind);
                    k = w.len;
                },
            }
        }
    }
    while (true) {
        const rc = linux.poll(fds.items.ptr, fds.items.len, wait);
        if (u.errno(rc) == .INTR) {
            S.runTraps();
            if (S.flow != .none) return 1;
            continue;
        }
        if (!u.ok(rc)) return warn(name, "error on select: {s}", .{S.lowerErr(u.errno(rc))});
        if (rc == 0) return 1;
        break;
    }
    var o = u.Vec([]const u8).init(a);
    for ("rwe") |which| {
        var said = false;
        for (fds.items, kinds.items, 0..) |f, kd, at| {
            if (kd != which or f.revents == 0) continue;
            if (f.revents & linux.POLL.NVAL != 0) return warn(name, "error on select: bad file descriptor", .{});
            if (kd == 'e' and f.revents & linux.POLL.PRI == 0) continue;
            const twice = for (fds.items[0..at], kinds.items[0..at]) |g, kg| {
                if (g.fd == f.fd and kg == kd) break true;
            } else false;
            if (twice) continue;
            const text = S.fmtU(a, @as(u32, @intCast(f.fd)));
            if (hash != null) {
                var n: usize = 0;
                while (n < o.items.len and !same(o.items[n], text)) n += 2;
                if (n < o.items.len) o.items[n + 1] = std.mem.concat(a, u8, &.{ o.items[n + 1], &.{which} }) catch "" else o.pushSlice(&.{ text, a.dupe(u8, &.{which}) catch "" });
                continue;
            }
            if (!said) o.push(a.dupe(u8, &.{ '-', which }) catch "");
            said = true;
            o.push(text);
        }
    }
    if (hash) |h| {
        const v = S.getOrCreateVar(h) orelse return 1;
        if (v.arr == null or !v.arr.?.assoc) S.setArr(v, S.newArr(true));
        _ = Z.setList(a, h, o.items);
    } else _ = Z.setList(a, into, o.items);
    return 0;
}

// ----- zsh/zpty
const Pty = struct { name: []const u8, args: Args, fd: i32, pid: i32, echo: bool, nblock: bool, fin: bool = false, read: ?u8 = null, old: []const u8 = "" };
var ptys = u.Vec(*Pty).init(u.alloc);

fn findPty(name: []const u8) ?*Pty {
    for (ptys.items) |p| if (same(p.name, name)) return p;
    return null;
}
fn endPty(p: *Pty) void {
    for (ptys.items, 0..) |x, i| if (x == p) {
        drop(&ptys, i);
        break;
    };
    if (!p.fin) _ = linux.close(p.fd);
    _ = linux.kill(-p.pid, .HUP);
    var status: u32 = 0;
    _ = linux.waitpid(p.pid, &status, linux.W.NOHANG);
}
/// The shell ends, and so do they.
pub fn atExit() void {
    while (ptys.items.len > 0) endPty(ptys.items[0]);
}
fn check(p: *Pty) void {
    if (p.read != null or p.fin) return;
    var b: [1]u8 = undefined;
    const rc = linux.read(p.fd, &b, 1);
    if (u.ok(rc) and rc == 1) {
        p.read = b[0];
        return;
    }
    var status: u32 = 0;
    _ = linux.waitpid(p.pid, &status, linux.W.NOHANG);
    if (!u.ok(linux.kill(p.pid, @enumFromInt(0)))) {
        p.fin = true;
        _ = linux.close(p.fd);
    }
}
fn newPty(a: Allocator, name: []const u8, args: Args, echo: bool, nblock: bool) u8 {
    const m = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (!u.ok(m)) return warn(name, "can't open pseudo terminal: {s}", .{S.lowerErr(u.errno(m))});
    var master: i32 = @intCast(m);
    const unlock: c_int = 0;
    _ = linux.ioctl(master, 0x40045431, @intFromPtr(&unlock)); // TIOCSPTLCK
    var n: c_uint = 0;
    _ = linux.ioctl(master, 0x80045430, @intFromPtr(&n)); // TIOCGPTN
    const path = u.zstr(u.allocPrint(a, "/dev/pts/{d}", .{n}) catch return 1);
    const text = std.mem.join(a, " ", args[1..]) catch return 1;
    u.flush();
    const pid = S.forkShell();
    if (!u.ok(pid)) {
        _ = linux.close(master);
        return warn(name, "can't create pty command {s}: {s}", .{ args[0], S.lowerErr(u.errno(pid)) });
    }
    if (pid == 0) {
        _ = linux.setsid();
        const s = linux.open(path, .{ .ACCMODE = .RDWR }, 0);
        if (!u.ok(s)) linux.exit_group(1);
        const slave: i32 = @intCast(s);
        _ = linux.ioctl(slave, 0x540E, 0); // TIOCSCTTY
        var size = std.posix.winsize{ .row = @intCast(std.math.clamp(S.parseInt(S.getVar("LINES") orelse "0") orelse 0, 0, 9999)), .col = @intCast(std.math.clamp(S.parseInt(S.getVar("COLUMNS") orelse "0") orelse 0, 0, 9999)), .xpixel = 0, .ypixel = 0 };
        if (size.col > 0) _ = linux.ioctl(slave, linux.T.IOCSWINSZ, @intFromPtr(&size));
        if (!echo) {
            var t: linux.termios = undefined;
            if (u.ok(linux.tcgetattr(slave, &t))) {
                t.lflag.ECHO = false;
                _ = linux.tcsetattr(slave, .NOW, &t);
            }
        }
        for (0..3) |fd| _ = linux.dup2(slave, @intCast(fd));
        if (slave > 2) _ = linux.close(slave);
        _ = linux.close(master);
        ptys.items.len = 0;
        S.childInit();
        S.script_name = "(zpty)";
        S.interactive = false;
        _ = S.setVar("TTY", path);
        while (true) {
            const rc = linux.write(1, "\x00", 1);
            if (rc == 1 or u.errno(rc) != .INTR and u.errno(rc) != .AGAIN) break;
        }
        const st = S.evalString(text);
        u.flush();
        S.exitChild(st);
    }
    master = place(master, 0);
    if (master < 0) return warn(name, "cannot duplicate fd", .{});
    var b: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(master, &b, 1);
        if (u.errno(rc) != .INTR) break;
    }
    if (nblock) {
        const old = linux.fcntl(master, linux.F.GETFL, 0);
        _ = linux.fcntl(master, linux.F.SETFL, old | 0o4000);
    }
    const p = u.alloc.create(Pty) catch return 1;
    var kept = u.Vec([]const u8).init(u.alloc);
    for (args[1..]) |x| kept.push(S.own(x));
    p.* = .{ .name = S.own(args[0]), .args = kept.items, .fd = master, .pid = @intCast(pid), .echo = echo, .nblock = nblock };
    ptys.push(p);
    std.mem.copyBackwards(*Pty, ptys.items[1..], ptys.items[0 .. ptys.items.len - 1]);
    ptys.items[0] = p;
    reply(a, master);
    return 0;
}
fn readPty(a: Allocator, name: []const u8, p: *Pty, args: Args, poll: bool, must: bool) u8 {
    if (args.len > 2) return warn(name, "too many arguments", .{});
    var pattern: ?G.Pattern = if (args.len > 1) G.Pattern.init(a, args[1]) else null;
    var o = u.Vec(u8).init(a);
    o.pushSlice(p.old);
    u.alloc.free(p.old);
    p.old = "";
    var seen = false;
    var hit = false;
    var again = false;
    var bad = false;
    if (p.read) |ch| {
        o.push(ch);
        p.read = null;
        seen = true;
    }
    var first = true;
    while (true) {
        if (poll) if (!(waiting(name, p.fd) orelse true)) break;
        if (first) {
            check(p);
            if (p.fin) break;
        }
        first = false;
        var got: ?u8 = null;
        if (p.read) |ch| {
            got = ch;
            p.read = null;
        } else {
            var b: [1]u8 = undefined;
            const rc = linux.read(p.fd, &b, 1);
            if (u.ok(rc) and rc == 1) got = b[0] else {
                if (u.errno(rc) == .INTR) {
                    S.runTraps();
                    if (S.flow != .none) break;
                    continue;
                }
                bad = true;
                again = u.errno(rc) == .AGAIN;
            }
        }
        if (got) |ch| {
            o.push(ch);
            seen = true;
        }
        if (pattern == null) {
            if (bad or args.len > 0 and got == '\n') break;
        } else {
            if (bad and !again) break;
            if (got != null) {
                hit = pattern.?.matches(o.items);
                if (hit) break;
            }
            if (again) {
                p.old = S.own(o.items);
                return 1;
            }
        }
        if (o.items.len >= 1024 * 1024) break;
    }
    if (args.len > 0) _ = S.setVar(args[0], o.items) else {
        u.out(o.items);
        u.flush();
    }
    if (seen and (pattern == null or hit or !must)) return 0;
    return if (p.fin) 2 else 1;
}
fn writePty(p: *Pty, text: []const u8) u8 {
    var s = text;
    while (s.len > 0) {
        const rc = linux.write(p.fd, s.ptr, s.len);
        if (u.ok(rc)) {
            s = s[rc..];
            continue;
        }
        if (u.errno(rc) == .AGAIN) {
            if (p.nblock) return @intFromBool(s.len == text.len);
            continue;
        }
        if (u.errno(rc) == .INTR) {
            S.runTraps();
            if (S.flow != .none) break;
            continue;
        }
        check(p);
        if (p.fin) break;
    }
    return if (s.len < text.len or text.len == 0) 0 else if (p.fin) 2 else 1;
}
pub fn zpty(a: Allocator, name: []const u8, args0: Args) u8 {
    const f = options(name, args0, "ebdmrwLnt", 0) orelse return 1;
    const args = f.args;
    const r = f.has('r');
    const w = f.has('w');
    if (r and w or (r or w) and (f.has('d') or f.has('e') or f.has('b') or f.has('L')) or w and (f.has('t') or f.has('m')) or
        f.has('n') and (f.has('b') or f.has('e') or r or f.has('t') or f.has('d') or f.has('L') or f.has('m')) or
        f.has('d') and (f.has('b') or f.has('e') or f.has('L') or f.has('t') or f.has('m')) or
        f.has('L') and (f.has('b') or f.has('e') or f.has('m'))) return warn(name, "illegal option combination", .{});
    if (r or w or f.has('t') and !f.has('d')) {
        if (args.len == 0) return warn(name, "missing pty command name", .{});
        const p = findPty(args[0]) orelse return warn(name, "no such pty command: {s}", .{args[0]});
        if (r or w) {
            if (p.fin) return 2;
            if (r) return readPty(a, name, p, args[1..], f.has('t'), f.has('m'));
            if (args.len > 1) {
                const t = std.mem.join(a, " ", args[1..]) catch return 1;
                return writePty(p, if (f.has('n')) t else std.mem.concat(a, u8, &.{ t, "\n" }) catch return 1);
            }
            var b: [4096]u8 = undefined;
            while (true) {
                const n = linux.read(0, &b, b.len);
                if (!u.ok(n) or n == 0) return 0;
                if (writePty(p, b[0..n]) != 0) return 1;
            }
        }
        check(p);
        return @intFromBool(p.fin);
    }
    if (f.has('d')) {
        if (args.len == 0) atExit();
        var st: u8 = 0;
        for (args) |x| if (findPty(x)) |p| endPty(p) else {
            st = warn(name, "no such pty command: {s}", .{x});
        };
        return st;
    }
    if (args.len > 0) {
        if (args.len == 1) return warn(name, "missing command", .{});
        if (findPty(args[0]) != null) return warn(name, "pty command name already used: {s}", .{args[0]});
        return newPty(a, name, args, f.has('e'), f.has('b'));
    }
    for (ptys.items) |p| {
        if (!p.nblock) {
            if (waiting(name, p.fd) orelse false) check(p);
        } else check(p);
        if (f.has('L')) u.outf("{s} {s}{s}{s} ", .{ name, if (p.echo) "-e " else "", if (p.nblock) "-b " else "", p.name }) else if (p.fin) u.outf("(finished) {s}: ", .{p.name}) else u.outf("({d}) {s}: ", .{ p.pid, p.name });
        for (p.args, 0..) |x, i| {
            if (i > 0) u.out(" ");
            u.out(C.quote(a, x));
        }
        u.out("\n");
    }
    return 0;
}

// ----- zsh/net/tcp
const Session = struct { fd: i32, kind: u8, local: inet.SockAddr, peer: ?inet.SockAddr };
var sessions = u.Vec(Session).init(u.alloc);

fn port(s: []const u8) u16 {
    if (std.fmt.parseInt(u16, s, 10)) |n| return n else |_| {}
    var it = std.mem.splitScalar(u8, S.readWhole("/etc/services") orelse "", '\n');
    while (it.next()) |l0| {
        var words = std.mem.tokenizeAny(u8, l0[0 .. std.mem.indexOfScalar(u8, l0, '#') orelse l0.len], " \t");
        const first = words.next() orelse continue;
        const where = words.next() orelse continue;
        if (!std.mem.endsWith(u8, where, "/tcp")) continue;
        var hit = same(first, s);
        while (words.next()) |x| hit = hit or same(x, s);
        if (hit) return std.fmt.parseInt(u16, where[0 .. where.len - 4], 10) catch 0;
    }
    return 0;
}
fn localOf(fd: i32) inet.SockAddr {
    var sa: inet.SockAddr = std.mem.zeroes(inet.SockAddr);
    var len: linux.socklen_t = @sizeOf(inet.SockAddr);
    _ = linux.getsockname(fd, sa.ptr(), &len);
    return sa;
}
fn target(name: []const u8, f: *const Flags) ?i32 {
    if (!f.has('d')) return 0;
    const n = number(f.arg);
    if (n != 0) return n;
    _ = warn(name, "{s} is an invalid argument to -d", .{f.arg});
    return null;
}
/// Take a connection from a listener.
fn accept(name: []const u8, lfd: i32, sa: ?*linux.sockaddr, len: ?*linux.socklen_t) ?i32 {
    while (true) {
        const rc = linux.accept4(lfd, sa, len, linux.SOCK.CLOEXEC);
        if (u.ok(rc)) return @intCast(rc);
        if (u.errno(rc) != .INTR) {
            _ = warn(name, "could not accept connection: {s}", .{S.lowerErr(u.errno(rc))});
            return null;
        }
        S.runTraps();
        if (S.flow != .none) return null;
    }
}
pub fn ztcp(a: Allocator, name: []const u8, args0: Args) u8 {
    const f = options(name, args0, "acd:flLtv", 'd') orelse return 1;
    const args = f.args;
    const want = target(name, &f) orelse return 1;
    const one: c_int = 1;
    if (f.has('c')) {
        if (args.len == 0) {
            for (sessions.items) |s| _ = linux.close(s.fd);
            sessions.items.len = 0;
            return 0;
        }
        const fd = number(args[0]);
        if (fd == 0) return warn(name, "{s} is an invalid argument to -c", .{args[0]});
        for (sessions.items, 0..) |s, i| if (s.fd == fd) {
            _ = linux.close(fd);
            drop(&sessions, i);
            return 0;
        };
        return warn(name, "fd {s} not found in tcp table", .{args[0]});
    }
    if (f.has('l')) {
        if (args.len == 0) return warn(name, "-l requires an argument", .{});
        const prt = port(args[0]);
        if (prt == 0) return warn(name, "bad service name or port number", .{});
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (!u.ok(rc)) return warn(name, "unable to allocate a TCP session slot", .{});
        var fd: i32 = @intCast(rc);
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.OOBINLINE, @ptrCast(&one), 4);
        const any = inet.Addr{};
        var sa = any.sock(prt);
        const bound = linux.bind(fd, sa.ptr(), any.sockLen());
        if (!u.ok(bound)) {
            _ = linux.close(fd);
            return warn(name, "could not bind to port {d}: {s}", .{ prt, S.lowerErr(u.errno(bound)) });
        }
        const heard = linux.listen(fd, 1);
        if (!u.ok(heard)) {
            _ = linux.close(fd);
            return warn(name, "could not listen on socket: {s}", .{S.lowerErr(u.errno(heard))});
        }
        fd = place(fd, want);
        if (fd < 0) return warn(name, "cannot duplicate fd", .{});
        sessions.push(.{ .fd = fd, .kind = 'L', .local = sa, .peer = null });
        reply(a, fd);
        if (f.has('v')) u.outf("{d} listener is on fd {d}\n", .{ prt, fd });
        return 0;
    }
    if (f.has('a')) {
        if (args.len == 0) return warn(name, "-a requires an argument", .{});
        const lfd = number(args[0]);
        if (lfd == 0) return warn(name, "invalid numerical argument", .{});
        const s = for (sessions.items) |s| {
            if (s.fd == lfd) break s;
        } else return warn(name, "fd {s} is not registered as a tcp connection", .{args[0]});
        if (s.kind != 'L') return warn(name, "tcp connection not a listener", .{});
        if (f.has('t')) if (!(waiting(name, lfd) orelse false)) return 1;
        var peer: inet.SockAddr = std.mem.zeroes(inet.SockAddr);
        var len: linux.socklen_t = @sizeOf(inet.SockAddr);
        var fd = accept(name, lfd, peer.ptr(), &len) orelse return 1;
        if (want > 0) fd = place(fd, want);
        if (fd < 0) return warn(name, "could not duplicate socket fd to {d}", .{want});
        sessions.push(.{ .fd = fd, .kind = 'I', .local = localOf(fd), .peer = peer });
        reply(a, fd);
        if (f.has('v')) u.outf("{d} is on fd {d}\n", .{ peer.port(), fd });
        return 0;
    }
    if (args.len == 0) {
        const none = inet.Addr{};
        for (sessions.items) |s| {
            const l = s.local.addr().text();
            const r = if (s.peer) |p| p.addr().text() else none.text();
            const rp = if (s.peer) |p| p.port() else 0;
            if (f.has('L')) u.outf("{d} {c} {s} {d} {s} {d}\n", .{ s.fd, s.kind, l, s.local.port(), r, rp }) else u.outf("{s}:{d} {s} {s}:{d} is on fd {d}\n", .{ l, s.local.port(), if (s.kind == 'L') "-<" else if (s.kind == 'I') "<-" else "->", r, rp, s.fd });
        }
        return 0;
    }
    const prt: u16 = if (args.len > 1) port(args[1]) else 23;
    const all = inet.resolveAll(args[0], .any);
    if (all.len == 0) return warn(name, "host resolution failure: {s}", .{args[0]});
    var err: linux.E = .SUCCESS;
    for (all) |addr| {
        const rc = linux.socket(addr.family(), linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (!u.ok(rc)) {
            err = u.errno(rc);
            continue;
        }
        var fd: i32 = @intCast(rc);
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.OOBINLINE, @ptrCast(&one), 4);
        var sa = addr.sock(prt);
        const got = linux.connect(fd, sa.ptr(), addr.sockLen());
        if (!u.ok(got)) {
            err = u.errno(got);
            _ = linux.close(fd);
            continue;
        }
        if (want > 0) fd = place(fd, want);
        if (fd < 0) return warn(name, "could not duplicate socket fd to {d}", .{want});
        sessions.push(.{ .fd = fd, .kind = 'O', .local = localOf(fd), .peer = sa });
        reply(a, fd);
        if (f.has('v')) u.outf("{s}:{d} is now on fd {d}\n", .{ args[0], prt, fd });
        return 0;
    }
    return warn(name, "connection failed: {s}", .{S.lowerErr(err)});
}

// ----- zsh/net/socket
fn unixAddr(path: []const u8) linux.sockaddr.un {
    var sa = linux.sockaddr.un{ .path = @splat(0) };
    const n = @min(path.len, sa.path.len - 1);
    @memcpy(sa.path[0..n], path[0..n]);
    return sa;
}
pub fn zsocket(a: Allocator, name: []const u8, args0: Args) u8 {
    const f = options(name, args0, "ad:ltv", 'd') orelse return 1;
    const args = f.args;
    const want = target(name, &f) orelse return 1;
    if (f.has('a')) {
        if (args.len == 0) return warn(name, "-a requires an argument", .{});
        const lfd = number(args[0]);
        if (lfd == 0) return warn(name, "invalid numerical argument", .{});
        if (f.has('t')) if (!(waiting(name, lfd) orelse false)) return 1;
        var fd = accept(name, lfd, null, null) orelse return 1;
        if (want > 0) fd = place(fd, want);
        if (fd < 0) return warn(name, "could not duplicate socket fd to {d}", .{want});
        reply(a, fd);
        if (f.has('v')) u.outf("new connection from  is on fd {d}\n", .{fd});
        return 0;
    }
    if (args.len == 0) return if (f.has('l')) warn(name, "-l requires an argument", .{}) else warn(name, "zsocket requires an argument", .{});
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (!u.ok(rc)) return warn(name, "socket creation failed: {s}", .{S.lowerErr(u.errno(rc))});
    var fd: i32 = @intCast(rc);
    var sa = unixAddr(args[0]);
    if (f.has('l')) {
        const bound = linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un));
        if (!u.ok(bound)) {
            _ = linux.close(fd);
            return warn(name, "could not bind to {s}: {s}", .{ args[0], S.lowerErr(u.errno(bound)) });
        }
        const heard = linux.listen(fd, 1);
        if (!u.ok(heard)) {
            _ = linux.close(fd);
            return warn(name, "could not listen on socket: {s}", .{S.lowerErr(u.errno(heard))});
        }
        fd = place(fd, want);
    } else {
        const got = linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un));
        if (!u.ok(got)) {
            _ = linux.close(fd);
            return warn(name, "connection failed: {s}", .{S.lowerErr(u.errno(got))});
        }
        if (want > 0) fd = place(fd, want);
    }
    if (fd < 0) return warn(name, "could not duplicate socket fd to {d}", .{want});
    reply(a, fd);
    if (f.has('v')) u.outf("{s} {s} fd {d}\n", .{ args[0], if (f.has('l')) "listener is on" else "is now on", fd });
    return 0;
}

// ----- zsh/pcre
const pcre = @import("pcre.zig");
var compiled: ?*pcre.Regex = null;
var last: struct { re: ?*pcre.Regex = null, text: []const u8 = "", fold: bool = false } = .{};

fn units(text: []const u8, at: usize) i64 {
    return @intCast(S.charCount(text[0..at]));
}
/// The parts of a match; unset groups at the end do not count.
fn parts(a: Allocator, text: []const u8, slots: []const usize) Args {
    var n = slots.len / 2;
    while (n > 0 and slots[2 * n - 2] == pcre.unset) n -= 1;
    var o = u.Vec([]const u8).init(a);
    for (0..n) |k| o.push(if (slots[2 * k] == pcre.unset or slots[2 * k + 1] == pcre.unset) "" else text[slots[2 * k]..slots[2 * k + 1]]);
    return o.items;
}
/// [[ text -pcre-match pattern ]]
pub fn perlMatch(a: Allocator, text: []const u8, pattern: []const u8) bool {
    const fold = Z.opt(.rematchpcre) and !Z.opt(.casematch);
    // a loop asks for the same one again and again
    if (last.re == null or last.fold != fold or !same(last.text, pattern)) {
        last = .{ .fold = fold, .text = S.own(pattern) };
        last.re = pcre.compile(last.text, .{ .insensitive = fold });
    }
    const re = last.re orelse {
        S.serr("failed to compile regexp /{s}/: {s}", .{ pattern, pcre.problem.text });
        return false;
    };
    const slots = re.exec(text, 0) orelse return false;
    const found = parts(a, text, slots);
    if (Z.opt(.bashrematch)) {
        S.setArrayVar("BASH_REMATCH", found);
        return true;
    }
    const base: i64 = @intFromBool(!Z.opt(.ksharrays));
    _ = S.setVar("MATCH", found[0]);
    _ = S.setVar("MBEGIN", S.fmtU(a, units(text, slots[0]) + base));
    _ = S.setVar("MEND", S.fmtU(a, units(text, slots[1]) + base - 1));
    if (found.len < 2) return true;
    var from = u.Vec([]const u8).init(a);
    var to = u.Vec([]const u8).init(a);
    for (1..found.len) |k| {
        const there = slots[2 * k] != pcre.unset;
        from.push(S.fmtU(a, if (there) units(text, slots[2 * k]) + base else base));
        to.push(S.fmtU(a, if (there) units(text, slots[2 * k + 1]) + base - 1 else base - 1));
    }
    S.setArrayVar("match", found[1..]);
    S.setArrayVar("mbegin", from.items);
    S.setArrayVar("mend", to.items);
    return true;
}
pub fn pcreCompile(_: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var o = pcre.Options{};
    var anchored = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        if (same(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |ch| switch (ch) {
            'a' => anchored = true,
            'i' => o.insensitive = true,
            'm' => o.multiline = true,
            'x' => o.extended = true,
            's' => o.dotall = true,
            else => return warn(name, "bad option: -{c}", .{ch}),
        };
    }
    if (args.len != 1) return warn(name, "{s}", .{if (args.len == 0) "not enough arguments" else "too many arguments"});
    // with -x the pattern can end in a comment
    const text = std.mem.concat(u.alloc, u8, &.{ if (anchored) "\\G(?:" else "", args[0], if (!anchored) "" else if (o.extended) "\n)" else ")" }) catch return 1;
    compiled = pcre.compile(text, o);
    if (compiled == null) return warn(name, "error in regex: {s}", .{pcre.problem.text});
    return 0;
}
pub fn pcreStudy(_: Allocator, name: []const u8, args: Args) u8 {
    if (args.len > 0) return warn(name, "too many arguments", .{});
    return if (compiled == null) warn(name, "no pattern has been compiled for study", .{}) else 0;
}
pub fn pcreMatch(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var whole: []const u8 = "MATCH";
    var list: []const u8 = "match";
    var from: usize = 0;
    var offsets = false;
    options: while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const w = args[0];
        args = args[1..];
        if (same(w, "--")) break;
        for (w[1..], 1..) |ch, k| switch (ch) {
            'b' => offsets = true,
            'a', 'v', 'n' => {
                var x = w[k + 1 ..];
                if (x.len == 0) {
                    if (args.len == 0) return warn(name, "argument expected: -{c}", .{ch});
                    x = args[0];
                    args = args[1..];
                }
                switch (ch) {
                    'a' => list = x,
                    'v' => whole = x,
                    else => from = std.fmt.parseInt(u31, x, 10) catch return warn(name, "integer expected: {s}", .{x}),
                }
                continue :options;
            },
            else => return warn(name, "bad option: -{c}", .{ch}),
        };
    }
    if (args.len != 1) return warn(name, "{s}", .{if (args.len == 0) "not enough arguments" else "too many arguments"});
    const re = compiled orelse return warn(name, "no pattern has been compiled", .{});
    const text = args[0];
    if (from > 0 and from >= text.len) return 1;
    const slots = re.exec(text, from) orelse return 1;
    const found = parts(a, text, slots);
    if (offsets) _ = S.setVar("ZPCRE_OP", std.fmt.allocPrint(a, "{d} {d}", .{ slots[0], slots[1] }) catch return 1);
    _ = S.setVar(whole, found[0]);
    S.setArrayVar(list, found[1..]);
    return 0;
}
