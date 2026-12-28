// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// ip - show and change interfaces, addresses, routes, neighbours, rules and
// network namespaces (iproute2). This file: options, `ip link`, `ip address`.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const nl = @import("netlink.zig");
const k = @import("ipcommon.zig");
const routes = @import("iproute.zig");
const spaces = @import("ipnetns.zig");
const kinds = @import("iplink.zig");
const same = u.same;
const Fail = k.Fail;
const Args = k.Args;
const IfInfo = k.IfInfo;
const AF = linux.AF;

const usage_text =
    \\Usage: ip [ OPTIONS ] OBJECT { COMMAND | help }
    \\       ip [ -force ] -batch filename
    \\where  OBJECT := { address | link | monitor | neighbour | netns | route | rule |
    \\                   tuntap }
    \\       OPTIONS := { -V[ersion] | -s[tatistics] | -d[etails] | -r[esolve] |
    \\                    -h[uman-readable] | -iec | -j[son] | -p[retty] |
    \\                    -f[amily] { inet | inet6 | link } | -4 | -6 | -0 |
    \\                    -br[ief] | -o[neline] | -t[imestamp] | -ts[hort] |
    \\                    -b[atch] [filename] | -n[etns] name | -N[umeric] |
    \\                    -a[ll] | -c[olor]}
    \\
;

pub fn usage(text: []const u8) Fail {
    u.err(text);
    k.status = 255;
    return error.Fail;
}

fn option(a: *Args, batch: *?[]const u8, force: *bool) Fail!bool {
    const full = a.peek() orelse return false;
    if (full.len < 2 or full[0] != '-') return false;
    a.i += 1;
    const o = if (full[1] == '-') full[2..] else full[1..];
    if (o.len == 0) return true;
    const E = enum { loops, family, v4, v6, link, human, iec, stats, details, resolve, oneline, stamp, version, force, batch, brief, json, pretty, netns, numeric, all, help, ignored };
    if (std.mem.startsWith(u8, o, "c") and (o.len == 1 or std.mem.startsWith(u8, "color", o[0 .. std.mem.indexOfScalar(u8, o, '=') orelse o.len]))) {
        const when = if (std.mem.indexOfScalar(u8, o, '=')) |i| o[i + 1 ..] else "always";
        if (same(when, "always")) k.color = true else if (same(when, "auto")) k.color = u.isTty(1) else if (same(when, "never")) k.color = false else return unknown(full);
        return true;
    }
    if (same(o, "ts") or same(o, "tshort")) {
        k.stamp = 2;
        return true;
    }
    if (o.len > 1 and std.mem.trimStart(u8, o, "s").len == 0) { // -ss
        k.stats += @intCast(o.len);
        return true;
    }
    const e = k.pick(E, o, &.{
        .{ "loops", .loops },
        .{ "family", .family },
        .{ "4", .v4 },
        .{ "6", .v6 },
        .{ "0", .link },
        .{ "human-readable", .human },
        .{ "iec", .iec },
        .{ "stats", .stats },
        .{ "statistics", .stats },
        .{ "details", .details },
        .{ "resolve", .resolve },
        .{ "oneline", .oneline },
        .{ "timestamp", .stamp },
        .{ "Version", .version },
        .{ "force", .force },
        .{ "batch", .batch },
        .{ "brief", .brief },
        .{ "json", .json },
        .{ "pretty", .pretty },
        .{ "rcvbuf", .loops },
        .{ "netns", .netns },
        .{ "Numeric", .numeric },
        .{ "all", .all },
        .{ "echo", .ignored },
        .{ "help", .help },
    }) orelse return unknown(full);
    switch (e) {
        .loops => _ = try a.need(),
        .ignored => {},
        .family => {
            const f = try a.need();
            k.family = if (same(f, "inet")) AF.INET else if (same(f, "inet6")) AF.INET6 else if (same(f, "link")) AF.PACKET else return k.fail(255, "Error: argument \"{s}\" is wrong: invalid protocol family", .{f});
        },
        .v4 => k.family = AF.INET,
        .v6 => k.family = AF.INET6,
        .link => k.family = AF.PACKET,
        .human => k.human = @max(k.human, 1000),
        .iec => k.human = 1024,
        .stats => k.stats += 1,
        .details => k.details = true,
        .resolve => k.resolve = true,
        .oneline => k.oneline = true,
        .stamp => k.stamp = 1,
        .force => force.* = true,
        .batch => batch.* = try a.need(),
        .brief => k.brief = true,
        .json => k.json = true,
        .pretty => k.pretty = true,
        .netns => try spaces.enter(try a.need()),
        .numeric => k.numeric = true,
        .all => k.everything = true,
        .version => {
            u.out("ip utility, iproute2-6.17.0 compatible (cmdbox)\n");
            k.status = 0;
            return error.Fail;
        },
        .help => return usage(usage_text),
    }
    return true;
}
fn unknown(o: []const u8) Fail {
    return k.fail(255, "Option \"{s}\" is unknown, try \"ip -help\".", .{o});
}

const Object = enum { address, link, route, rule, neigh, netns, monitor, tuntap, help };
fn dispatch(a: *Args) Fail!void {
    const o = a.next() orelse return usage(usage_text);
    // in the order in which the original looks for a beginning that fits
    const what = k.pick(Object, o, &.{
        .{ "address", .address },
        .{ "route", .route },
        .{ "rule", .rule },
        .{ "neighbor", .neigh },
        .{ "neighbour", .neigh },
        .{ "link", .link },
        .{ "tuntap", .tuntap },
        .{ "tap", .tuntap },
        .{ "monitor", .monitor },
        .{ "netns", .netns },
        .{ "help", .help },
    }) orelse return k.fail(1, "Object \"{s}\" is unknown, try \"ip help\".", .{o});
    return switch (what) {
        .address => address(a),
        .link => link(a),
        .route => routes.route(a),
        .rule => routes.rule(a),
        .neigh => routes.neighbour(a),
        .netns => spaces.netns(a),
        .monitor => spaces.monitor(a),
        .tuntap => spaces.tuntap(a),
        .help => usage(usage_text),
    };
}
fn oneCommand(list: []const []const u8) bool {
    var a = Args{ .list = list };
    k.status = 0;
    dispatch(&a) catch {};
    return k.status == 0;
}

