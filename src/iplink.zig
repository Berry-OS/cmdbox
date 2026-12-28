// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// ip link add, set, delete; what belongs to one kind of device.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const ps = @import("ps.zig");
const nl = @import("netlink.zig");
const k = @import("ipcommon.zig");
const ip = @import("ip.zig");
const spaces = @import("ipnetns.zig");
const same = u.same;
const Fail = k.Fail;
const Args = k.Args;
const IfInfo = k.IfInfo;
const AF = linux.AF;

pub const link_usage = "Usage: ip link add [link DEV] [ name ] NAME\n" ++
    "\t\t    [ txqueuelen PACKETS ] [ address LLADDR ] [ broadcast LLADDR ]\n" ++
    "\t\t    [ mtu MTU ] [index IDX ] [ netns { PID | NETNSNAME } ]\n" ++
    "\t\t    type TYPE [ ARGS ]\n\n" ++
    "\tip link delete { DEVICE | dev DEVICE | group DEVGROUP } type TYPE [ ARGS ]\n\n" ++
    "\tip link { set | change } { DEVICE | dev DEVICE | group DEVGROUP }\n" ++
    "\t\t[ { up | down } ] [ type TYPE ARGS ]\n" ++
    "\t\t[ { arp | dynamic | multicast | allmulticast | promisc | trailers | carrier } { on | off } ]\n" ++
    "\t\t[ txqueuelen PACKETS ] [ name NEWNAME ] [ address LLADDR ] [ broadcast LLADDR ]\n" ++
    "\t\t[ mtu MTU ] [ netns { PID | NETNSNAME } ] [ alias NAME ]\n" ++
    "\t\t[ master DEVICE ][ vrf NAME ] [ nomaster ]\n\n" ++
    "\tip link show [ DEVICE | group GROUP ] [ { up | down } ] [master DEV] [vrf NAME]\n" ++
    "\t\t[type TYPE] [nomaster]\n\n" ++
    "TYPE := { bond | bridge | dummy | gre | gretap | ifb | ipip | ipvlan | macvlan | macvtap |\n" ++
    "          sit | veth | vlan | vrf | vxlan | any other kind without arguments }\n";

const What = enum { add, set, delete };
const Base = struct {
    name: ?[]const u8 = null,
    dev: ?[]const u8 = null,
    index: ?u32 = null,
    flags: u32 = 0,
    change: u32 = 0,
    group: ?u32 = null,
};

pub fn edit(a: *Args, what: What) Fail!void {
    var r = nl.Request.init(if (what == .delete) 17 else 16, if (what == .add) nl.F.create | nl.F.excl else 0, std.mem.zeroes(IfInfo));
    var b = Base{};
    try options(a, &r, &b, what, false);
    const h = r.body(IfInfo);
    h.flags = b.flags;
    h.change = b.change;
    if (what == .add) {
        if (b.name orelse b.dev) |n| {
            if (n.len > 15 or n.len == 0) return k.fail(255, "Error: argument \"{s}\" is wrong: \"name\" not a valid ifname", .{n});
            r.str(3, n);
        }
        if (b.index) |i| h.index = @bitCast(i);
        if (b.group) |g| r.int(u32, 27, g);
        return ip.change(&r);
    }
    if (b.dev) |d| {
        h.index = @bitCast(k.index(d) orelse return k.noDevice(d));
        if (b.group) |g| r.int(u32, 27, g);
        if (b.name) |n| r.str(3, n);
    } else if (b.group) |g| r.int(u32, 27, g) else return k.fail(255, "Not enough information: \"dev\" argument is required.", .{});
    return ip.change(&r);
}

