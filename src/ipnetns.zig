// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// ip netns, ip monitor, ip tuntap.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const nl = @import("netlink.zig");
const k = @import("ipcommon.zig");
const ip = @import("ip.zig");
const routes = @import("iproute.zig");
const proc = @import("proc.zig");
const same = u.same;
const Fail = k.Fail;
const Args = k.Args;
const AF = linux.AF;

const run_dir = "/var/run/netns";
const CLONE_NEWNS = 0x20000;
const CLONE_NEWNET = 0x40000000;
const MS = struct {
    const bind = 4096;
    const rec = 16384;
    const slave = 1 << 19;
    const shared = 1 << 20;
};

fn mount(src: []const u8, dst: []const u8, kind: ?[]const u8, flags: u32) linux.E {
    return u.errno(linux.mount(u.zstr(src), u.zstr(dst), if (kind) |x| u.zstr(x) else null, flags, 0));
}
/// The open namespace `name`: of /run/netns, or a path; null if there is none.
pub fn find(name: []const u8) Fail!?i32 {
    const path = if (std.mem.indexOfScalar(u8, name, '/') != null) name else k.print("{s}/{s}", .{ run_dir, name });
    const f = u.File.open(path, .{ .CLOEXEC = true }, 0) orelse return null;
    return f.fd;
}
pub fn enter(name: []const u8) Fail!void {
    const fd = try find(name) orelse return k.fail(255, "Cannot open network namespace \"{s}\": {s}", .{ name, u.strerr(.NOENT) });
    defer _ = linux.close(fd);
    const e = u.errno(linux.syscall2(.setns, @intCast(fd), CLONE_NEWNET));
    if (e != .SUCCESS) return k.fail(255, "setting the network namespace \"{s}\" failed: {s}", .{ name, u.strerr(e) });
    // /sys shows the devices of the namespace in which it was mounted
    if (!u.ok(linux.unshare(CLONE_NEWNS))) return k.fail(255, "unshare failed: {s}", .{u.strerr(.PERM)});
    _ = mount("", "/", "none", MS.slave | MS.rec);
    _ = linux.umount2("/sys", 2);
    _ = mount(name, "/sys", "sysfs", 0);
    // files of /etc/netns/NAME stand in for those of /etc
    const etc = k.print("/etc/netns/{s}", .{name});
    for (entries(etc)) |f| _ = mount(k.print("{s}/{s}", .{ etc, f }), k.print("/etc/{s}", .{f}), "none", MS.bind);
}
fn entries(path: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(u.alloc);
    var l = u.Vec(u.DirEnt).init(u.alloc);
    if (u.listDirRaw(path, &l)) for (l.items) |e| if (!same(e.name, ".") and !same(e.name, "..")) o.push(e.name);
    return o.items;
}
/// The name under which the namespace with this number is known.
pub fn nameOf(id: i32) ?[]const u8 {
    for (entries(run_dir)) |n| if (idOf(n) == id) return n;
    return null;
}
fn idOf(name: []const u8) ?i32 {
    const fd = (find(name) catch null) orelse return null;
    defer _ = linux.close(fd);
    var s = nl.Socket.open(0, 0) orelse return null;
    defer s.close();
    var r = nl.Request.init(90, 0, @as([4]u8, @splat(0)));
    r.int(i32, 3, fd);
    if (!s.send(&r)) return null;
    const m = s.receive() orelse return null;
    return if (m.kind == 88) m.attrs([4]u8).int(i32, 1) else null;
}
const usage = "Usage:\tip netns list\n\tip netns add NAME\n\tip netns attach NAME PID\n\tip [-all] netns delete [NAME]\n" ++
    "\tip netns identify [PID]\n\tip netns pids NAME\n\tip [-all] netns exec [NAME] cmd ...\n";