pub fn run(args: []const []const u8) u8 {
    var a = Args{ .list = args };
    var batch: ?[]const u8 = null;
    var force = false;
    while (option(&a, &batch, &force) catch {
        u.flush();
        return k.status;
    }) {}
    if (k.json) {
        k.oneline = false;
        k.color = false;
    } else k.pretty = false;
    const file = batch orelse {
        _ = oneCommand(args[a.i..]);
        u.flush();
        return k.status;
    };
    // -batch: a command on every line
    var f = u.File{ .fd = 0 };
    if (!same(file, "-")) f = u.File.open(file, .{ .CLOEXEC = true }, 0) orelse {
        u.errf("Cannot open file \"{s}\" for reading: {s}\n", .{ file, u.strerr(if (u.stat(file, true) == null) .NOENT else .ACCES) });
        return 1;
    };
    var lines = u.Vec([]const u8).init(u.alloc);
    u.readAllLines(&f, &lines);
    var bad: u8 = 0;
    for (lines.items, 1..) |l, n| {
        const words = split(l);
        if (words.len == 0) continue;
        if (!oneCommand(words)) {
            u.flush();
            u.errf("Command failed {s}:{d}\n", .{ file, n });
            bad = 1;
            if (!force) break;
        }
    }
    u.flush();
    return bad;
}
fn split(l: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    while (true) {
        while (i < l.len and std.ascii.isWhitespace(l[i])) i += 1;
        if (i >= l.len or l[i] == '#') return o.items;
        if (l[i] == '"' or l[i] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, l, i + 1, l[i]) orelse l.len;
            o.push(l[i + 1 .. end]);
            i = @min(end + 1, l.len);
        } else {
            const from = i;
            while (i < l.len and !std.ascii.isWhitespace(l[i])) i += 1;
            o.push(l[from..i]);
        }
    }
}
pub fn socket() Fail!nl.Socket {
    return nl.Socket.open(0, 0) orelse k.fail(1, "Cannot open netlink socket: {s}", .{u.strerr(.PROTONOSUPPORT)});
}
pub fn change(r: *nl.Request) Fail!void {
    var s = try socket();
    defer s.close();
    u.flush();
    if (!s.change(r)) {
        k.status = 2;
        return error.Fail;
    }
}
pub fn dumped(s: *nl.Socket) Fail!void {
    if (s.problem == .SUCCESS) return;
    _ = s.good();
    u.err("Dump terminated\n");
    if (k.json) {
        k.openAll();
        k.closeAll();
    }
    k.status = 255;
    return error.Fail;
}

// ---------------------------------------------------------------- what to show
pub const Filter = struct {
    fam: u8 = 0,
    dev: ?u32 = null,
    dev_name: []const u8 = "",
    up: bool = false,
    down: bool = false,
    scope: ?u32 = null,
    to: ?k.Prefix = null,
    label: ?[]const u8 = null,
    master: ?u32 = null,
    no_master: bool = false,
    kind: ?[]const u8 = null,
    group: ?u32 = null,
    proto: ?u32 = null,
    flags: u32 = 0,
    mask: u32 = 0,
    links: bool = false, // ip link: no addresses
};
const flag_names = [_]struct { u32, []const u8 }{
    .{ 0x01, "secondary" },
    .{ 0x02, "nodad" },
    .{ 0x04, "optimistic" },
    .{ 0x08, "dadfailed" },
    .{ 0x10, "home" },
    .{ 0x20, "deprecated" },
    .{ 0x40, "tentative" },
    .{ 0x80, "permanent" },
    .{ 0x100, "mngtmpaddr" },
    .{ 0x200, "noprefixroute" },
    .{ 0x400, "autojoin" },
    .{ 0x800, "stable-privacy" },
};

fn filterFrom(a: *Args, links: bool) Fail!Filter {
    var f = Filter{ .links = links, .fam = if (links) AF.PACKET else k.family };
    var dev: ?[]const u8 = null;
    outer: while (a.next()) |w| {
        if (same(w, "up")) f.up = true else if (same(w, "down")) f.down = true else if (same(w, "to") and !links) {
            const p = try a.need();
            f.to = try k.needPrefix(p, f.fam);
            if (f.fam == 0) f.fam = f.to.?.fam;
        } else if (same(w, "scope") and !links) {
            const s = try a.need();
            if (!same(s, "all")) f.scope = k.numberOf(.scope, s) orelse return k.wrong(s, "invalid \"scope\"");
        } else if (same(w, "label") and !links) f.label = try a.need() else if (same(w, "group")) {
            const g = try a.need();
            f.group = k.numberOf(.group, g) orelse return k.wrong(g, "Invalid \"group\" value");
        } else if (same(w, "master") or same(w, "vrf")) {
            const m = try a.need();
            f.master = k.index(m) orelse return k.wrong(m, "Device does not exist");
        } else if (same(w, "nomaster")) f.no_master = true else if (same(w, "type")) f.kind = try a.need() else if (same(w, "novf")) {} else if (same(w, "proto") and !links) {
            const p = try a.need();
            f.proto = k.numberOf(.address_protocol, p) orelse return k.wrong(p, "\"proto\" value is invalid");
        } else {
            if (!links) {
                const no = w[0] == '-';
                const t = if (no) w[1..] else w;
                if (same(t, "dynamic") or same(t, "primary")) {
                    const bit: u32 = if (t[0] == 'd') 0x80 else 1;
                    f.mask |= bit;
                    if (no) f.flags |= bit else f.flags &= ~bit;
                    continue;
                }
                for (flag_names) |n| if (same(t, n[1]) or n[0] == 1 and same(t, "temporary")) {
                    f.mask |= n[0];
                    if (no) f.flags &= ~n[0] else f.flags |= n[0];
                    continue :outer;
                };
            }
            if (same(w, "help")) return usage(if (links) kinds.link_usage else address_usage);
            const name = if (same(w, "dev")) try a.need() else w;
            if (dev != null) return k.garbage("dev", name);
            dev = name;
        }
    }
    if (dev) |d| {
        f.dev_name = d;
        f.dev = k.index(d) orelse return k.fail(1, "Device \"{s}\" does not exist.", .{d});
    }
    return f;
}