fn options(a: *Args, r: *nl.Request, b: *Base, what: What, peer: bool) Fail!void {
    const S = struct {
        fn bit(f: *Base, m: u32, on: bool) void {
            f.change |= m;
            if (on) f.flags |= m else f.flags &= ~m;
        }
    };
    while (a.next()) |w| {
        if (same(w, "up")) S.bit(b, 1, true) else if (same(w, "down")) S.bit(b, 1, false) else if (same(w, "name")) b.name = try a.need() else if (same(w, "index")) {
            b.index = try a.number(u32, "index");
        } else if (same(w, "link")) r.int(u32, 5, try a.device()) else if (same(w, "address") or same(w, "addr")) r.put(1, try k.parseHardware(try a.need())) else if (same(w, "broadcast") or same(w, "brd")) r.put(2, try k.parseHardware(try a.need())) else if (same(w, "txqueuelen") or same(w, "qlen") or same(w, "txqlen")) {
            r.int(u32, 13, try a.number(u32, "txqueuelen"));
        } else if (same(w, "mtu")) r.int(u32, 4, try a.number(u32, "mtu")) else if (same(w, "netns")) {
            const n = try a.need();
            if (try spaces.find(n)) |fd| r.int(i32, 28, fd) else r.int(u32, 19, k.parseNumber(u32, n) orelse return k.wrong(n, "Invalid \"netns\" value"));
        } else if (same(w, "arp")) S.bit(b, 0x80, !try a.onOff("arp")) else if (same(w, "dynamic")) S.bit(b, 0x8000, try a.onOff("dynamic")) else if (same(w, "multicast")) S.bit(b, 0x1000, try a.onOff("multicast")) else if (same(w, "allmulticast")) S.bit(b, 0x200, try a.onOff("allmulticast")) else if (same(w, "promisc")) S.bit(b, 0x100, try a.onOff("promisc")) else if (same(w, "trailers")) S.bit(b, 0x20, !try a.onOff("trailers")) else if (same(w, "carrier")) {
            r.int(u8, 33, @intFromBool(try a.onOff("carrier")));
        } else if (same(w, "alias")) {
            const t = try a.need();
            if (t.len == 0) r.put(20, "") else r.str(20, t);
        } else if (same(w, "group")) {
            const g = try a.need();
            b.group = k.numberOf(.group, g) orelse return k.wrong(g, "Invalid \"group\" value");
        } else if (same(w, "master") or same(w, "vrf")) {
            const m = try a.need();
            r.int(u32, 10, k.index(m) orelse return k.wrong(m, "Device does not exist"));
        } else if (same(w, "nomaster")) r.int(u32, 10, 0) else if (same(w, "numtxqueues")) r.int(u32, 31, try a.number(u32, "numtxqueues")) else if (same(w, "numrxqueues")) {
            r.int(u32, 32, try a.number(u32, "numrxqueues"));
        } else if (same(w, "protodown")) r.int(u8, 39, @intFromBool(try a.onOff("protodown"))) else if (same(w, "type")) {
            try kind(a, r, try a.need());
            return;
        } else if (same(w, "help")) return ip.usage(link_usage) else {
            const n = if (same(w, "dev")) try a.need() else w;
            if (peer) {
                if (b.name != null) return k.garbage("name", n);
                b.name = n;
                continue;
            }
            if (b.dev != null) return k.garbage("dev", n);
            if (what != .add and n.len > 127) return k.noDevice(n);
            b.dev = n;
        }
    }
}