fn goodName(n: []const u8) bool {
    return n.len > 0 and n.len < 255 and std.mem.indexOfScalar(u8, n, '/') == null and !same(n, ".") and !same(n, "..");
}
pub fn netns(a: *Args) Fail!void {
    const w = a.next() orelse return list();
    const Do = enum { list, add, attach, delete, exec, identify, pids, help };
    switch (k.pick(Do, w, &.{ .{ "list", .list }, .{ "show", .list }, .{ "lst", .list }, .{ "help", .help }, .{ "add", .add }, .{ "delete", .delete }, .{ "exec", .exec }, .{ "identify", .identify }, .{ "pids", .pids }, .{ "attach", .attach } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip netns help\".", .{w})) {
        .list => return list(),
        .help => return ip.usage(usage),
        .add, .attach => {
            const attach = w.len > 1 and std.mem.startsWith(u8, "attach", w) and !std.mem.startsWith(u8, "add", w);
            const name = a.next() orelse return k.fail(1, "No netns name specified", .{});
            if (!goodName(name)) return k.fail(255, "Invalid netns name \"{s}\"", .{name});
            var pid: ?[]const u8 = null;
            if (attach) pid = a.next() orelse return k.fail(255, "No PID specified", .{});
            return create(name, pid);
        },
        .delete => {
            const names: []const []const u8 = if (k.everything) entries(run_dir) else &.{a.next() orelse return k.fail(255, "No netns name specified", .{})};
            for (names) |n| {
                if (!goodName(n)) return k.fail(255, "Invalid netns name \"{s}\"", .{n});
                const path = u.zstr(k.print("{s}/{s}", .{ run_dir, n }));
                _ = linux.umount2(path, 2);
                const e = u.errno(linux.unlink(path));
                if (e != .SUCCESS) return k.fail(1, "Cannot remove namespace file \"{s}\": {s}", .{ path, u.strerr(e) });
            }
        },
        .exec => {
            if (k.everything) {
                if (a.peek() == null) return k.fail(255, "No command specified", .{});
                for (entries(run_dir)) |n| {
                    u.outf("\nnetns: {s}\n", .{n});
                    u.flush();
                    const pid = linux.fork();
                    if (pid == 0) {
                        enter(n) catch linux.exit(1);
                        linux.exit(proc.exec("exec of", a.list[a.i..]));
                    }
                    if (u.ok(pid)) _ = proc.wait(pid);
                }
                return;
            }
            const name = a.next() orelse return k.fail(255, "No netns name specified", .{});
            if (a.peek() == null) return k.fail(255, "No command specified", .{});
            try enter(name);
            u.flush();
            const cmd = a.list[a.i..];
            _ = proc.exec("ip", cmd);
            k.status = 255;
            return error.Fail;
        },
        .identify, .pids => {
            const S = struct {
                fn same_(x: []const u8, y: []const u8) bool {
                    const p = u.stat(x, true) orelse return false;
                    const q = u.stat(y, true) orelse return false;
                    return p.ino == q.ino and p.dev == q.dev;
                }
            };
            if (w[0] == 'i') {
                const pid = a.next() orelse "self";
                if (k.parseNumber(u32, pid) == null and !same(pid, "self")) return k.fail(255, "Specified string '{s}' is not a pid", .{pid});
                for (entries(run_dir)) |n| if (S.same_(k.print("/proc/{s}/ns/net", .{pid}), k.print("{s}/{s}", .{ run_dir, n }))) return u.outf("{s}\n", .{n});
                u.out("\n");
                return;
            }
            const name = a.next() orelse return k.fail(255, "No netns name specified", .{});
            const path = k.print("{s}/{s}", .{ run_dir, name });
            if (u.stat(path, true) == null) return k.fail(255, "Cannot open network namespace: {s}", .{u.strerr(.NOENT)});
            for (entries("/proc")) |n| {
                if (!std.ascii.isDigit(n[0])) continue;
                if (S.same_(k.print("/proc/{s}/ns/net", .{n}), path)) u.outf("{s}\n", .{n});
            }
        },
    }
}
fn list() Fail!void {
    k.openAll();
    // the newest first, as the directory gives them
    for (entries(run_dir)) |n| {
        k.begin('{', null);
        k.str("name", "{s}", n);
        if (idOf(n)) |id| if (id >= 0) k.num("id", " (id: {d})", id);
        k.text("\n", .{});
        k.finish('}');
    }
    k.closeAll();
}
fn create(name: []const u8, pid: ?[]const u8) Fail!void {
    _ = linux.mkdir("/var/run/netns", 0o755);
    // mounts below the directory reach the other mount namespaces
    var tried = false;
    while (true) {
        const e = mount("", run_dir, "none", MS.shared | MS.rec);
        if (e == .SUCCESS) break;
        if (e != .INVAL or tried) return k.fail(255, "mount --make-shared {s} failed: {s}", .{ run_dir, u.strerr(e) });
        tried = true;
        const b = mount(run_dir, run_dir, "none", MS.bind | MS.rec);
        if (b != .SUCCESS) return k.fail(255, "mount --bind {s} {s} failed: {s}", .{ run_dir, run_dir, u.strerr(b) });
    }
    const path = u.zstr(k.print("{s}/{s}", .{ run_dir, name }));
    const fd = u.open(path, .{ .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0);
    if (!u.ok(fd)) return k.fail(1, "Cannot create namespace file \"{s}\": {s}", .{ path, u.strerr(u.errno(fd)) });
    _ = linux.close(@intCast(fd));
    var from: []const u8 = "/proc/self/ns/net";
    if (pid) |p| from = k.print("/proc/{s}/ns/net", .{p}) else {
        // a child makes the namespace, so that a batch stays where it is
        const e = u.errno(linux.unshare(CLONE_NEWNET));
        if (e != .SUCCESS) {
            _ = linux.unlink(path);
            return k.fail(1, "Failed to create a new network namespace \"{s}\": {s}", .{ name, u.strerr(e) });
        }
    }
    const e = mount(from, path, "none", MS.bind);
    if (e != .SUCCESS) {
        _ = linux.unlink(path);
        return k.fail(1, "Bind {s} -> {s} failed: {s}", .{ from, path, u.strerr(e) });
    }
}

// ---------------------------------------------------------------- monitor
const monitor_usage =
    \\Usage: ip monitor [ all | OBJECTS ] [ label ] [ dev DEVICE ]
    \\OBJECTS :=  address | link | neigh | route | rule
    \\
;
pub fn monitor(a: *Args) Fail!void {
    const Group = enum { link, address, route, neigh, rule, all, label, dev, help };
    var on: [5]bool = @splat(false);
    var label = false;
    var dev: ?u32 = null;
    while (a.next()) |w| switch (k.pick(Group, w, &.{ .{ "link", .link }, .{ "address", .address }, .{ "route", .route }, .{ "neigh", .neigh }, .{ "rule", .rule }, .{ "all", .all }, .{ "label", .label }, .{ "dev", .dev }, .{ "help", .help } }) orelse
        return k.fail(255, "Argument \"{s}\" is unknown, try \"ip monitor help\".", .{w})) {
        .all => {
            on = @splat(true);
            label = true;
        },
        .label => label = true,
        .dev => dev = try a.device(),
        .help => return ip.usage(monitor_usage),
        else => |g| on[@intFromEnum(g)] = true,
    };
    if (std.mem.allEqual(bool, &on, false)) on = @splat(true);
    var groups: u32 = 0;
    const four = k.family != AF.INET6;
    const six = k.family != AF.INET;
    if (on[0]) groups |= 1;
    if (on[3]) groups |= 4;
    if (on[1]) groups |= (if (four) @as(u32, 0x10) else 0) | if (six) @as(u32, 0x100) else 0;
    if (on[2]) groups |= (if (four) @as(u32, 0x40) else 0) | if (six) @as(u32, 0x400) else 0;
    if (on[4]) groups |= (if (four) @as(u32, 0x80) else 0) | if (six) @as(u32, 0x40000) else 0;
    var s = nl.Socket.open(0, groups) orelse return k.fail(1, "Cannot open netlink socket: {s}", .{u.strerr(.PERM)});
    k.watching = true;
    k.seen = .empty;
    if (nl.Socket.open(0, 0)) |q| {
        var links = q;
        defer links.close();
        var r = nl.Request.init(18, nl.F.dump, std.mem.zeroes(k.IfInfo));
        if (links.send(&r)) while (links.answer()) |m| if (m.kind == 16) if (m.attrs(k.IfInfo).str(3)) |n| k.remember(@bitCast(m.head(k.IfInfo).index), n);
    }
    while (s.receive()) |m| {
        const gone = m.kind % 4 == 1;
        const tag: []const u8 = switch (m.kind) {
            16, 17 => "LINK",
            20, 21 => "ADDR",
            24, 25 => "ROUTE",
            28, 29 => "NEIGH",
            32, 33 => "RULE",
            else => continue,
        };
        if (dev) |d| {
            const at: usize = if (m.kind < 30) 4 else continue;
            const i = if (m.kind / 4 == 6) m.attrs([12]u8).int(u32, 4) orelse continue else if (m.data.len >= 8) @as(u32, @bitCast(m.data[at..8].*)) else continue;
            if (i != d) continue;
        }
        if (m.kind == 16) if (m.attrs(k.IfInfo).str(3)) |n| k.remember(@bitCast(m.head(k.IfInfo).index), n);
        if (k.stamp != 0) when();
        if (label) u.outf("[{s}]", .{tag});
        switch (m.kind) {
            16, 17 => {
                if (gone) u.out("Deleted ");
                ip.showLink(&.{}, .{ .info = m.head(k.IfInfo), .at = m.attrs(k.IfInfo) });
            },
            20, 21 => {
                if (gone) u.out("Deleted ");
                const i: u32 = @bitCast(m.data[4..8].*);
                u.outf("{d}: {s}", .{ i, k.device(i) });
                ip.showAddr(m, true);
            },
            24, 25 => routes.show(m, &.{ .table = null, .one_table = false }, gone),
            28, 29 => routes.showNeighbour(m, false, gone),
            else => routes.showRule(m, gone),
        }
        u.flush();
    }
}
fn when() void {
    var now: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &now);
    const usec: u32 = @intCast(@divTrunc(now.nsec, 1000));
    var t: k.c.time_t = now.sec;
    const tm = k.c.localtime(&t);
    var b: [64]u8 = undefined;
    const n = k.c.strftime(&b, b.len, if (k.stamp == 2) "%Y-%m-%dT%H:%M:%S" else "%a %b %e %H:%M:%S %Y", tm);
    if (k.stamp == 2) u.outf("[{s}.{d:0>6}] ", .{ b[0..n], usec }) else u.outf("Timestamp: {s} {d} usec\n", .{ b[0..n], usec });
}

// ---------------------------------------------------------------- tuntap
const tuntap_usage =
    \\Usage: ip tuntap { add | del | show | list | lst | help } [ dev PHYS_DEV ]
    \\       [ mode { tun | tap } ] [ user USER ] [ group GROUP ]
    \\       [ one_queue ] [ pi ] [ vnet_hdr ] [ multi_queue ] [ name NAME ]
    \\
    \\Where: USER  := { STRING | NUMBER }
    \\       GROUP := { STRING | NUMBER }
    \\
;
const tun_flags = [_]struct { u32, []const u8 }{ .{ 0x2000, "one_queue" }, .{ 0x4000, "vnet_hdr" }, .{ 0x100, "multi_queue" }, .{ 0x800, "persist" } };
pub fn tuntap(a: *Args) Fail!void {
    const w = a.next() orelse return tunnels();
    const Do = enum { add, delete, show, help };
    const what = k.pick(Do, w, &.{ .{ "add", .add }, .{ "delete", .delete }, .{ "show", .show }, .{ "list", .show }, .{ "lst", .show }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip tuntap help\".", .{w});
    if (what == .show) return tunnels();
    if (what == .help) return ip.usage(tuntap_usage);
    var name: []const u8 = "";
    var flags: u16 = 0x1000; // IFF_NO_PI
    var mode: u16 = 0;
    var user: ?u32 = null;
    var group: ?u32 = null;
    while (a.next()) |x| {
        if (same(x, "mode")) {
            const m = try a.need();
            mode = if (same(m, "tun")) 1 else if (same(m, "tap")) 2 else return k.fail(255, "Unknown tunnel mode \"{s}\"", .{m});
        } else if (same(x, "user")) {
            const n = try a.need();
            user = k.parseNumber(u32, n) orelse u.findUser(n) orelse return k.fail(255, "invalid user \"{s}\"", .{n});
        } else if (same(x, "group")) {
            const n = try a.need();
            group = k.parseNumber(u32, n) orelse u.findGroup(n) orelse return k.fail(255, "invalid group \"{s}\"", .{n});
        } else if (same(x, "pi")) flags &= ~@as(u16, 0x1000) else if (same(x, "one_queue")) flags |= 0x2000 else if (same(x, "vnet_hdr")) flags |= 0x4000 else if (same(x, "multi_queue")) flags |= 0x100 else {
            const n = if (same(x, "dev") or same(x, "name")) try a.need() else x;
            if (name.len > 0) return k.garbage("name", n);
            if (n.len > 15 or n.len == 0) return k.fail(255, "Error: argument \"{s}\" is wrong: \"name\" not a valid ifname", .{n});
            name = n;
        }
    }
    if (mode == 0) return k.fail(1, "You failed to specify a tunnel mode", .{});
    const fd = u.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (!u.ok(fd)) return k.fail(1, "open: {s}", .{u.strerr(u.errno(fd))});
    var r = std.mem.zeroes(extern struct { name: [16]u8, flags: u16, pad: [22]u8 });
    @memcpy(r.name[0..name.len], name);
    r.flags = flags | mode | if (what == .add) @as(u16, 0x8000) else 0; // IFF_TUN_EXCL
    const S = struct {
        fn ctl(f: usize, req: u32, arg: usize) Fail!void {
            const e = u.errno(linux.ioctl(@intCast(f), req, arg));
            if (e != .SUCCESS) return k.fail(1, "ioctl({s}): {s}", .{ @as([]const u8, switch (req) {
                0x400454ca => "TUNSETIFF",
                0x400454cc => "TUNSETOWNER",
                0x400454ce => "TUNSETGROUP",
                else => "TUNSETPERSIST",
            }), u.strerr(e) });
        }
    };
    try S.ctl(fd, 0x400454ca, @intFromPtr(&r));
    if (user) |x| try S.ctl(fd, 0x400454cc, x);
    if (group) |x| try S.ctl(fd, 0x400454ce, x);
    try S.ctl(fd, 0x400454cb, @intFromBool(what == .add));
}
fn tunnels() Fail!void {
    var s = try ip.socket();
    defer s.close();
    k.openAll();
    for (try ip.listLinks(&s, AF.PACKET)) |m| {
        const name = m.attrs(k.IfInfo).str(3) orelse continue;
        const text = k.contents(k.print("/sys/class/net/{s}/tun_flags", .{name})) orelse continue;
        const flags = k.parseNumber(u32, std.mem.trim(u8, text, " \n")) orelse continue;
        k.begin('{', null);
        k.str("ifname", "{s}: ", name);
        k.begin('[', "flags");
        if (flags & 1 != 0) k.item("{s}", "tun");
        if (flags & 2 != 0) k.item("{s}", "tap");
        if (flags & 0x1000 == 0) k.item(" {s}", "pi");
        for (tun_flags) |f| if (flags & f[0] != 0) k.item(" {s}", f[1]);
        if (flags & 0x1000 == 0) k.item(" {s}", "filter"); // IFF_NOFILTER
        k.finish(']');
        inline for (.{ .{ "owner", "user" }, .{ "group", "group" } }) |p| {
            if (k.contents(k.print("/sys/class/net/{s}/{s}", .{ name, p[0] }))) |t| {
                const v = std.mem.trim(u8, t, " \n");
                if (!same(v, "-1")) if (k.parseNumber(u32, v)) |n| k.num(p[1], " " ++ p[1] ++ " {d}", n);
            }
        }
        k.text("\n", .{});
        k.finish('}');
    }
    k.closeAll();
}