// ---------------------------------------------------------------- showing links
const Link = struct { info: IfInfo, at: nl.Attrs };
pub fn listLinks(s: *nl.Socket, fam: u8) Fail![]nl.Message {
    var r = nl.Request.init(18, nl.F.dump, IfInfo{ .family = fam, .pad = 0, .type = 0, .index = 0, .flags = 0, .change = 0 });
    if (fam != AF.INET6) r.int(u32, 29, if (k.stats > 0) 1 else 9); // IFLA_EXT_MASK: with VFs, without their statistics
    return collect(s, &r, 16);
}
pub fn collect(s: *nl.Socket, r: *nl.Request, kind: u16) Fail![]nl.Message {
    var o = u.Vec(nl.Message).init(u.alloc);
    if (s.send(r)) while (s.answer()) |m| if (m.kind == kind) {
        o.push(.{ .kind = m.kind, .flags = m.flags, .data = u.alloc.dupe(u8, m.data) catch @panic("out of memory") });
    };
    try dumped(s);
    return o.items;
}
const AddrInfo = extern struct { family: u8, prefixlen: u8, flags: u8, scope: u8, index: u32 };

fn linkWanted(f: *const Filter, l: Link) bool {
    if (f.dev) |d| if (d != @as(u32, @bitCast(l.info.index))) return false;
    if (f.up and l.info.flags & 1 == 0) return false;
    if (f.down and l.info.flags & 1 != 0) return false;
    const m = l.at.int(u32, 10) orelse 0;
    if (f.master) |x| if (m != x) return false;
    if (f.no_master and m != 0) return false;
    if (f.group) |g| if ((l.at.int(u32, 27) orelse 0) != g) return false;
    if (f.kind) |t| {
        const info = l.at.sub(18) orelse return false;
        const slave = std.mem.endsWith(u8, t, "_slave");
        const have = info.str(if (slave) 4 else 1) orelse return false;
        return same(have, if (slave) t[0 .. t.len - 6] else t);
    }
    return true;
}
fn addrWanted(f: *const Filter, m: nl.Message) bool {
    const h = m.head(AddrInfo);
    const at = m.attrs(AddrInfo);
    if (f.fam != 0 and h.family != f.fam) return false;
    if (h.family != AF.INET and h.family != AF.INET6) return false;
    if (f.scope) |s| if (h.scope != s) return false;
    if (f.proto) |p| if ((at.int(u8, 11) orelse 0) != p) return false;
    if ((addrFlags(h, at) ^ f.flags) & f.mask != 0) return false;
    if (f.label) |l| if (!k.glob(l, at.str(3) orelse k.device(h.index))) return false;
    if (f.to) |p| {
        if (p.any) return true;
        const local = at.get(2) orelse at.get(1) orelse return false;
        if (h.family != p.fam) return false;
        if (!p.covers(local, p.len)) return false;
    }
    return true;
}
fn addrFlags(h: AddrInfo, at: nl.Attrs) u32 {
    return at.int(u32, 8) orelse h.flags;
}

/// ip address show and ip link show
fn show(f: *Filter) Fail!void {
    var s = try socket();
    defer s.close();
    const links = try listLinks(&s, if (f.links or f.fam == AF.PACKET) AF.PACKET else f.fam);
    var addrs: []nl.Message = &.{};
    if (!f.links and f.fam != AF.PACKET) {
        var r = nl.Request.init(22, nl.F.dump, AddrInfo{ .family = f.fam, .prefixlen = 0, .flags = 0, .scope = 0, .index = 0 });
        addrs = try collect(&s, &r, 20);
    }
    const picky = f.fam == AF.INET or f.fam == AF.INET6 or f.scope != null or f.to != null or f.label != null or f.proto != null or f.mask != 0;
    k.openAll();
    for (links) |m| {
        const l = Link{ .info = m.head(IfInfo), .at = m.attrs(IfInfo) };
        if (!linkWanted(f, l)) continue;
        const i: u32 = @bitCast(l.info.index);
        var mine: usize = 0;
        var bare = f.fam == 0; // no address at all
        for (addrs) |x| if (x.head(AddrInfo).index == i) {
            bare = false;
            if (addrWanted(f, x)) mine += 1;
        };
        if (!f.links and f.fam != AF.PACKET and mine == 0 and !bare and picky) continue;
        k.begin('{', null);
        const only = (k.oneline and !k.brief and !f.links and f.fam != AF.PACKET) or f.label != null;
        if (!only or k.json) showLink(f, l);
        if (!f.links) {
            k.begin('[', "addr_info");
            for (addrs) |x| if (x.head(AddrInfo).index == i and addrWanted(f, x)) {
                k.begin('{', null);
                if (only and k.oneline and !k.json) u.outf("{d}: {s}", .{ i, l.at.str(3) orelse "" });
                showAddr(x, !k.brief);
                k.finish('}');
            };
            k.finish(']');
        }
        if (k.brief) {
            if (!f.links) k.text("\n", .{});
        } else if (!f.links and k.stats > 0 and !only) showStats(l.at);
        k.finish('}');
    }
    k.closeAll();
}