// ---------------------------------------------------------------- kinds
const Form = enum { u8_, u16_, u32_, port, switch_, device, address, yes, no };
const Option = struct { []const u8, u16, Form };
const vxlan = [_]Option{ .{ "id", 1, .u32_ }, .{ "vni", 1, .u32_ }, .{ "group", 2, .address }, .{ "remote", 2, .address }, .{ "local", 4, .address }, .{ "dev", 3, .device }, .{ "ttl", 5, .u8_ }, .{ "hoplimit", 5, .u8_ }, .{ "tos", 6, .u8_ }, .{ "learning", 7, .yes }, .{ "nolearning", 7, .no }, .{ "ageing", 8, .u32_ }, .{ "maxaddress", 9, .u32_ }, .{ "proxy", 11, .yes }, .{ "noproxy", 11, .no }, .{ "rsc", 12, .yes }, .{ "norsc", 12, .no }, .{ "l2miss", 13, .yes }, .{ "nol2miss", 13, .no }, .{ "l3miss", 14, .yes }, .{ "nol3miss", 14, .no }, .{ "dstport", 15, .port } };
const bridge = [_]Option{ .{ "forward_delay", 1, .u32_ }, .{ "hello_time", 2, .u32_ }, .{ "max_age", 3, .u32_ }, .{ "ageing_time", 4, .u32_ }, .{ "stp_state", 5, .u32_ }, .{ "priority", 6, .u16_ }, .{ "vlan_filtering", 7, .u8_ }, .{ "group_fwd_mask", 9, .u16_ }, .{ "mcast_router", 22, .u8_ }, .{ "mcast_snooping", 23, .u8_ }, .{ "vlan_default_pvid", 39, .u16_ } };
const bond = [_]Option{ .{ "active_slave", 2, .device }, .{ "miimon", 3, .u32_ }, .{ "updelay", 4, .u32_ }, .{ "downdelay", 5, .u32_ }, .{ "use_carrier", 6, .u8_ }, .{ "arp_interval", 7, .u32_ } };
const vrf = [_]Option{.{ "table", 1, .u32_ }};
const gre = [_]Option{ .{ "dev", 1, .device }, .{ "local", 6, .address }, .{ "remote", 7, .address }, .{ "ttl", 8, .u8_ }, .{ "hoplimit", 8, .u8_ }, .{ "tos", 9, .u8_ }, .{ "pmtudisc", 10, .yes }, .{ "nopmtudisc", 10, .no } };
const iptun = [_]Option{ .{ "dev", 1, .device }, .{ "local", 2, .address }, .{ "remote", 3, .address }, .{ "ttl", 4, .u8_ }, .{ "hoplimit", 4, .u8_ }, .{ "tos", 5, .u8_ }, .{ "pmtudisc", 10, .yes }, .{ "nopmtudisc", 10, .no } };
const bridge_port = [_]Option{ .{ "priority", 2, .u16_ }, .{ "cost", 3, .u32_ }, .{ "hairpin", 4, .switch_ }, .{ "guard", 5, .switch_ }, .{ "root_block", 6, .switch_ }, .{ "fastleave", 7, .switch_ }, .{ "learning", 8, .switch_ }, .{ "flood", 9, .switch_ }, .{ "proxy_arp", 10, .switch_ }, .{ "mcast_flood", 27, .switch_ }, .{ "neigh_suppress", 32, .switch_ }, .{ "isolated", 33, .switch_ } };
const Mode = struct { []const u8, u32 };
const macvlan_modes = [_]Mode{ .{ "private", 1 }, .{ "vepa", 2 }, .{ "bridge", 4 }, .{ "passthru", 8 }, .{ "source", 16 } };
const ipvlan_modes = [_]Mode{ .{ "l2", 0 }, .{ "l3", 1 }, .{ "l3s", 2 } };
const bond_modes = [_]Mode{ .{ "balance-rr", 0 }, .{ "active-backup", 1 }, .{ "balance-xor", 2 }, .{ "broadcast", 3 }, .{ "802.3ad", 4 }, .{ "balance-tlb", 5 }, .{ "balance-alb", 6 } };
const vlan_flags = [_]Mode{ .{ "reorder_hdr", 1 }, .{ "gvrp", 2 }, .{ "loose_binding", 4 }, .{ "mvrp", 8 }, .{ "bridge_binding", 16 } };

