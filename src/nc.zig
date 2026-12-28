// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// nc - connect or listen with TCP, UDP or a unix socket (options of OpenBSD netcat)
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const inet = @import("inet.zig");
const linux = std.os.linux;

const usage =
    \\Usage: nc [options] host port
    \\       nc -l [options] [address] port
    \\       nc -U [-l] [options] path
    \\Copy standard input to a connection and what arrives to standard output.
    \\
    \\  -4, -6     IPv4 or IPv6 only
    \\  -l         wait for a connection
    \\  -k         with -l: wait for the next one afterwards
    \\  -p port    source port (with -l: port to listen on)
    \\  -s addr    source address
    \\  -u         UDP
    \\  -U         unix socket
    \\  -z         only see whether ports are open (port or first-last)
    \\  -w secs    give up after so many seconds without a connection or data
    \\  -q secs    stop so many seconds after the end of the input
    \\  -N         tell the other side when the input ends
    \\  -d         do not read standard input
    \\  -n         no name lookup
    \\  -v         say what happens
    \\
;
const Options = struct { family: inet.Family = .any, listen: bool = false, keep: bool = false, udp: bool = false, unix: bool = false, scan: bool = false, verbose: bool = false, quiet_in: bool = false, half_close: bool = false, numeric: bool = false, wait: i32 = -1, linger: i32 = -1, port: ?u16 = null, source: ?[]const u8 = null };
var o = Options{};

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    u.errf("nc: " ++ fmt ++ "\n", args);
    return 1;
}
pub fn run(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .key = '4' },              .{ .key = '6' },                 .{ .key = 'l' },              .{ .key = 'k' },
        .{ .key = 'u' },              .{ .key = 'U' },                 .{ .key = 'z' },              .{ .key = 'v' },
        .{ .key = 'd' },              .{ .key = 'N' },                 .{ .key = 'n' },              .{ .key = 'r' },
        .{ .key = 't' },              .{ .key = 'p', .arg = .req },    .{ .key = 's', .arg = .req }, .{ .key = 'w', .arg = .req },
        .{ .key = 'q', .arg = .req }, .{ .name = "help", .key = 'h' },
    };
    var p = g.Parser.init("nc", args, &opts);
    while (p.next() catch return 1) |it| switch (it.key) {
        '4' => o.family = .v4,
        '6' => o.family = .v6,
        'l' => o.listen = true,
        'k' => o.keep = true,
        'u' => o.udp = true,
        'U' => o.unix = true,
        'z' => o.scan = true,
        'v' => o.verbose = true,
        'd' => o.quiet_in = true,
        'N' => o.half_close = true,
        'n' => o.numeric = true,
        'p' => o.port = port(it.val.?) orelse return fail("port number invalid: {s}", .{it.val.?}),
        's' => o.source = it.val.?,
        'w' => o.wait = seconds(it.val.?) orelse return fail("timeout invalid: {s}", .{it.val.?}),
        'q' => o.linger = seconds(it.val.?) orelse -1,
        'h' => {
            u.out(usage);
            return 0;
        },
        else => {},
    };
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = linux.SIG.IGN };
    _ = linux.sigaction(.PIPE, &act, null);
    const rest = p.operands.items;
    if (o.unix) {
        if (rest.len != 1) return bad();
        return unixSocket(rest[0]);
    }
    if (o.listen) {
        const text = if (rest.len > 0 and o.port == null) rest[rest.len - 1] else null;
        const prt = if (text) |t| port(t) orelse return fail("port number invalid: {s}", .{t}) else o.port orelse return bad();
        const hosts = rest.len - @intFromBool(text != null);
        if (hosts > 1) return bad();
        return listen(if (hosts == 1) rest[0] else null, prt);
    }
    if (rest.len != 2) return bad();
    const ports = rest[1];
    var first: u16 = 0;
    var last: u16 = 0;
    if (std.mem.indexOfScalar(u8, ports, '-')) |dash| {
        first = port(ports[0..dash]) orelse return fail("port number invalid: {s}", .{ports});
        last = port(ports[dash + 1 ..]) orelse return fail("port number invalid: {s}", .{ports});
    } else {
        first = port(ports) orelse return fail("port number invalid: {s}", .{ports});
        last = first;
    }
    if (last < first) std.mem.swap(u16, &first, &last);
    const addrs = if (o.numeric) n: {
        const a = inet.parse(rest[0]) orelse return fail("{s}: not an address", .{rest[0]});
        break :n u.alloc.dupe(inet.Addr, &.{a}) catch return 1;
    } else inet.resolveAll(rest[0], o.family);
    if (addrs.len == 0) return fail("getaddrinfo for host \"{s}\" port {s}: Name or service not known", .{ rest[0], ports });
    var rc: u8 = 1;
    var prt: u32 = first;
    while (prt <= last) : (prt += 1) {
        const fd = dial(rest[0], addrs, @intCast(prt)) orelse continue;
        defer _ = linux.close(fd);
        if (o.scan) {
            if (!o.udp) rc = 0 else if (udpOpen(fd)) rc = 0 else continue;
            if (o.verbose) u.errf("Connection to {s} {d} port [{s}/*] succeeded!\n", .{ rest[0], prt, if (o.udp) "udp" else "tcp" });
            continue;
        }
        if (o.verbose) u.errf("Connection to {s} {d} port [{s}/*] succeeded!\n", .{ rest[0], prt, if (o.udp) "udp" else "tcp" });
        rc = copy(fd);
    }
    return rc;
}
fn bad() u8 {
    u.err(usage);
    return 1;
}
fn port(s: []const u8) ?u16 {
    const n = std.fmt.parseInt(u16, s, 10) catch {
        for ([_]struct { []const u8, u16 }{ .{ "http", 80 }, .{ "https", 443 }, .{ "ssh", 22 }, .{ "smtp", 25 }, .{ "domain", 53 }, .{ "ftp", 21 }, .{ "telnet", 23 } }) |x| if (u.same(x[0], s)) return x[1];
        return null;
    };
    return n;
}
fn seconds(s: []const u8) ?i32 {
    const v = u.toInt(s) orelse return null;
    return if (v < 0) -1 else @intCast(@min(v, 2_000_000) * 1000);
}
fn socket(family: u32, udp: bool) ?i32 {
    const rc = linux.socket(family, (if (udp) @as(u32, linux.SOCK.DGRAM) else linux.SOCK.STREAM) | linux.SOCK.CLOEXEC, 0);
    if (!u.ok(rc)) {
        _ = fail("socket: {s}", .{u.strerr(u.errno(rc))});
        return null;
    }
    const fd: i32 = @intCast(rc);
    var one: i32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), 4);
    return fd;
}
fn bindTo(fd: i32, a: inet.Addr, prt: u16) bool {
    var sa = a.sock(prt);
    const rc = linux.bind(fd, sa.ptr(), a.sockLen());
    if (!u.ok(rc)) _ = fail("bind failed: {s}", .{u.strerr(u.errno(rc))});
    return u.ok(rc);
}
fn wildcard(v6: bool) inet.Addr {
    return .{ .v6 = v6 };
}
fn dial(host: []const u8, addrs: []const inet.Addr, prt: u16) ?i32 {
    for (addrs) |a| {
        const fd = socket(a.family(), o.udp) orelse continue;
        if (o.source != null or o.port != null) {
            const from = if (o.source) |s| inet.parse(s) orelse {
                _ = fail("bad source address: {s}", .{s});
                return null;
            } else wildcard(a.v6);
            if (!bindTo(fd, from, o.port orelse 0)) {
                _ = linux.close(fd);
                return null;
            }
        }
        var sa = a.sock(prt);
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        _ = linux.fcntl(fd, linux.F.SETFL, flags | 0o4000);
        var e = u.errno(linux.connect(fd, sa.ptr(), a.sockLen()));
        if (e == .INPROGRESS) {
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
            var rc: usize = 0;
            while (true) {
                rc = linux.poll(&fds, 1, o.wait);
                if (u.errno(rc) != .INTR) break;
            }
            if (rc == 0) e = .TIMEDOUT else {
                var code: i32 = 0;
                var n: linux.socklen_t = 4;
                _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&code), &n);
                e = @enumFromInt(code);
            }
        }
        if (e == .SUCCESS) {
            _ = linux.fcntl(fd, linux.F.SETFL, flags);
            return fd;
        }
        _ = linux.close(fd);
        if (o.verbose or !o.scan) u.errf("nc: connect to {s} port {d} ({s}) failed: {s}\n", .{ host, prt, if (o.udp) "udp" else "tcp", u.strerr(e) });
    }
    return null;
}
/// UDP has no answer to a connect: send, and see if an ICMP error comes back.
fn udpOpen(fd: i32) bool {
    for (0..3) |_| {
        if (!u.ok(linux.write(fd, "X", 1))) return false;
        var ts = linux.timespec{ .sec = 0, .nsec = 300_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    return true;
}
fn listen(host: ?[]const u8, prt: u16) u8 {
    var a = wildcard(o.family != .v4);
    if (host) |h| a = inet.resolve(h, o.family) orelse return fail("{s}: Name or service not known", .{h});
    var fd = socketQuiet(a.family(), o.udp);
    if (fd == null and host == null and o.family == .any) {
        a = wildcard(false); // no IPv6 here
        fd = socketQuiet(a.family(), o.udp);
    }
    const s = fd orelse return fail("socket failed", .{});
    if (a.v6) {
        var only: i32 = @intFromBool(o.family == .v6);
        _ = linux.setsockopt(s, linux.IPPROTO.IPV6, 26, std.mem.asBytes(&only), 4); // IPV6_V6ONLY
    }
    if (!bindTo(s, a, prt)) return 1;
    if (o.udp) return serveUdp(s);
    if (!u.ok(linux.listen(s, 1))) return fail("listen failed", .{});
    if (o.verbose) u.errf("Listening on {s} {d}\n", .{ if (host) |h| h else "0.0.0.0", prt });
    return serve(s);
}
fn socketQuiet(family: u32, udp: bool) ?i32 {
    if (!u.ok(linux.socket(family, linux.SOCK.DGRAM, 0))) return null;
    return socket(family, udp);
}
fn serve(s: i32) u8 {
    while (true) {
        if (o.wait >= 0) {
            var fds = [_]linux.pollfd{.{ .fd = s, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&fds, 1, o.wait) == 0) return 1;
        }
        var from: inet.SockAddr = undefined;
        var n: linux.socklen_t = @sizeOf(inet.SockAddr);
        const rc = linux.accept4(s, from.ptr(), &n, linux.SOCK.CLOEXEC);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return fail("accept: {s}", .{u.strerr(u.errno(rc))});
        const fd: i32 = @intCast(rc);
        if (o.verbose and !o.unix) u.errf("Connection received on {s} {d}\n", .{ from.addr().text(), from.port() });
        const code = copy(fd);
        _ = linux.close(fd);
        if (!o.keep) return code;
    }
}
/// The first datagram says who the other side is.
fn serveUdp(s: i32) u8 {
    var buf: [65536]u8 = undefined;
    var from: inet.SockAddr = undefined;
    while (true) {
        var n: linux.socklen_t = @sizeOf(inet.SockAddr);
        const rc = linux.recvfrom(s, &buf, buf.len, 0, from.ptr(), &n);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return fail("recvfrom: {s}", .{u.strerr(u.errno(rc))});
        if (o.verbose) u.errf("Connection received on {s} {d}\n", .{ from.addr().text(), from.port() });
        u.out(buf[0..rc]);
        if (o.keep) continue;
        if (!u.ok(linux.connect(s, from.ptr(), n))) return fail("connect failed", .{});
        return copy(s);
    }
}
fn unixSocket(path: []const u8) u8 {
    var sa = std.mem.zeroes(linux.sockaddr.un);
    sa.family = linux.AF.UNIX;
    if (path.len >= sa.path.len) return fail("{s}: path too long", .{path});
    @memcpy(sa.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, (if (o.udp) @as(u32, linux.SOCK.DGRAM) else linux.SOCK.STREAM) | linux.SOCK.CLOEXEC, 0);
    if (!u.ok(rc)) return fail("socket: {s}", .{u.strerr(u.errno(rc))});
    const fd: i32 = @intCast(rc);
    if (o.listen) {
        const r = linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un));
        if (!u.ok(r)) return fail("{s}: {s}", .{ path, u.strerr(u.errno(r)) });
        defer _ = linux.unlink(u.zstr(path));
        if (o.udp) return serveUdp(fd);
        if (!u.ok(linux.listen(fd, 5))) return fail("listen failed", .{});
        return serve(fd);
    }
    const r = linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un));
    if (!u.ok(r)) return fail("{s}: {s}", .{ path, u.strerr(u.errno(r)) });
    return if (o.scan) 0 else copy(fd);
}
fn copy(fd: i32) u8 {
    var input_open = !o.quiet_in;
    var deadline: ?i64 = null;
    var buf: [16384]u8 = undefined;
    var fds = [_]linux.pollfd{ .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 } };
    while (true) {
        fds[1].fd = if (input_open) 0 else -1;
        var ms = o.wait;
        if (deadline) |d| {
            const left = @divTrunc(d - u.nowMonoNanos(), 1_000_000);
            if (left <= 0) return 0;
            ms = @intCast(left);
        }
        const rc = linux.poll(&fds, 2, ms);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return 1;
        if (rc == 0) return 0; // silent for too long
        if (fds[0].revents != 0) {
            const n = linux.read(fd, &buf, buf.len);
            if (u.errno(n) == .CONNREFUSED and o.udp) return 1;
            if (!u.ok(n) or n == 0 and !o.udp) return 0;
            u.out(buf[0..n]);
        }
        if (input_open and fds[1].revents != 0) {
            const n = linux.read(0, &buf, buf.len);
            if (!u.ok(n) or n == 0) {
                input_open = false;
                if (o.half_close) _ = linux.shutdown(fd, linux.SHUT.WR);
                if (o.linger >= 0) deadline = u.nowMonoNanos() + @as(i64, o.linger) * 1_000_000;
            } else if (!(u.File{ .fd = fd }).write(buf[0..n])) return 1;
        }
    }
}