const flag_bits = [_]struct { u32, []const u8 }{
    .{ 0x8, "LOOPBACK" },
    .{ 0x2, "BROADCAST" },
    .{ 0x10, "POINTOPOINT" },
    .{ 0x1000, "MULTICAST" },
    .{ 0x80, "NOARP" },
    .{ 0x200, "ALLMULTI" },
    .{ 0x100, "PROMISC" },
    .{ 0x400, "MASTER" },
    .{ 0x800, "SLAVE" },
    .{ 0x4, "DEBUG" },
    .{ 0x8000, "DYNAMIC" },
    .{ 0x4000, "AUTOMEDIA" },
    .{ 0x2000, "PORTSEL" },
    .{ 0x20, "NOTRAILERS" },
    .{ 0x1, "UP" },
    .{ 0x10000, "LOWER_UP" },
    .{ 0x20000, "DORMANT" },
    .{ 0x40000, "ECHO" },
};
fn showFlags(flags_in: u32, lower_down: bool) void {
    var flags = flags_in;
    k.begin('[', "flags");
    k.text("<", .{});
    var first = true;
    const S = struct {
        fn one(n: []const u8, f: *bool) void {
            if (!f.*) k.text(",", .{});
            f.* = false;
            k.item("{s}", n);
        }
    };
    if (flags & 1 != 0 and flags & 0x40 == 0) S.one("NO-CARRIER", &first);
    flags &= ~@as(u32, 0x40);
    for (flag_bits) |b| if (flags & b[0] != 0) {
        flags &= ~b[0];
        S.one(b[1], &first);
    };
    if (flags != 0) S.one(k.print("{x}", .{flags}), &first);
    if (lower_down) S.one("M-DOWN", &first);
    k.text("> ", .{});
    k.finish(']');
}
fn hardware(t: u16) []const u8 {
    return switch (t) {
        1 => "ether",
        24 => "ieee1394",
        32 => "infiniband",
        280 => "can",
        512 => "ppp",
        519 => "rawip",
        768 => "ipip",
        769 => "tunnel6",
        772 => "loopback",
        776 => "sit",
        778 => "gre",
        801 => "ieee802.11",
        803 => "ieee802.11/radiotap",
        804 => "ieee802.15.4",
        823 => "gre6",
        824 => "netlink",
        825 => "6lowpan",
        0xfffe => "none",
        0xffff => "void",
        else => k.print("[{d}]", .{t}),
    };
}
const states = [_][]const u8{ "UNKNOWN", "NOTPRESENT", "DOWN", "LOWERLAYERDOWN", "TESTING", "DORMANT", "UP" };