fn optionsOf(t: []const u8) []const Option {
    if (same(t, "vxlan")) return &vxlan;
    if (same(t, "bridge")) return &bridge;
    if (same(t, "bridge_slave")) return &bridge_port;
    if (same(t, "bond")) return &bond;
    if (same(t, "vrf")) return &vrf;
    if (same(t, "gre") or same(t, "gretap")) return &gre;
    if (same(t, "ipip") or same(t, "sit")) return &iptun;
    return &.{};
}
fn modeOf(a: *Args, list: []const Mode) Fail!u32 {
    const m = try a.need();
    for (list) |x| if (same(x[0], m)) return x[1];
    return k.wrong(m, "unknown mode");
}
fn kind(a: *Args, r: *nl.Request, t: []const u8) Fail!void {
    const slave = std.mem.endsWith(u8, t, "_slave");
    const info = r.nest(18);
    r.str(if (slave) 4 else 1, if (slave) t[0 .. t.len - 6] else t);
    const data = r.nest(if (slave) 5 else 2);
    const begun = r.buf.items.len;
    if (same(t, "veth") or same(t, "vxcan")) {
        if (a.next()) |w| {
            if (!same(w, "peer")) return k.garbage("type", w);
            const p = r.nest(1);
            const at = r.buf.items.len;
            r.buf.pushSlice(std.mem.asBytes(&std.mem.zeroes(IfInfo)));
            var b = Base{};
            try options(a, r, &b, .add, true);
            if (b.name) |n| r.str(3, n);
            const h: *align(1) IfInfo = @ptrCast(r.buf.items.ptr + at);
            h.flags = b.flags;
            h.change = b.change;
            if (b.index) |i| h.index = @bitCast(i);
            r.end(p);
        }
    } else if (same(t, "vlan")) {
        var flags: u32 = 0;
        var mask: u32 = 0;
        outer: while (a.next()) |w| {
            if (same(w, "id")) r.int(u16, 1, try a.number(u16, "id")) else if (same(w, "protocol")) {
                const p = try a.need();
                r.int(u16, 5, std.mem.nativeToBig(u16, if (std.ascii.eqlIgnoreCase(p, "802.1q")) 0x8100 else if (std.ascii.eqlIgnoreCase(p, "802.1ad")) 0x88a8 else return k.wrong(p, "protocol is invalid")));
            } else {
                for (vlan_flags) |f| if (same(f[0], w)) {
                    mask |= f[1];
                    if (try a.onOff(f[0])) flags |= f[1];
                    continue :outer;
                };
                return unknown(t, w);
            }
        }
        if (mask != 0) r.put(2, std.mem.asBytes(&[2]u32{ flags, mask }));
    } else if (same(t, "macvlan") or same(t, "macvtap") or same(t, "ipvlan") or same(t, "ipvtap")) {
        while (a.next()) |w| {
            const l3 = t[0] == 'i';
            if (same(w, "mode")) {
                if (l3) r.int(u16, 1, @intCast(try modeOf(a, &ipvlan_modes))) else r.int(u32, 1, try modeOf(a, &macvlan_modes));
            } else if (l3) r.int(u16, 1, for (ipvlan_modes) |m| {
                if (same(m[0], w)) break @intCast(m[1]);
            } else return unknown(t, w)) else return unknown(t, w);
        }
    } else outer: while (a.next()) |w| {
        if (same(t, "bond") and same(w, "mode")) {
            r.int(u8, 1, @intCast(try modeOf(a, &bond_modes)));
            continue;
        }
        if (same(t, "vxlan") and (same(w, "srcport") or same(w, "port"))) {
            const low = try a.number(u16, "min port");
            const high = try a.number(u16, "max port");
            r.put(10, std.mem.asBytes(&[2]u16{ std.mem.nativeToBig(u16, low), std.mem.nativeToBig(u16, high) }));
            continue;
        }
        if ((same(t, "gre") or same(t, "gretap")) and (same(w, "key") or same(w, "ikey") or same(w, "okey"))) {
            const key = try a.number(u32, "key");
            const both = w[0] == 'k';
            if (both or w[0] == 'i') {
                r.int(u16, 2, std.mem.nativeToBig(u16, 0x2000));
                r.int(u32, 4, std.mem.nativeToBig(u32, key));
            }
            if (both or w[0] == 'o') {
                r.int(u16, 3, std.mem.nativeToBig(u16, 0x2000));
                r.int(u32, 5, std.mem.nativeToBig(u32, key));
            }
            continue;
        }
        for (optionsOf(t)) |o| if (same(o[0], w)) {
            switch (o[2]) {
                .yes => r.int(u8, o[1], 1),
                .no => r.int(u8, o[1], 0),
                .switch_ => r.int(u8, o[1], @intFromBool(try a.onOff(o[0]))),
                .device => r.int(u32, o[1], try a.device()),
                .u8_ => {
                    const v = try a.need();
                    r.int(u8, o[1], if (same(v, "auto") or same(v, "inherit")) @intFromBool(o[1] == 6 and v[0] == 'i') else k.parseNumber(u8, v) orelse return k.wrong(v, "invalid value"));
                },
                .u16_ => r.int(u16, o[1], try a.number(u16, "option")),
                .u32_ => {
                    const v = try a.need();
                    r.int(u32, o[1], (if (same(t, "vrf")) k.numberOf(.table, v) else k.parseNumber(u32, v)) orelse return k.wrong(v, "invalid value"));
                },
                .port => r.int(u16, o[1], std.mem.nativeToBig(u16, try a.number(u16, "port"))),
                .address => {
                    const x = try k.needAddr(try a.need(), if (same(t, "vxlan")) 0 else AF.INET);
                    // the IPv6 forms of vxlan have numbers of their own
                    if (!x.any) r.put(if (x.fam == AF.INET6) @as(u16, if (o[1] == 2) 16 else 17) else o[1], x.slice());
                },
            }
            continue :outer;
        };
        return unknown(t, w);
    }
    if (r.buf.items.len == begun) r.buf.items.len = data else r.end(data);
    r.end(info);
}
fn unknown(t: []const u8, w: []const u8) Fail {
    if (optionsOf(t).len == 0 and !same(t, "vlan") and !std.mem.endsWith(u8, t, "vlan") and !std.mem.endsWith(u8, t, "vtap")) return k.garbage("type", w);
    return k.fail(255, "{s}: unknown command \"{s}\"?", .{ t, w });
}

// ---------------------------------------------------------------- ip -d link show
pub fn details(at: nl.Attrs) void {
    if (at.int(u32, 30)) |x| k.num("promiscuity", " promiscuity {d} ", x);
    if (at.int(u32, 61)) |x| k.num("allmulti", "allmulti {d} ", x);
    if (at.int(u32, 50)) |x| k.num("min_mtu", "minmtu {d} ", x);
    if (at.int(u32, 51)) |x| k.num("max_mtu", "maxmtu {d} ", x);
    if (at.sub(18)) |i| {
        k.begin('{', "linkinfo");
        if (i.str(1)) |t| {
            k.nextLine();
            k.str("info_kind", "    {s} ", t);
            if (i.sub(2)) |d| {
                k.begin('{', "info_data");
                kindData(t, d);
                k.finish('}');
            }
        }
        if (i.str(4)) |t| {
            k.nextLine();
            k.str("info_slave_kind", "    {s}_slave ", t);
            if (i.sub(5)) |d| if (same(t, "bridge")) {
                k.begin('{', "info_slave_data");
                port(d);
                k.finish('}');
            };
        }
        k.finish('}');
    }
    const Q = struct { []const u8, u16 };
    inline for ([_]Q{ .{ "numtxqueues", 31 }, .{ "numrxqueues", 32 }, .{ "gso_max_size", 41 }, .{ "gso_max_segs", 40 }, .{ "tso_max_size", 59 }, .{ "tso_max_segs", 60 }, .{ "gro_max_size", 58 }, .{ "gso_ipv4_max_size", 63 }, .{ "gro_ipv4_max_size", 64 } }) |q| {
        if (at.int(u32, q[1])) |x| k.num(q[0], q[0] ++ " {d} ", x);
    }
    if (at.str(57)) |b| k.str("parentbus", "parentbus {s} ", b);
    if (at.str(56)) |d| k.str("parentdev", "parentdev {s} ", d);
}
fn modeName(list: []const Mode, v: u32) []const u8 {
    for (list) |m| if (m[1] == v) return m[0];
    return k.print("{d}", .{v});
}
fn bridgeId(d: []const u8) []const u8 {
    if (d.len < 8) return "";
    return k.print("{x:0>2}{x:0>2}.{x}:{x}:{x}:{x}:{x}:{x}", .{ d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7] });
}
fn kindData(t: []const u8, d: nl.Attrs) void {
    if (same(t, "vlan")) {
        if (d.int(u16, 5)) |p| k.str("protocol", "protocol {s} ", switch (std.mem.bigToNative(u16, p)) {
            0x8100 => "802.1Q",
            0x88a8 => "802.1ad",
            else => k.print("[{x}]", .{std.mem.bigToNative(u16, p)}),
        });
        if (d.int(u16, 1)) |x| k.num("id", "id {d} ", x);
        if (d.int(u32, 2)) |flags| {
            k.begin('[', "flags");
            k.text("<", .{});
            var first = true;
            for ([_]Mode{ .{ "REORDER_HDR", 1 }, .{ "GVRP", 2 }, .{ "LOOSE_BINDING", 4 }, .{ "MVRP", 8 }, .{ "BRIDGE_BINDING", 16 } }) |m| if (flags & m[1] != 0) {
                if (!first) k.text(",", .{});
                first = false;
                k.item("{s}", m[0]);
            };
            k.text("> ", .{});
            k.finish(']');
        }
    } else if (same(t, "macvlan") or same(t, "macvtap")) {
        if (d.int(u32, 1)) |m| k.str("mode", "mode {s} ", modeName(&macvlan_modes, m));
    } else if (same(t, "ipvlan") or same(t, "ipvtap")) {
        if (d.int(u16, 1)) |m| k.str("mode", " mode {s} ", modeName(&ipvlan_modes, m));
    } else if (same(t, "vrf")) {
        if (d.int(u32, 1)) |x| k.num("table", "table {d} ", x);
    } else if (same(t, "bond")) {
        if (d.int(u8, 1)) |m| k.str("mode", "mode {s} ", modeName(&bond_modes, m));
        if (d.int(u32, 2)) |x| k.str("active_slave", "active_slave {s} ", k.device(x));
        inline for (.{ .{ "miimon", 3 }, .{ "updelay", 4 }, .{ "downdelay", 5 } }) |q| if (d.int(u32, q[1])) |x| k.num(q[0], q[0] ++ " {d} ", x);
    } else if (same(t, "vxlan")) {
        if (d.int(u32, 1)) |x| k.num("id", "id {d} ", x);
        if (d.get(2) orelse d.get(16)) |x| {
            const many = x.len == 4 and x[0] & 0xf0 == 0xe0 or x.len == 16 and x[0] == 0xff;
            const s = k.addrText(if (x.len == 4) AF.INET else AF.INET6, x);
            if (many) k.str("group", "group {s} ", s) else k.str("remote", "remote {s} ", s);
        }
        if (d.get(4) orelse d.get(17)) |x| k.str("local", "local {s} ", k.addrText(if (x.len == 4) AF.INET else AF.INET6, x));
        if (d.int(u32, 3)) |x| if (x != 0) k.str("link", "dev {s} ", k.device(x));
        if (d.int([2]u16, 10)) |p| {
            k.text("srcport {d} {d} ", .{ std.mem.bigToNative(u16, p[0]), std.mem.bigToNative(u16, p[1]) });
            k.begin('{', "port_range");
            if (k.json) {
                k.num("low", "", std.mem.bigToNative(u16, p[0]));
                k.num("high", "", std.mem.bigToNative(u16, p[1]));
            }
            k.finish('}');
        }
        if (d.int(u16, 15)) |x| k.num("port", "dstport {d} ", std.mem.bigToNative(u16, x));
        if (d.int(u8, 7)) |x| if (x == 0) k.text("nolearning ", .{});
        if (d.int(u8, 5)) |x| if (x == 0) k.text("ttl auto ", .{}) else k.num("ttl", "ttl {d} ", x);
        if (d.int(u32, 8)) |x| k.num("ageing", "ageing {d} ", x);
    } else if (same(t, "gre") or same(t, "gretap") or same(t, "ipip") or same(t, "sit")) {
        const g = t[0] == 'g';
        k.str("remote", "remote {s} ", tunnelEnd(d.get(if (g) 7 else 3)));
        k.str("local", "local {s} ", tunnelEnd(d.get(if (g) 6 else 2)));
        if (d.int(u32, 1)) |x| if (x != 0) k.str("link", "dev {s} ", k.device(x));
        if (d.int(u8, if (g) 8 else 4)) |x| if (x == 0) k.text("ttl inherit ", .{}) else k.num("ttl", "ttl {d} ", x);
        if (g) if (d.int(u16, 2)) |f| if (std.mem.bigToNative(u16, f) & 0x2000 != 0) if (d.int(u32, 4)) |x| k.str("ikey", "ikey {s} ", k.addrText(AF.INET, std.mem.asBytes(&x)));
        if (g) if (d.int(u16, 3)) |f| if (std.mem.bigToNative(u16, f) & 0x2000 != 0) if (d.int(u32, 5)) |x| k.str("okey", "okey {s} ", k.addrText(AF.INET, std.mem.asBytes(&x)));
    } else if (same(t, "tun")) {
        if (d.int(u8, 3)) |x| k.str("type", "type {s} ", if (x == 1) "tun" else "tap");
        inline for (.{ .{ "pi", 4 }, .{ "vnet_hdr", 5 } }) |q| if (d.int(u8, q[1])) |x| onOff(q[0], q[0] ++ " {s} ", x != 0);
        if (d.int(u8, 7)) |x| if (x != 0) k.word("multi_queue", "multi_queue ");
        if (d.int(u8, 6)) |x| onOff("persist", "persist {s} ", x != 0);
        if (d.int(u32, 1)) |x| k.str("user", "user {s} ", ps.userName(x));
        if (d.int(u32, 2)) |x| k.str("group", "group {s} ", ps.groupName(x));
    } else if (same(t, "bridge")) {
        inline for (.{ .{ "forward_delay", 1 }, .{ "hello_time", 2 }, .{ "max_age", 3 }, .{ "ageing_time", 4 }, .{ "stp_state", 5 } }) |q| if (d.int(u32, q[1])) |x| k.num(q[0], q[0] ++ " {d} ", x);
        if (d.int(u16, 6)) |x| k.num("priority", "priority {d} ", x);
        if (d.int(u8, 7)) |x| k.num("vlan_filtering", "vlan_filtering {d} ", x);
        if (d.get(11)) |x| k.str("bridge_id", "bridge_id {s} ", bridgeId(x));
        if (d.get(10)) |x| k.str("root_id", "designated_root {s} ", bridgeId(x));
        if (d.int(u16, 12)) |x| k.num("root_port", "root_port {d} ", x);
        if (d.int(u32, 13)) |x| k.num("root_path_cost", "root_path_cost {d} ", x);
        if (d.int(u8, 23)) |x| k.num("mcast_snooping", "mcast_snooping {d} ", x);
    }
}
fn tunnelEnd(d: ?[]const u8) []const u8 {
    const x = d orelse return "any";
    if (std.mem.allEqual(u8, x, 0)) return "any";
    return k.addrText(if (x.len == 16) AF.INET6 else AF.INET, x);
}
fn onOff(key: []const u8, comptime fmt: []const u8, on: bool) void {
    if (k.json) {
        if (on) k.word(key, "") else k.falsehood(key);
    } else u.outf(fmt, .{@as([]const u8, if (on) "on" else "off")});
}
fn port(d: nl.Attrs) void {
    const port_states = [_][]const u8{ "disabled", "listening", "learning", "forwarding", "blocking" };
    if (d.int(u8, 1)) |x| k.str("state", "state {s} ", if (x < 5) port_states[x] else "?");
    if (d.int(u16, 2)) |x| k.num("priority", "priority {d} ", x);
    if (d.int(u32, 3)) |x| k.num("cost", "cost {d} ", x);
    inline for (.{ .{ "hairpin", 4 }, .{ "guard", 5 }, .{ "root_block", 6 }, .{ "fastleave", 7 }, .{ "learning", 8 }, .{ "flood", 9 } }) |q| if (d.int(u8, q[1])) |x| onOff(q[0], q[0] ++ " {s} ", x != 0);
    inline for (.{ .{ "mcast_flood", 27 }, .{ "neigh_suppress", 32 }, .{ "isolated", 33 } }) |q| if (d.int(u8, q[1])) |x| onOff(q[0], q[0] ++ " {s} ", x != 0);
}