pub fn showLink(f: *const Filter, l: Link) void {
    const at = l.at;
    const flags = l.info.flags;
    const name = at.str(3) orelse k.print("if{d}", .{l.info.index});
    var under: ?[]const u8 = null; // the device below
    var lower_down = false;
    var foreign: ?u32 = null;
    if (at.int(u32, 5)) |i| {
        if (i == 0) under = "NONE" else if (at.get(37) != null) {
            under = k.print("if{d}", .{i});
            foreign = i;
        } else {
            under = k.device(i);
            lower_down = !deviceUp(i);
        }
    }
    if (!k.brief) k.num("ifindex", "{d}: ", l.info.index);
    if (k.json) {
        if (foreign) |i| k.num("link_index", "", i) else if (under) |n| {
            if (same(n, "NONE")) k.nothing("link", "") else k.str("link", "{s}", n);
        }
        k.str("ifname", "{s}", name);
    } else {
        const whole = if (under) |n| k.print("{s}@{s}", .{ name, n }) else name;
        if (k.brief) k.paint(.name, "", "{s}", k.print("{s:<17}", .{whole})) else k.paint(.name, "", "{s}: ", whole);
    }
    const state = at.int(u8, 16) orelse 0;
    const state_name = if (state < states.len) states[state] else k.print("{x:0>2}", .{state});
    const state_color: k.Color = if (state == 6) .up else if (state == 2) .down else .none;
    if (k.brief) {
        k.paint(state_color, "operstate", "{s:<15}", state_name);
        if (f.links or f.fam == AF.PACKET) {
            if (at.get(1)) |a| k.paint(.mac, "address", "{s} ", k.hexText(a));
            showFlags(flags, lower_down);
            if (f.links) k.text("\n", .{});
        }
        return;
    }
    showFlags(flags, lower_down);
    if (at.int(u32, 4)) |m| k.num("mtu", "mtu {d} ", m);
    if (at.sub(43)) |x| if ((x.int(u8, 2) orelse 0) != 0) {
        if (x.int(u32, 4)) |id| k.text("xdp/id:{d} ", .{id}) else k.text("xdp ", .{});
    };
    if (at.str(6)) |q| k.str("qdisc", "qdisc {s} ", q);
    if (at.int(u32, 10)) |m| k.str("master", "master {s} ", k.device(m));
    if (at.get(16) != null) {
        k.text("state ", .{});
        k.paint(state_color, "operstate", "{s} ", state_name);
    }
    if (f.links) if (at.int(u8, 17)) |m| k.str("linkmode", "mode {s} ", switch (m) {
        0 => "DEFAULT",
        1 => "DORMANT",
        else => k.print("{d}", .{m}),
    });
    if (at.int(u32, 27)) |g| k.str("group", "group {s} ", k.nameOf(.group, g));
    const queue = at.int(u32, 13) orelse ask(@bitCast(l.info.index), 0x8942) orelse 0;
    if (queue != 0 and !k.watching) k.num("txqlen", "qlen {d}", queue);
    if (f.fam == 0 or f.fam == AF.PACKET or k.details) {
        k.nextLine();
        k.str("link_type", "    link/{s} ", hardware(l.info.type));
        const four = l.info.type == 768 or l.info.type == 776 or l.info.type == 778;
        if (at.get(1)) |a| k.paint(.mac, "address", "{s}", if (four and a.len == 4) k.addrText(AF.INET, a) else k.hexText(a));
        if (at.get(2)) |b| {
            const point = flags & 0x10 != 0;
            k.text("{s}", .{@as([]const u8, if (point) " peer " else " brd ")});
            if (point) k.word("link_pointtopoint", "");
            k.paint(.mac, "broadcast", "{s}", if (four and b.len == 4) k.addrText(AF.INET, b) else k.hexText(b));
        }
        if (at.int(i32, 37)) |id| {
            if (id < 0) k.text(" link-netnsid unknown", .{}) else if (if (k.json) null else spaces.nameOf(id)) |n| k.text(" link-netns {s}", .{n}) else k.num("link_netnsid", " link-netnsid {d}", id);
        }
        if (at.get(54)) |p| if (!std.mem.eql(u8, p, at.get(1) orelse "")) k.str("permaddr", " permaddr {s}", k.hexText(p));
        if (k.details) kinds.details(at);
    }
    if (f.links or k.details) if (at.str(20)) |t| {
        k.nextLine();
        k.str("ifalias", "    alias {s}", t);
    };
    if (at.sub(52)) |list| {
        var it = list;
        k.begin('[', "altnames");
        while (it.next()) |n| if (n.kind == 53) {
            k.nextLine();
            k.item("    altname {s}", std.mem.sliceTo(n.data, 0));
        };
        k.finish(']');
    }
    if (f.links and k.stats > 0) {
        k.nextLine();
        showStats(at);
        return;
    }
    k.text("\n", .{});
}
fn deviceUp(i: u32) bool {
    return (ask(i, 0x8913) orelse 1) & 1 != 0; // SIOCGIFFLAGS
}
fn ask(i: u32, what: u32) ?u32 {
    const n = k.deviceName(i) orelse return null;
    const fd = linux.socket(AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (!u.ok(fd)) return null;
    defer _ = linux.close(@intCast(fd));
    var r = std.mem.zeroes(extern struct { name: [16]u8, low: u16, pad: [22]u8 });
    @memcpy(r.name[0..n.len], n);
    if (!u.ok(linux.ioctl(@intCast(fd), what, @intFromPtr(&r)))) return null;
    return r.low;
}

// ---------------------------------------------------------------- statistics
/// The counters of struct rtnl_link_stats64, in their order.
const Counters = extern struct { rx_packets: u64, tx_packets: u64, rx_bytes: u64, tx_bytes: u64, rx_errors: u64, tx_errors: u64, rx_dropped: u64, tx_dropped: u64, multicast: u64, collisions: u64, rx_length: u64, rx_over: u64, rx_crc: u64, rx_frame: u64, rx_fifo: u64, rx_missed: u64, tx_aborted: u64, tx_carrier: u64, tx_fifo: u64, tx_heartbeat: u64, tx_window: u64, rx_compressed: u64, tx_compressed: u64, rx_nohandler: u64 };
fn amount(n: u64) []const u8 {
    if (k.human == 0 or n < k.human) return k.print("{d}", .{n});
    var power: f64 = @floatFromInt(k.human);
    var i: usize = 0;
    const v: f64 = @floatFromInt(n);
    while (i < 3 and v >= power * @as(f64, @floatFromInt(k.human))) : (i += 1) power *= @floatFromInt(k.human);
    const x = v / power;
    const tail: []const u8 = if (k.human == 1024) "i" else "";
    // three digits, as %.3g
    const t = if (x >= 99.95) k.print("{d:.0}", .{x}) else if (x >= 9.995) k.print("{d:.1}", .{x}) else k.print("{d:.2}", .{x});
    const short = if (std.mem.indexOfScalar(u8, t, '.') != null) std.mem.trimEnd(u8, std.mem.trimEnd(u8, t, "0"), ".") else t;
    return k.print("{s}{c}{s}", .{ short, "KMGT"[i], tail });
}
fn showStats(at: nl.Attrs) void {
    const d = at.get(23) orelse return;
    var s = std.mem.zeroes(Counters);
    const n = @min(d.len, @sizeOf(Counters));
    @memcpy(std.mem.asBytes(&s)[0..n], d[0..n]);
    const more = k.stats > 1;
    if (k.json) {
        const Pair = struct { []const u8, u64 };
        k.begin('{', "stats64");
        k.begin('{', "rx");
        for ([_]Pair{ .{ "bytes", s.rx_bytes }, .{ "packets", s.rx_packets }, .{ "errors", s.rx_errors }, .{ "dropped", s.rx_dropped }, .{ "over_errors", s.rx_over }, .{ "multicast", s.multicast } }) |p| k.num(p[0], "", p[1]);
        if (s.rx_compressed != 0) k.num("compressed", "", s.rx_compressed);
        if (more) {
            for ([_]Pair{ .{ "length_errors", s.rx_length }, .{ "crc_errors", s.rx_crc }, .{ "frame_errors", s.rx_frame }, .{ "fifo_errors", s.rx_fifo }, .{ "missed_errors", s.rx_missed } }) |p| k.num(p[0], "", p[1]);
            if (s.rx_nohandler != 0) k.num("nohandler", "", s.rx_nohandler);
        }
        k.finish('}');
        k.begin('{', "tx");
        for ([_]Pair{ .{ "bytes", s.tx_bytes }, .{ "packets", s.tx_packets }, .{ "errors", s.tx_errors }, .{ "dropped", s.tx_dropped }, .{ "carrier_errors", s.tx_carrier }, .{ "collisions", s.collisions } }) |p| k.num(p[0], "", p[1]);
        if (s.tx_compressed != 0) k.num("compressed", "", s.tx_compressed);
        if (more) {
            for ([_]Pair{ .{ "aborted_errors", s.tx_aborted }, .{ "fifo_errors", s.tx_fifo }, .{ "window_errors", s.tx_window }, .{ "heartbeat_errors", s.tx_heartbeat } }) |p| k.num(p[0], "", p[1]);
            if (at.int(u32, 35)) |x| k.num("carrier_changes", "", x);
        }
        k.finish('}');
        k.finish('}');
        return;
    }
    var w = [7]usize{ 10, 7, 6, 7, 7, 7, 10 };
    const changes = at.int(u32, 35) orelse 0;
    const rx = [_]u64{ s.rx_bytes, s.rx_packets, s.rx_errors, s.rx_dropped, s.rx_missed, s.multicast, s.rx_compressed };
    const rx2 = [_]u64{ 0, s.rx_length, s.rx_crc, s.rx_frame, s.rx_fifo, s.rx_over, s.rx_nohandler };
    const tx = [_]u64{ s.tx_bytes, s.tx_packets, s.tx_errors, s.tx_dropped, s.tx_carrier, s.collisions, s.tx_compressed };
    const tx2 = [_]u64{ 0, s.tx_aborted, s.tx_fifo, s.tx_window, s.tx_heartbeat, changes, 0 };
    for (&w, 0..) |*x, i| {
        x.* = @max(x.*, amount(rx[i]).len, amount(tx[i]).len);
        if (more) x.* = @max(x.*, amount(rx2[i]).len, amount(tx2[i]).len);
    }
    const S = struct {
        fn head(title: []const u8, names: []const []const u8, wide: *const [7]usize) void {
            u.out(title);
            for (names, wide, 0..) |x, m, i| {
                if (i > 0) u.out(" ");
                if (x.len < m) for (0..m - x.len) |_| u.out(" ");
                u.out(x);
            }
        }
        fn row(list: []const u64, wide: []const usize) void {
            for (list, wide) |x, m| {
                const t = amount(x);
                if (t.len < m) for (0..m - t.len) |_| u.out(" ");
                u.out(t);
                u.out(" ");
            }
        }
    };
    var first = w;
    first[0] -= 4;
    S.head("    RX: ", &.{ "bytes", "packets", "errors", "dropped", "missed", "mcast", if (s.rx_compressed != 0) "compressed" else "" }, &first);
    k.nextLine();
    u.out("    ");
    S.row(rx[0..if (s.rx_compressed != 0) 7 else 6], w[0..if (s.rx_compressed != 0) 7 else 6]);
    if (more) {
        k.nextLine();
        u.out("    RX errors:");
        for (0..w[0] - 10) |_| u.out(" ");
        for ([_][]const u8{ "length", "crc", "frame", "fifo", "overrun" }, w[1..6]) |x, m| {
            for (0..m + 1 - x.len) |_| u.out(" ");
            u.out(x);
        }
        if (s.rx_nohandler != 0) u.outf(" {s:>10}", .{"nohandler"});
        k.nextLine();
        for (0..w[0] + 5) |_| u.out(" ");
        S.row(rx2[1..if (s.rx_nohandler != 0) 7 else 6], w[1..if (s.rx_nohandler != 0) 7 else 6]);
    }
    k.nextLine();
    S.head("    TX: ", &.{ "bytes", "packets", "errors", "dropped", "carrier", "collsns", if (s.tx_compressed != 0) "compressed" else "" }, &first);
    k.nextLine();
    u.out("    ");
    S.row(tx[0..if (s.tx_compressed != 0) 7 else 6], w[0..if (s.tx_compressed != 0) 7 else 6]);
    if (more) {
        k.nextLine();
        u.out("    TX errors:");
        for (0..w[0] - 10) |_| u.out(" ");
        for ([_][]const u8{ "aborted", "fifo", "window", "heartbt", "transns" }, w[1..6]) |x, m| {
            for (0..m + 1 - x.len) |_| u.out(" ");
            u.out(x);
        }
        k.nextLine();
        for (0..w[0] + 5) |_| u.out(" ");
        S.row(tx2[1..6], w[1..6]);
    }
    u.out("\n");
}
// ---------------------------------------------------------------- showing an address
fn lifetime(v: u32) []const u8 {
    return if (v == 0xffffffff) "forever" else k.print("{d}sec", .{v});
}
pub fn showAddr(m: nl.Message, full: bool) void {
    const h = m.head(AddrInfo);
    const at = m.attrs(AddrInfo);
    const col = k.colorOf(h.family);
    const local = at.get(2) orelse at.get(1);
    const peer = at.get(1) orelse local;
    if (full) k.str("family", "    {s} ", k.familyWord(h.family, "???"));
    if (local) |l| {
        k.paint(col, "local", "{s}", k.hostText(h.family, l));
        if (!std.mem.eql(u8, l, peer.?)) {
            k.text(" peer ", .{});
            k.paint(col, "address", "{s}", k.hostText(h.family, peer.?));
        }
        k.num("prefixlen", "/{d} ", h.prefixlen);
        if (at.int(u32, 9)) |x| k.num("metric", "metric {d} ", x);
    }
    if (!full) return;
    if (at.get(4)) |b| {
        k.text("brd ", .{});
        k.paint(col, "broadcast", "{s} ", k.hostText(h.family, b));
    }
    if (at.get(5)) |b| {
        k.text("any ", .{});
        k.paint(col, "anycast", "{s} ", k.hostText(h.family, b));
    }
    k.str("scope", "scope {s} ", k.nameOf(.scope, h.scope));
    var flags = addrFlags(h, at);
    for (flag_names) |n| {
        if (n[0] == 0x80) {
            if (flags & 0x80 == 0) k.word("dynamic", "dynamic ");
        } else if (flags & n[0] != 0) {
            const name = if (n[0] == 1 and h.family == AF.INET6) "temporary" else n[1];
            k.word(name, k.print("{s} ", .{name}));
        }
        flags &= ~n[0];
    }
    if (flags != 0) k.str("ifa_flags", "flags {s} ", k.print("{x:0>2}", .{flags}));
    if (at.int(u8, 11)) |p| k.str("protocol", "proto {s} ", k.nameOf(.address_protocol, p));
    if (at.str(3)) |l| k.str("label", "{s}", l);
    if (at.get(6)) |c| if (c.len >= 8) {
        const preferred: u32 = @bitCast(c[0..4].*);
        const valid: u32 = @bitCast(c[4..8].*);
        k.nextLine();
        if (k.json) {
            k.num("valid_life_time", "", valid);
            k.num("preferred_life_time", "", preferred);
        } else u.outf("       valid_lft {s} preferred_lft {s}", .{ lifetime(valid), if (preferred == 0) "0sec" else lifetime(preferred) });
    };
    k.text("\n", .{});
}

// ---------------------------------------------------------------- ip address
const address_usage =
    \\Usage: ip address {add|change|replace} IFADDR dev IFNAME [ LIFETIME ]
    \\                                                      [ CONFFLAG-LIST ]
    \\       ip address del IFADDR dev IFNAME [mngtmpaddr]
    \\       ip address flush [ dev IFNAME ] [ scope SCOPE-ID ] [ to PREFIX ]
    \\                            [ FLAG-LIST ] [ label LABEL ] [ { up | down } ]
    \\       ip address [ show [ dev IFNAME ] [ scope SCOPE-ID ] [ master DEVICE ]
    \\                         [ nomaster ]
    \\                         [ type TYPE ] [ to PREFIX ] [ FLAG-LIST ]
    \\                         [ label LABEL ] [ { up | down } ] [ vrf NAME ]
    \\                         [ proto ADDRPROTO ] ]
    \\IFADDR := PREFIX | ADDR peer PREFIX
    \\          [ broadcast ADDR ] [ anycast ADDR ]
    \\          [ label IFNAME ] [ scope SCOPE-ID ] [ metric METRIC ]
    \\          [ proto ADDRPROTO ]
    \\SCOPE-ID := [ host | link | global | NUMBER ]
    \\FLAG-LIST := [ FLAG-LIST ] FLAG
    \\FLAG  := [ permanent | dynamic | secondary | primary |
    \\           [-]tentative | [-]deprecated | [-]dadfailed | temporary |
    \\           CONFFLAG-LIST ]
    \\CONFFLAG-LIST := [ CONFFLAG-LIST ] CONFFLAG
    \\CONFFLAG  := [ home | nodad | mngtmpaddr | noprefixroute | autojoin ]
    \\LIFETIME := [ valid_lft LFT ] [ preferred_lft LFT ]
    \\LFT := forever | SECONDS
    \\ADDRPROTO := [ NAME | NUMBER ]
    \\
;
fn address(a: *Args) Fail!void {
    const Do = enum { add, change, replace, delete, show, flush, help };
    const w = a.next() orelse {
        var f = Filter{ .fam = k.family };
        return show(&f);
    };
    switch (k.pick(Do, w, &.{ .{ "add", .add }, .{ "change", .change }, .{ "chg", .change }, .{ "replace", .replace }, .{ "delete", .delete }, .{ "show", .show }, .{ "lst", .show }, .{ "list", .show }, .{ "flush", .flush }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip address help\".", .{w})) {
        .add => try editAddr(a, 20, nl.F.create | nl.F.excl),
        .change => try editAddr(a, 20, nl.F.replace),
        .replace => try editAddr(a, 20, nl.F.create | nl.F.replace),
        .delete => try editAddr(a, 21, 0),
        .show => {
            var f = try filterFrom(a, false);
            try show(&f);
        },
        .flush => try flushAddrs(a),
        .help => return usage(address_usage),
    }
}
fn seconds(a: *Args, comptime what: []const u8) Fail!u32 {
    const s = try a.need();
    if (same(s, "forever")) return 0xffffffff;
    return k.parseNumber(u32, s) orelse k.wrong(s, what ++ " value");
}
fn editAddr(a: *Args, kind: u16, flags: u16) Fail!void {
    var h = AddrInfo{ .family = k.family, .prefixlen = 0, .flags = 0, .scope = 0, .index = 0 };
    var local: ?k.Prefix = null;
    var peer: ?k.Prefix = null;
    var brd: ?[]const u8 = null;
    var any: ?k.Prefix = null;
    var dev: ?[]const u8 = null;
    var label: ?[]const u8 = null;
    var scope: ?u32 = null;
    var valid: ?u32 = null;
    var preferred: ?u32 = null;
    var metric: ?u32 = null;
    var proto: ?u32 = null;
    var bits: u32 = 0;
    while (a.next()) |w| {
        if (same(w, "peer") or same(w, "remote")) {
            if (peer != null) return k.garbage("peer", try a.need());
            peer = try k.needPrefix(try a.need(), h.family);
            if (h.family == 0) h.family = peer.?.fam;
        } else if (same(w, "broadcast") or same(w, "brd")) {
            if (brd != null) return k.garbage("broadcast", try a.need());
            brd = try a.need();
        } else if (same(w, "anycast")) any = try k.needAddr(try a.need(), h.family) else if (same(w, "scope")) {
            const s = try a.need();
            scope = k.numberOf(.scope, s) orelse return k.wrong(s, "invalid scope value.");
        } else if (same(w, "dev")) dev = try a.need() else if (same(w, "label")) label = try a.need() else if (same(w, "metric") or same(w, "priority") or same(w, "preference"))
            metric = try a.number(u32, "metric")
        else if (same(w, "valid_lft")) valid = try seconds(a, "valid_lft") else if (same(w, "preferred_lft")) preferred = try seconds(a, "preferred_lft") else if (same(w, "proto")) {
            const p = try a.need();
            proto = k.numberOf(.address_protocol, p) orelse return k.wrong(p, "\"proto\" value is invalid");
        } else if (same(w, "home")) bits |= 0x10 else if (same(w, "nodad")) bits |= 0x02 else if (same(w, "mngtmpaddr")) bits |= 0x100 else if (same(w, "noprefixroute")) bits |= 0x200 else if (same(w, "autojoin")) bits |= 0x400 else if (same(w, "optimistic")) bits |= 0x04 else {
            if (same(w, "help")) return usage(address_usage);
            const t = if (same(w, "local")) try a.need() else w;
            if (local != null) return k.garbage("local", t);
            local = try k.needPrefix(t, h.family);
            if (h.family == 0) h.family = local.?.fam;
        }
    }
    const name = dev orelse return k.fail(1, "Not enough information: \"dev\" argument is required.", .{});
    if (label) |l| if (!std.mem.startsWith(u8, l, name) or l.len > name.len and l[name.len] != ':')
        return k.fail(1, "\"label\" ({s}) must match \"dev\" ({s}) or be prefixed by \"dev\" with a colon.", .{ l, name });
    if (peer) |p| h.prefixlen = p.len else if (local) |l| h.prefixlen = l.len;
    h.index = k.index(name) orelse return k.noDevice(name);
    if (scope) |s| h.scope = @truncate(s) else if (kind == 20 and h.family == AF.INET) if (local) |l| if (l.bytes[0] == 127) {
        h.scope = 254;
    };
    var r = nl.Request.init(kind, flags, h);
    if (local) |l| r.put(2, l.slice());
    if (peer orelse local) |p| if (peer != null or kind == 20 or local != null) r.put(1, p.slice());
    if (brd) |b| if (b[0] == '+' or b[0] == '-') {
        const l = (peer orelse local) orelse return k.fail(1, "Broadcast can be set only for IPv4 addresses", .{});
        if (l.fam != AF.INET) return k.fail(1, "Broadcast can be set only for IPv4 addresses", .{});
        if (l.len < 31) {
            const v = std.mem.readInt(u32, l.bytes[0..4], .big);
            const host = @as(u32, 0xffffffff) >> @intCast(l.len);
            var x: [4]u8 = undefined;
            std.mem.writeInt(u32, &x, if (b[0] == '+') v | host else v & ~host, .big);
            r.put(4, &x);
        }
    } else {
        const x = try k.needAddr(b, h.family);
        r.put(4, x.slice());
    };
    if (any) |x| r.put(5, x.slice());
    if (label) |l| r.str(3, l);
    if (metric) |x| r.int(u32, 9, x);
    if (bits != 0) r.int(u32, 8, bits);
    if (proto) |p| r.int(u8, 11, @truncate(p));
    if (valid != null or preferred != null) {
        const v = valid orelse 0xffffffff;
        const p = preferred orelse 0xffffffff;
        if (v == 0) return k.fail(1, "valid_lft is zero", .{});
        if (v < p) return k.fail(1, "preferred_lft is greater than valid_lft", .{});
        r.put(6, std.mem.asBytes(&[4]u32{ p, v, 0, 0 }));
    }
    return change(&r);
}
fn flushAddrs(a: *Args) Fail!void {
    if (a.peek() == null) return k.fail(1, "Flush requires arguments.", .{});
    var f = try filterFrom(a, false);
    if (f.fam == AF.PACKET) return k.fail(1, "Cannot flush link addresses.", .{});
    var s = try socket();
    defer s.close();
    const links = try listLinks(&s, AF.PACKET);
    var gone: usize = 0;
    var round: usize = 0;
    while (round < 10) : (round += 1) {
        var r = nl.Request.init(22, nl.F.dump, AddrInfo{ .family = f.fam, .prefixlen = 0, .flags = 0, .scope = 0, .index = 0 });
        const addrs = try collect(&s, &r, 20);
        var n: usize = 0;
        for (links) |m| {
            const l = Link{ .info = m.head(IfInfo), .at = m.attrs(IfInfo) };
            if (!linkWanted(&f, l)) continue;
            for (addrs) |x| {
                if (x.head(AddrInfo).index != @as(u32, @bitCast(l.info.index)) or !addrWanted(&f, x)) continue;
                n += 1;
                if (k.stats > 1) {
                    u.out("Deleted ");
                    u.outf("{d}: {s}", .{ l.info.index, l.at.str(3) orelse "" });
                    showAddr(x, true);
                }
                var d = nl.Request.init(21, 0, x.head(AddrInfo));
                d.buf.pushSlice(x.attrs(AddrInfo).data);
                u.flush();
                // the secondary addresses go with the primary one
                if (!s.change(&d) and s.problem != .ADDRNOTAVAIL) {
                    k.status = 1;
                    return error.Fail;
                }
            }
        }
        gone += n;
        if (n == 0) break;
    }
    if (k.stats > 0) {
        if (gone == 0) u.out("Nothing to flush.\n") else u.outf("\n*** Round {d}, deleting {d} addresses ***\n*** Flush is complete after {d} round{s} ***\n", .{ round, gone, round, @as([]const u8, if (round == 1) "" else "s") });
    }
}

// ---------------------------------------------------------------- ip link
fn link(a: *Args) Fail!void {
    const Do = enum { add, set, delete, show, help };
    const w = a.next() orelse {
        var f = Filter{ .links = true, .fam = AF.PACKET };
        return show(&f);
    };
    switch (k.pick(Do, w, &.{ .{ "add", .add }, .{ "set", .set }, .{ "change", .set }, .{ "replace", .add }, .{ "delete", .delete }, .{ "show", .show }, .{ "lst", .show }, .{ "list", .show }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip link help\".", .{w})) {
        .add => try kinds.edit(a, .add),
        .set => try kinds.edit(a, .set),
        .delete => try kinds.edit(a, .delete),
        .show => {
            var f = try filterFrom(a, true);
            try show(&f);
        },
        .help => return usage(kinds.link_usage),
    }
}
