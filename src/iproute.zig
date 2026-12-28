// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// ip route, ip neighbour, ip rule.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const nl = @import("netlink.zig");
const k = @import("ipcommon.zig");
const ip = @import("ip.zig");
const same = u.same;
const Fail = k.Fail;
const Args = k.Args;
const AF = linux.AF;
const native = std.mem.nativeToBig;

const RouteInfo = extern struct { family: u8, dst: u8, src: u8, tos: u8, table: u8, protocol: u8, scope: u8, type: u8, flags: u32 };
const cloned = 0x200;
const types = [_][]const u8{ "none", "unicast", "local", "broadcast", "anycast", "multicast", "blackhole", "unreachable", "prohibit", "throw", "nat", "xresolve" };
const metrics = [_]struct { []const u8, u16 }{
    .{ "mtu", 2 },       .{ "window", 3 },    .{ "rtt", 4 },       .{ "rttvar", 5 },   .{ "ssthresh", 6 },  .{ "cwnd", 7 },      .{ "advmss", 8 },   .{ "reordering", 9 },
    .{ "hoplimit", 10 }, .{ "initcwnd", 11 }, .{ "features", 12 }, .{ "rto_min", 13 }, .{ "initrwnd", 14 }, .{ "quickack", 15 }, .{ "congctl", 16 }, .{ "fastopen_no_cookie", 17 },
};
const prefs = [_][]const u8{ "medium", "high", "?", "low" };

const route_usage =
    \\Usage: ip route { list | flush } SELECTOR
    \\       ip route get [ to ] ADDRESS [ from ADDRESS iif STRING ]
    \\                            [ oif STRING ] [ tos TOS ] [ mark NUMBER ]
    \\                            [ vrf NAME ] [ uid NUMBER ] [ ipproto PROTOCOL ]
    \\                            [ sport NUMBER ] [ dport NUMBER ] [ fibmatch ]
    \\       ip route { add | del | change | append | replace } ROUTE
    \\SELECTOR := [ root PREFIX ] [ match PREFIX ] [ exact PREFIX ]
    \\            [ table TABLE_ID ] [ vrf NAME ] [ proto RTPROTO ]
    \\            [ type TYPE ] [ scope SCOPE ] [ dev STRING ] [ via ADDRESS ]
    \\            [ src ADDRESS ] [ metric METRIC ]
    \\ROUTE := [ TYPE ] PREFIX [ tos TOS ]
    \\             [ table TABLE_ID ] [ proto RTPROTO ]
    \\             [ scope SCOPE ] [ metric METRIC ]
    \\             NH OPTIONS [ nexthop NH ]...
    \\NH := [ via [ FAMILY ] ADDRESS ] [ dev STRING ] [ weight NUMBER ] NHFLAGS
    \\FAMILY := [ inet | inet6 ]
    \\OPTIONS := [ mtu NUMBER ] [ advmss NUMBER ] [ rtt TIME ] [ rttvar TIME ]
    \\           [ reordering NUMBER ] [ window NUMBER ] [ cwnd NUMBER ]
    \\           [ initcwnd NUMBER ] [ ssthresh NUMBER ] [ realms REALM ]
    \\           [ src ADDRESS ] [ rto_min TIME ] [ hoplimit NUMBER ]
    \\           [ initrwnd NUMBER ] [ quickack BOOL ] [ congctl NAME ]
    \\           [ pref PREF ] [ expires TIME ]
    \\TYPE := { unicast | local | broadcast | multicast | throw |
    \\          unreachable | prohibit | blackhole }
    \\TABLE_ID := [ local | main | default | all | NUMBER ]
    \\SCOPE := [ host | link | global | NUMBER ]
    \\NHFLAGS := [ onlink | pervasive ]
    \\RTPROTO := [ kernel | boot | static | NUMBER ]
    \\PREF := [ low | medium | high ]
    \\TIME := NUMBER[s|ms]
    \\
;

const Match = struct { prefix: k.Prefix, how: enum { exact, root, match } };
const Filter = struct {
    table: ?u32 = 254, // null: all
    fam: u8 = 0,
    dev: ?u32 = null,
    proto: ?u32 = null,
    scope: ?u32 = null,
    type: ?u8 = null,
    via: ?k.Prefix = null,
    src: ?k.Prefix = null,
    from: ?k.Prefix = null,
    metric: ?u32 = null,
    tos: ?u8 = null,
    cache: bool = false,
    to: [2]?Match = .{ null, null },
    one_table: bool = true, // the table is not worth telling
};

fn typeOf(s: []const u8) ?u8 {
    for (types, 0..) |t, i| if (same(t, s)) return @intCast(i);
    return null;
}
fn tableOf(a: *Args) Fail!u32 {
    const s = try a.need();
    return k.numberOf(.table, s) orelse k.wrong(s, "\"table\" value is invalid");
}
fn protoOf(a: *Args) Fail!u32 {
    const s = try a.need();
    return k.numberOf(.protocol, s) orelse k.wrong(s, "\"protocol\" value is invalid");
}

pub fn route(a: *Args) Fail!void {
    const Do = enum { add, change, replace, prepend, append, delete, list, get, flush, test_, help };
    const w = a.next() orelse return list(a, false);
    switch (k.pick(Do, w, &.{ .{ "list", .list }, .{ "show", .list }, .{ "lst", .list }, .{ "get", .get }, .{ "add", .add }, .{ "append", .append }, .{ "change", .change }, .{ "chg", .change }, .{ "replace", .replace }, .{ "prepend", .prepend }, .{ "test", .test_ }, .{ "delete", .delete }, .{ "flush", .flush }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip route help\".", .{w})) {
        .add => return edit(a, 24, nl.F.create | nl.F.excl),
        .change => return edit(a, 24, nl.F.replace),
        .replace => return edit(a, 24, nl.F.create | nl.F.replace),
        .prepend => return edit(a, 24, nl.F.create),
        .append => return edit(a, 24, nl.F.create | nl.F.append),
        .test_ => return edit(a, 24, nl.F.excl),
        .delete => return edit(a, 25, 0),
        .list => return list(a, false),
        .flush => {
            if (a.peek() == null) return k.fail(1, "\"ip route flush\" requires arguments.", .{});
            return list(a, true);
        },
        .get => return get(a),
        .help => return ip.usage(route_usage),
    }
}

fn list(a: *Args, flush: bool) Fail!void {
    var f = Filter{ .fam = k.family };
    var dev: ?[]const u8 = null;
    var table_given = false;
    while (a.next()) |w| {
        if (same(w, "table")) {
            const s = try a.need();
            table_given = true;
            if (same(s, "all")) {
                f.table = null;
                f.one_table = false;
            } else if (same(s, "cache")) f.cache = true else f.table = k.numberOf(.table, s) orelse return k.wrong(s, "table id value is invalid");
        } else if (same(w, "vrf")) {
            const n = try a.need();
            _ = k.index(n) orelse return k.fail(255, "Error: argument \"{s}\" is wrong: Invalid VRF\n", .{n});
            f.table = try vrfTable(n);
            table_given = true;
        } else if (same(w, "cached") or same(w, "cloned") or same(w, "cache")) f.cache = true else if (same(w, "tos") or same(w, "dsfield")) {
            const s = try a.need();
            f.tos = @truncate(k.numberOf(.field, s) orelse return k.wrong(s, "TOS value is invalid"));
        } else if (std.mem.startsWith(u8, "protocol", w) and w.len >= 5) {
            const s = try a.need();
            if (!same(s, "all")) f.proto = k.numberOf(.protocol, s) orelse return k.wrong(s, "invalid \"protocol\"");
        } else if (same(w, "scope")) {
            const s = try a.need();
            if (!same(s, "all")) f.scope = k.numberOf(.scope, s) orelse return k.wrong(s, "invalid \"scope\"");
        } else if (same(w, "type")) {
            const s = try a.need();
            f.type = typeOf(s) orelse return k.wrong(s, "node type value is invalid");
        } else if (same(w, "dev") or same(w, "oif") or same(w, "iif")) dev = try a.need() else if (same(w, "metric") or same(w, "priority") or same(w, "preference")) f.metric = try a.number(u32, "metric") else if (same(w, "via")) {
            var s = try a.need();
            var fam = f.fam;
            if (same(s, "inet") or same(s, "inet6")) {
                fam = if (s.len == 4) AF.INET else AF.INET6;
                s = try a.need();
            }
            f.via = try k.needPrefix(s, fam);
        } else if (same(w, "src")) f.src = try k.needPrefix(try a.need(), f.fam) else if (same(w, "from")) {
            var s = try a.need();
            if (same(s, "root") or same(s, "match") or same(s, "exact")) s = try a.need();
            f.from = try k.needPrefix(s, f.fam);
        } else {
            var s = w;
            if (same(s, "to")) s = try a.need();
            if (same(s, "help")) return ip.usage(route_usage);
            const how: ?@FieldType(Match, "how") = if (same(s, "root")) .root else if (same(s, "match")) .match else if (same(s, "exact")) .exact else null;
            if (how != null) s = try a.need();
            const p = try k.needPrefix(s, f.fam);
            if (f.fam == 0) f.fam = p.fam;
            f.to[if (f.to[0] == null) 0 else 1] = .{ .prefix = p, .how = how orelse .exact };
        }
    }
    if (f.fam == 0 and f.table != null) f.fam = AF.INET;
    if (dev) |d| f.dev = k.index(d) orelse return k.noDevice(d);
    if (f.cache) {
        // the IPv4 routing cache is gone; what is left are exceptions
        if (flush) {
            const fd = u.open("/proc/sys/net/ipv4/route/flush", .{ .ACCMODE = .WRONLY }, 0);
            if (!u.ok(fd)) return k.fail(1, "Cannot open \"/proc/sys/net/ipv4/route/flush\": {s}", .{u.strerr(u.errno(fd))});
            _ = linux.write(@intCast(fd), "-1", 2);
            return;
        }
        if (!table_given) f.table = null;
    }
    var s = try ip.socket();
    defer s.close();
    const fams: []const u8 = if (f.fam == 0) &.{ AF.INET, AF.INET6 } else &.{f.fam};
    if (!flush) k.openAll();
    var gone: usize = 0;
    for (fams) |fam| {
        var h = std.mem.zeroes(RouteInfo);
        h.family = fam;
        if (f.cache) h.flags = cloned;
        var r = nl.Request.init(26, nl.F.dump, h);
        const all = try ip.collect(&s, &r, 24);
        for (all) |m| {
            if (!wanted(&f, m)) continue;
            if (!flush) {
                show(m, &f, false);
                continue;
            }
            if (m.head(RouteInfo).flags & cloned != 0) continue;
            if (k.stats > 1) {
                u.out("Deleted ");
                show(m, &f, false);
            }
            var d = nl.Request.init(25, 0, m.head(RouteInfo));
            d.buf.pushSlice(m.attrs(RouteInfo).data);
            u.flush();
            if (!s.change(&d)) {
                if (s.problem == .SRCH) continue; // gone with another one
                k.status = 255;
                return error.Fail;
            }
            gone += 1;
        }
    }
    if (flush) {
        if (gone == 0) {
            if (k.stats > 0) u.out("Nothing to flush.\n");
        } else if (k.stats > 0) u.outf("\n*** Round 1, deleting {d} entries ***\n*** Flush is complete after 1 round ***\n", .{gone});
    } else k.closeAll();
}
fn vrfTable(name: []const u8) Fail!u32 {
    var s = try ip.socket();
    defer s.close();
    for (try ip.listLinks(&s, AF.PACKET)) |m| {
        const at = m.attrs(k.IfInfo);
        if (!same(at.str(3) orelse "", name)) continue;
        const d = (at.sub(18) orelse break).sub(2) orelse break;
        return d.int(u32, 1) orelse break;
    }
    return k.fail(255, "Error: argument \"{s}\" is wrong: Invalid VRF\n", .{name});
}
fn zero() []const u8 {
    return &(@as([16]u8, @splat(0)));
}
var six_tables = false;
fn wanted(f: *const Filter, m: nl.Message) bool {
    const h = m.head(RouteInfo);
    const at = m.attrs(RouteInfo);
    if (h.family != AF.INET and h.family != AF.INET6) return false;
    if ((h.flags & cloned != 0) != f.cache) return false;
    const table = at.int(u32, 15) orelse h.table;
    if (h.family == AF.INET6 and table != 254) six_tables = true;
    if (f.table) |t| if (h.family == AF.INET6 and !six_tables) {
        // a kernel without policy routing keeps everything in one table
        if (t != 254 and t != 255 or (h.type == 2) != (t == 255)) return false;
    } else if (table != t) return false;
    if (f.proto) |p| if (h.protocol != p) return false;
    if (f.scope) |p| if (h.scope != p) return false;
    if (f.type) |p| if (h.type != p) return false;
    if (f.tos) |p| if (h.tos != p) return false;
    if (f.metric) |p| if ((at.int(u32, 6) orelse 0) != p) return false;
    if (f.dev) |d| if ((at.int(u32, 4) orelse 0) != d) return false;
    const dst = at.get(1) orelse zero();
    for (f.to) |maybe| if (maybe) |t| {
        const p = &t.prefix;
        if (p.fam != 0 and p.fam != h.family) return false;
        const len = if (p.any) 0 else p.len;
        switch (t.how) {
            .exact => if (h.dst != len or !p.covers(dst, len)) return false,
            .root => if (h.dst < len or !p.covers(dst, len)) return false,
            .match => if (h.dst > len or !p.covers(dst, h.dst)) return false,
        }
    };
    if (f.via) |p| {
        const g = at.get(5) orelse return false;
        if (p.fam != h.family or !p.covers(g, p.len)) return false;
    }
    if (f.src) |p| {
        const g = at.get(7) orelse return false;
        if (p.fam != h.family or !p.covers(g, p.len)) return false;
    }
    if (f.from) |p| {
        const g = at.get(2) orelse return false;
        if (!p.covers(g, p.len)) return false;
    }
    return true;
}
fn target(fam: u8, d: ?[]const u8, len: u8) []const u8 {
    const full: u8 = if (fam == AF.INET6) 128 else 32;
    if (d) |x| {
        const t = k.hostText(fam, x);
        return if (len == full) t else k.print("{s}/{d}", .{ t, len });
    }
    return if (len != 0) k.print("0/{d}", .{len}) else "default";
}
fn hopFlags(flags: u32, more: u32) void {
    k.begin('[', "flags");
    for ([_]struct { u32, []const u8 }{ .{ 1, "dead" }, .{ 4, "onlink" }, .{ 2, "pervasive" }, .{ 8, "offload" }, .{ 0x40, "trap" }, .{ 0x100, "notify" }, .{ 0x10, "linkdown" }, .{ 0x20, "unresolved" } }) |b| {
        if (flags & 0xff & b[0] != 0 or b[0] == 0x100 and more & 0x100 != 0) k.item("{s} ", b[1]);
    }
    if (more & 0x4000 != 0) k.item("{s} ", "rt_offload");
    if (more & 0x8000 != 0) k.item("{s} ", "rt_trap");
    if (more & 0x20000000 != 0) k.item("{s} ", "rt_offload_failed");
    k.finish(']');
}
fn realmText(v: u32) void {
    const from = v >> 16;
    const to = k.nameOf(.realm, v & 0xffff);
    if (k.json) {
        k.begin('{', "flow");
        if (from != 0) k.str("from", "{s}", k.nameOf(.realm, from));
        k.str("to", "{s}", to);
        k.finish('}');
    } else if (from != 0) u.outf("realms {s}/{s} ", .{ k.nameOf(.realm, from), to }) else u.outf("realm {s} ", .{to});
}
fn via(fam: u8, at: nl.Attrs) void {
    if (at.get(5)) |g| {
        k.text("via ", .{});
        k.paint(k.colorOf(fam), "gateway", "{s} ", k.hostText(fam, g));
    }
    if (at.get(18)) |g| if (g.len > 2) {
        const f: u8 = @truncate(@as(u16, @bitCast(g[0..2].*)));
        k.begin('{', "via");
        k.str("family", "via {s} ", k.familyWord(f, "?"));
        k.paint(k.colorOf(f), "host", "{s} ", k.hostText(f, g[2..]));
        k.finish('}');
    };
}
pub fn show(m: nl.Message, f: *const Filter, deleted: bool) void {
    const h = m.head(RouteInfo);
    const at = m.attrs(RouteInfo);
    const col = k.colorOf(h.family);
    k.begin('{', null);
    if (deleted) k.word("deleted", "Deleted ");
    if (h.type != 1 or k.details) k.str("type", "{s} ", if (h.type < types.len and !k.numeric) types[h.type] else k.print("{d}", .{h.type}));
    const dst = target(h.family, at.get(1), h.dst);
    k.paint(if (same(dst, "default")) .none else col, "dst", "{s} ", dst);
    if (at.get(2)) |s| {
        k.text("from ", .{});
        k.paint(col, "from", "{s} ", target(h.family, s, h.src));
    } else if (h.src != 0) k.str("from", "from {s} ", k.print("0/{d}", .{h.src}));
    if (at.int(u32, 30)) |x| k.num("nhid", "nhid {d} ", x);
    if (h.tos != 0 and f.tos == null) k.str("tos", "tos {s} ", k.nameOf(.field, h.tos));
    if (f.via == null) via(h.family, at);
    if (at.int(u32, 4)) |i| if (f.dev == null) {
        k.text("dev ", .{});
        k.paint(.name, "dev", "{s} ", k.device(i));
    };
    const table = at.int(u32, 15) orelse h.table;
    if ((table != 254 or k.details) and table != 0 and !f.one_table) k.str("table", "table {s} ", k.nameOf(.table, table));
    if (h.flags & cloned == 0) {
        if ((h.protocol != 3 or k.details) and f.proto == null) k.str("protocol", "proto {s} ", k.nameOf(.protocol, h.protocol));
        if ((h.scope != 0 or k.details) and f.scope == null) k.str("scope", "scope {s} ", k.nameOf(.scope, h.scope));
    }
    if (at.get(7)) |s| if (f.src == null) {
        k.text("src ", .{});
        k.paint(col, "prefsrc", "{s} ", k.hostText(h.family, s));
    };
    if (at.int(u32, 6)) |x| if (f.metric == null) k.num("metric", "metric {d} ", x);
    hopFlags(h.flags & 0xff, h.flags);
    if (at.int(u32, 16)) |x| if (x != 0) k.str("mark", "mark {s} ", if (x < 16) k.print("{d}", .{x}) else k.print("0x{x}", .{x}));
    if (at.int(u32, 11)) |x| if (x != 0) realmText(x);
    if (at.int(u32, 25)) |x| k.num("uid", "uid {d} ", x);
    if (h.family == AF.INET and h.flags & cloned != 0) {
        k.nextLine();
        k.text("    cache ", .{});
        k.begin('[', "cache");
        var first = true;
        for ([_]struct { u32, []const u8 }{ .{ 0x80000000, "local" }, .{ 0x40000000, "reject" }, .{ 0x20000000, "mc" }, .{ 0x10000000, "brd" }, .{ 0x08000000, "dst-nat" }, .{ 0x04000000, "src-direct" }, .{ 0x00040000, "redirected" }, .{ 0x01000000, "redirect" } }) |b| if (h.flags & b[0] != 0) {
            k.text("{s}", .{@as([]const u8, if (first) "<" else ",")});
            first = false;
            k.item("{s}", b[1]);
        };
        if (!first) k.text("> ", .{});
        k.finish(']');
    }
    if (at.get(12)) |d| if (d.len >= 32) {
        const x: [8]u32 = @bitCast(d[0..32].*);
        const hz = 100;
        if (x[2] != 0) k.num("expires", "expires {d}sec ", @divTrunc(@as(i32, @bitCast(x[2])), hz));
        if (x[3] != 0) k.num("error", "error {d} ", @as(i32, @bitCast(x[3])));
        if (k.stats > 0) {
            if (x[0] != 0) k.num("users", "users {d} ", x[0]);
            if (x[4] != 0) k.num("used", "used {d} ", x[4]);
            if (x[1] != 0) k.num("age", "age {d}sec ", x[1] / hz);
        }
    };
    if (at.sub(8)) |x| showMetrics(x);
    if (at.int(u32, 3)) |i| k.str("iif", "iif {s} ", k.device(i));
    if (h.family == AF.INET6) if (at.int(u8, 20)) |p| k.str("pref", "pref {s}", prefs[p & 3]);
    if (at.get(9)) |d| hops(h, d);
    k.text("\n", .{});
    k.finish('}');
}
fn showMetrics(x: nl.Attrs) void {
    const locked = x.int(u32, 1) orelse 0;
    k.begin('[', "metrics");
    k.begin('{', null);
    inline for (metrics) |t| {
        const lock: []const u8 = if (locked >> @intCast(t[1]) & 1 != 0) "lock " else "";
        if (t[1] == 16) {
            if (x.str(16)) |s| k.str("congestion", "congctl {s} ", s);
        } else if (x.int(u32, t[1])) |v| switch (t[1]) {
            4, 5, 13 => {
                const div: u32 = switch (t[1]) {
                    4 => 8,
                    5 => 4,
                    else => 1,
                };
                const ms = v / div;
                if (k.json) k.num(t[0], "", ms) else if (ms >= 1000) u.outf("{s} {s}{d}s ", .{ t[0], lock, @as(f64, @floatFromInt(ms)) / 1000 }) else u.outf("{s} {s}{d}ms ", .{ t[0], lock, ms });
            },
            12 => if (v & 1 != 0) k.nothing("ecn", "features ecn ") else k.str("features", "features {s} ", k.print("0x{x}", .{v})),
            else => if (k.json) k.num(t[0], "", v) else u.outf("{s} {s}{d} ", .{ t[0], lock, v }),
        };
    }
    k.finish('}');
    k.finish(']');
}
const Hop = extern struct { len: u16, flags: u8, hops: u8, index: u32 };
fn hops(h: RouteInfo, all: []const u8) void {
    var d = all;
    k.begin('[', "nexthops");
    while (d.len >= 8) {
        const n: Hop = @bitCast(d[0..8].*);
        if (n.len < 8 or n.len > d.len) break;
        k.begin('{', null);
        k.nextLine();
        k.text("\tnexthop ", .{});
        const at = nl.Attrs{ .data = d[8..n.len] };
        via(h.family, at);
        k.str("dev", "dev {s} ", k.device(n.index));
        if (at.int(u32, 11)) |x| if (x != 0) realmText(x);
        if (h.type != 5) k.num("weight", "weight {d} ", @as(u32, n.hops) + 1);
        hopFlags(n.flags, 0);
        k.finish('}');
        d = d[@min(std.mem.alignForward(usize, n.len, 4), d.len)..];
    }
    k.finish(']');
}

fn get(a: *Args) Fail!void {
    var h = std.mem.zeroes(RouteInfo);
    h.family = k.family;
    h.flags = 0x1000;
    var to: ?k.Prefix = null;
    var from: ?k.Prefix = null;
    var iif: ?u32 = null;
    var oif: ?u32 = null;
    var r = nl.Request.init(26, 0, h);
    const Out = struct { kind: u16, value: u32 };
    var more = u.Vec(Out).init(u.alloc);
    while (a.next()) |w| {
        if (same(w, "tos") or same(w, "dsfield")) {
            const s = try a.need();
            h.tos = @truncate(k.numberOf(.field, s) orelse return k.wrong(s, "TOS value is invalid"));
        } else if (same(w, "from")) {
            from = try k.needPrefix(try a.need(), h.family);
            if (h.family == 0) h.family = from.?.fam;
        } else if (same(w, "iif")) iif = try a.device() else if (same(w, "oif") or same(w, "dev") or same(w, "vrf")) oif = try a.device() else if (same(w, "mark")) more.push(.{ .kind = 16, .value = try a.number(u32, "mark") }) else if (same(w, "uid")) more.push(.{ .kind = 25, .value = try a.number(u32, "uid") }) else if (same(w, "fibmatch")) h.flags |= 0x2000 else if (same(w, "notify")) h.flags |= 0x100 else if (same(w, "ipproto")) {
            const s = try a.need();
            more.push(.{ .kind = 27, .value = protocolNumber(s) orelse return k.wrong(s, "Invalid \"ipproto\" value") });
        } else if (same(w, "sport")) more.push(.{ .kind = 28, .value = try a.number(u16, "sport") }) else if (same(w, "dport")) more.push(.{ .kind = 29, .value = try a.number(u16, "dport") }) else {
            const s = if (same(w, "to")) try a.need() else w;
            if (same(s, "help")) return ip.usage(route_usage);
            if (to != null) return k.garbage("to", s);
            to = k.parsePrefix(s, h.family) orelse return k.fail(1, "Error: {s} prefix is expected rather than \"{s}\".", .{ k.familyWord(h.family, "any valid"), s });
            if (h.family == 0) h.family = to.?.fam;
            if (to.?.len != to.?.full() and !to.?.any) u.errf("Warning: /{d} as prefix is invalid, only /{d} (or none) is supported.\n", .{ to.?.len, to.?.full() });
        }
    }
    const t = to orelse return k.fail(1, "need at least a destination address", .{});
    if (h.family == 0) h.family = AF.INET;
    h.dst = if (t.any) 0 else t.full();
    if (from) |x| h.src = x.full();
    r.body(RouteInfo).* = h;
    if (!t.any) r.put(1, t.slice());
    if (from) |x| r.put(2, x.slice());
    if (iif) |i| r.int(u32, 3, i);
    if (oif) |i| r.int(u32, 4, i);
    for (more.items) |x| switch (x.kind) {
        27 => r.int(u8, 27, @truncate(x.value)),
        28, 29 => r.int(u16, x.kind, native(u16, @truncate(x.value))),
        else => r.int(u32, x.kind, x.value),
    };
    var s = try ip.socket();
    defer s.close();
    var answer: ?nl.Message = null;
    if (s.send(&r)) answer = s.answer();
    const m = answer orelse {
        _ = s.good();
        k.status = 2;
        return error.Fail;
    };
    k.openAll();
    show(m, &.{ .table = null, .one_table = false }, false);
    k.closeAll();
}
fn protocolNumber(s: []const u8) ?u8 {
    const known = [_]struct { []const u8, u8 }{ .{ "icmp", 1 }, .{ "tcp", 6 }, .{ "udp", 17 }, .{ "gre", 47 }, .{ "esp", 50 }, .{ "ah", 51 }, .{ "ipv6-icmp", 58 }, .{ "icmpv6", 58 }, .{ "sctp", 132 } };
    for (known) |p| if (same(p[0], s)) return p[1];
    return k.parseNumber(u8, s);
}
fn protocolName(n: u8) []const u8 {
    return switch (n) {
        1 => "icmp",
        6 => "tcp",
        17 => "udp",
        47 => "gre",
        50 => "esp",
        51 => "ah",
        58 => "ipv6-icmp",
        132 => "sctp",
        else => k.print("{d}", .{n}),
    };
}

/// "10s", "100ms", or bare milliseconds
fn milliseconds(a: *Args, comptime what: []const u8) Fail!u32 {
    const s = try a.need();
    const n = std.mem.indexOfNone(u8, s, "0123456789.") orelse s.len;
    const v = std.fmt.parseFloat(f64, s[0..n]) catch return k.wrong(s, "\"" ++ what ++ "\" value is invalid");
    const unit = s[n..];
    const scale: f64 = if (same(unit, "s") or same(unit, "sec") or same(unit, "secs")) 1000 else if (unit.len == 0 or same(unit, "ms") or same(unit, "msec") or same(unit, "msecs")) 1 else return k.wrong(s, "\"" ++ what ++ "\" value is invalid");
    return @intFromFloat(@min(v * scale, 5e8));
}
fn putVia(r: *nl.Request, a: *Args, h: *RouteInfo) Fail!void {
    var s = try a.need();
    var fam = h.family;
    if (same(s, "inet") or same(s, "inet6")) {
        fam = if (s.len == 4) AF.INET else AF.INET6;
        s = try a.need();
    }
    const g = try k.needAddr(s, if (fam == AF.INET and std.mem.indexOfScalar(u8, s, ':') != null) 0 else fam);
    if (h.family == 0) h.family = g.fam;
    if (g.fam == h.family) r.put(5, g.slice()) else {
        const at = r.nest(18);
        r.buf.pushSlice(std.mem.asBytes(&@as(u16, g.fam)));
        r.buf.pushSlice(g.slice());
        r.end(at);
    }
}
fn realmOf(a: *Args) Fail!u32 {
    const s = try a.need();
    const slash = std.mem.indexOfScalar(u8, s, '/');
    const to = k.numberOf(.realm, if (slash) |i| s[i + 1 ..] else s) orelse return k.wrong(s, "\"realm\" value is invalid");
    const from = if (slash) |i| k.numberOf(.realm, s[0..i]) orelse return k.wrong(s, "\"realm\" value is invalid") else 0;
    return from << 16 | to;
}
fn edit(a: *Args, kind: u16, flags: u16) Fail!void {
    const adding = kind == 24;
    var h = std.mem.zeroes(RouteInfo);
    h.family = k.family;
    h.table = 254;
    h.scope = 255;
    if (adding) {
        h.protocol = 3;
        h.scope = 0;
        h.type = 1;
    }
    var r = nl.Request.init(kind, flags, h);
    var to: ?k.Prefix = null;
    var table: ?u32 = null;
    var scope_given = false;
    var gate = false;
    var many = false;
    var dev: ?[]const u8 = null;
    var values: [18]?u32 = @splat(null);
    var locks: u32 = 0;
    var congestion: ?[]const u8 = null;
    if (a.peek() == null) return ip.usage(route_usage);
    outer: while (a.next()) |w| {
        if (same(w, "src")) {
            const p = try k.needAddr(try a.need(), h.family);
            if (h.family == 0) h.family = p.fam;
            r.put(7, p.slice());
        } else if (same(w, "via")) {
            gate = true;
            try putVia(&r, a, &h);
        } else if (same(w, "from")) {
            const p = try k.needPrefix(try a.need(), h.family);
            if (h.family == 0) h.family = p.fam;
            if (!p.any) r.put(2, p.slice());
            h.src = if (p.any) 0 else p.len;
        } else if (same(w, "tos") or same(w, "dsfield")) {
            const s = try a.need();
            h.tos = @truncate(k.numberOf(.field, s) orelse return k.wrong(s, "\"tos\" value is invalid"));
        } else if (same(w, "expires")) r.int(u32, 23, try a.number(u32, "expires")) else if (same(w, "metric") or same(w, "priority") or same(w, "preference")) {
            r.int(u32, 6, try a.number(u32, "metric"));
        } else if (same(w, "scope")) {
            const s = try a.need();
            h.scope = @truncate(k.numberOf(.scope, s) orelse return k.wrong(s, "\"scope\" value is invalid"));
            scope_given = true;
        } else if (same(w, "realms") or same(w, "realm")) r.int(u32, 11, try realmOf(a)) else if (same(w, "onlink")) h.flags |= 4 else if (same(w, "pervasive")) h.flags |= 2 else if (same(w, "nexthop")) {
            many = true;
            a.i -= 1;
            try nexthops(a, &r, &h);
        } else if (same(w, "nhid")) {
            r.int(u32, 30, try a.number(u32, "id"));
            many = true;
        } else if (std.mem.startsWith(u8, "protocol", w) and w.len >= 5) h.protocol = @truncate(try protoOf(a)) else if (same(w, "table")) table = try tableOf(a) else if (same(w, "vrf")) table = try vrfTable(try a.need()) else if (same(w, "dev") or same(w, "oif")) dev = try a.need() else if (same(w, "pref")) {
            const s = try a.need();
            r.int(u8, 20, if (same(s, "low")) 3 else if (same(s, "medium")) 0 else if (same(s, "high")) 1 else k.parseNumber(u8, s) orelse return k.wrong(s, "\"pref\" value is invalid"));
        } else if (same(w, "congctl")) {
            if (a.is("lock")) locks |= 1 << 16;
            congestion = try a.need();
        } else if (same(w, "features")) {
            const s = try a.need();
            if (!same(s, "ecn")) return k.wrong(s, "\"features\" value not valid");
            values[12] = 1;
        } else {
            inline for (metrics) |t| if (t[1] != 16 and t[1] != 12 and same(w, t[0])) {
                if (a.is("lock")) locks |= 1 << t[1];
                values[t[1]] = switch (t[1]) {
                    4 => try milliseconds(a, "rtt") * 8,
                    5 => try milliseconds(a, "rttvar") * 4,
                    13 => blk: {
                        locks |= 1 << 13;
                        break :blk try milliseconds(a, "rto_min");
                    },
                    else => try a.number(u32, t[0]),
                };
                continue :outer;
            };
            var s = w;
            if (same(s, "to")) s = try a.need();
            if (std.ascii.isAlphabetic(s[0])) if (typeOf(s)) |t| {
                h.type = t;
                s = try a.need();
            };
            if (same(s, "help")) return ip.usage(route_usage);
            if (to != null) return k.garbage("to", s);
            to = try k.needPrefix(s, h.family);
            if (h.family == 0) h.family = to.?.fam;
            h.dst = if (to.?.any) 0 else to.?.len;
            if (!to.?.any) r.put(1, to.?.slice());
        }
    }
    if (dev) |d| r.int(u32, 4, k.index(d) orelse return k.noDevice(d));
    var set: bool = congestion != null or locks != 0;
    for (values) |v| set = set or v != null;
    if (set) {
        const at = r.nest(8);
        if (locks != 0) r.int(u32, 1, locks);
        for (values, 0..) |v, i| if (v) |x| r.int(u32, @intCast(i), x);
        if (congestion) |s| r.str(16, s);
        r.end(at);
    }
    if (table == null and (h.type == 2 or h.type == 3 or h.type == 4 or h.type == 10)) table = 255;
    if (table) |t| {
        h.table = if (t < 256) @intCast(t) else 0;
        if (t >= 256) r.int(u32, 15, t);
    }
    if (!scope_given) switch (h.type) {
        2, 10 => h.scope = 254,
        3, 4, 5 => h.scope = 253,
        0, 1 => if (!adding) {
            h.scope = 255;
        } else if (!gate and !many) {
            h.scope = 253;
        },
        else => {},
    };
    if (h.family == 0) h.family = AF.INET;
    if (h.family == AF.INET6 and !scope_given) h.scope = 0;
    r.body(RouteInfo).* = h;
    return ip.change(&r);
}
fn nexthops(a: *Args, r: *nl.Request, h: *RouteInfo) Fail!void {
    const all = r.nest(9);
    while (a.is("nexthop")) {
        const start = r.buf.items.len;
        var n = Hop{ .len = 0, .flags = 0, .hops = 0, .index = 0 };
        r.buf.pushSlice(std.mem.asBytes(&n));
        while (a.peek()) |w| {
            if (same(w, "nexthop")) break;
            a.i += 1;
            if (same(w, "via")) try putVia(r, a, h) else if (same(w, "dev")) n.index = try a.device() else if (same(w, "weight")) {
                const x = try a.number(u16, "weight");
                if (x == 0 or x > 256) return k.wrong(k.print("{d}", .{x}), "\"weight\" is invalid");
                n.hops = @intCast(x - 1);
            } else if (same(w, "onlink")) n.flags |= 4 else if (same(w, "realms")) r.int(u32, 11, try realmOf(a)) else {
                a.i -= 1;
                break;
            }
        }
        n.len = @intCast(r.buf.items.len - start);
        @memcpy(r.buf.items[start..][0..8], std.mem.asBytes(&n));
        if (a.peek()) |w| if (!same(w, "nexthop")) return k.fail(1, "Error: \"nexthop\" or end of line is expected instead of \"{s}\"", .{w});
    }
    r.end(all);
}

// ---------------------------------------------------------------- neighbours
const NeighInfo = extern struct { family: u8, pad: u8, pad2: u16, index: i32, state: u16, flags: u8, type: u8 };
const neigh_states = [_]struct { u16, []const u8 }{ .{ 1, "INCOMPLETE" }, .{ 2, "REACHABLE" }, .{ 4, "STALE" }, .{ 8, "DELAY" }, .{ 0x10, "PROBE" }, .{ 0x20, "FAILED" }, .{ 0x40, "NOARP" }, .{ 0x80, "PERMANENT" } };
const neigh_usage = "Usage: ip neigh { add | del | change | replace }\n" ++
    "                { ADDR [ lladdr LLADDR ] [ nud STATE ] proxy ADDR }\n" ++
    "                [ dev DEV ] [ router ] [ use ] [ managed ] [ extern_learn ]\n" ++
    "                [ protocol PROTO ]\n\n" ++
    "\tip neigh { show | flush } [ proxy ] [ to PREFIX ] [ dev DEV ] [ nud STATE ]\n" ++
    "\t\t\t\t  [ vrf NAME ] [ nomaster ]\n" ++
    "\tip neigh get { ADDR | proxy ADDR } dev DEV\n\n" ++
    "STATE := { delay | failed | incomplete | noarp | none |\n" ++
    "           permanent | probe | reachable | stale }\n";

fn stateOf(a: *Args) Fail!u16 {
    const s = try a.need();
    if (same(s, "none")) return 0;
    for (neigh_states) |x| if (std.ascii.eqlIgnoreCase(x[1], s)) return x[0];
    return k.parseNumber(u16, s) orelse k.wrong(s, "nud state is bad");
}
pub fn neighbour(a: *Args) Fail!void {
    const Do = enum { add, change, replace, delete, get, show, flush, help };
    const w = a.next() orelse return neighbours(a, false);
    switch (k.pick(Do, w, &.{ .{ "add", .add }, .{ "change", .change }, .{ "chg", .change }, .{ "replace", .replace }, .{ "delete", .delete }, .{ "get", .get }, .{ "show", .show }, .{ "lst", .show }, .{ "list", .show }, .{ "flush", .flush }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip neigh help\".", .{w})) {
        .add => return editNeighbour(a, 28, nl.F.create | nl.F.excl),
        .change => return editNeighbour(a, 28, nl.F.replace),
        .replace => return editNeighbour(a, 28, nl.F.create | nl.F.replace),
        .delete => return editNeighbour(a, 29, 0),
        .get => return editNeighbour(a, 30, 0),
        .show => return neighbours(a, false),
        .flush => {
            if (a.peek() == null) return k.fail(1, "Flush requires arguments.", .{});
            return neighbours(a, true);
        },
        .help => return ip.usage(neigh_usage),
    }
}
fn neighbours(a: *Args, flush: bool) Fail!void {
    var state: ?u16 = null;
    var none = false;
    var fam = k.family;
    var to: ?k.Prefix = null;
    var dev: ?[]const u8 = null;
    var master: ?u32 = null;
    var no_master = false;
    var proxy = false;
    while (a.next()) |w| {
        if (same(w, "dev")) {
            if (dev != null) return k.garbage("dev", try a.need());
            dev = try a.need();
        } else if (same(w, "nud")) {
            if (a.is("all")) {
                state = 0xffff;
                none = true;
                continue;
            }
            const x = try stateOf(a);
            if (x == 0) none = true;
            state = (state orelse 0) | x;
        } else if (same(w, "proxy")) proxy = true else if (same(w, "master") or same(w, "vrf")) {
            const m = try a.need();
            master = k.index(m) orelse return k.wrong(m, "Device does not exist");
        } else if (same(w, "nomaster")) no_master = true else if (same(w, "unused")) {} else {
            const s = if (same(w, "to")) try a.need() else w;
            if (same(s, "help")) return ip.usage(neigh_usage);
            to = try k.needPrefix(s, fam);
            if (fam == 0) fam = to.?.fam;
        }
    }
    const i = if (dev) |d| k.index(d) orelse return k.noDevice(d) else null;
    const mask = state orelse if (flush) @as(u16, 0xff & ~@as(u16, 0xc0)) else 0xff & ~@as(u16, 0x40);
    var s = try ip.socket();
    defer s.close();
    var h = std.mem.zeroes(NeighInfo);
    h.family = fam;
    if (proxy) h.flags = 8;
    var r = nl.Request.init(30, nl.F.dump, h);
    const all = try ip.collect(&s, &r, 28);
    if (!flush) k.openAll();
    var gone: usize = 0;
    for (all) |m| {
        const n = m.head(NeighInfo);
        const at = m.attrs(NeighInfo);
        if (n.family != AF.INET and n.family != AF.INET6) continue;
        if (fam != 0 and n.family != fam) continue;
        if (i) |x| if (x != @as(u32, @bitCast(n.index))) continue;
        if ((n.flags & 8 != 0) != proxy) continue;
        if (!proxy and n.state & mask == 0 and !(n.state == 0 and none)) continue;
        if (master) |x| if ((at.int(u32, 9) orelse 0) != x) continue;
        if (no_master and (at.int(u32, 9) orelse 0) != 0) continue;
        if (to) |p| if (!p.any and (p.fam != n.family or !p.covers(at.get(1) orelse zero(), p.len))) continue;
        if (!flush) {
            showNeighbour(m, i != null, false);
            continue;
        }
        if (k.stats > 1) showNeighbour(m, i != null, true);
        var d = nl.Request.init(29, 0, n);
        if (at.get(1)) |x| d.put(1, x);
        u.flush();
        if (!s.change(&d) and s.problem != .NOENT) {
            k.status = 1;
            return error.Fail;
        }
        gone += 1;
    }
    if (flush) {
        if (k.stats > 0) if (gone == 0) u.out("Nothing to flush.\n") else u.outf("\n*** Round 1, deleting {d} entries ***\n*** Flush is complete after 1 round ***\n", .{gone});
    } else k.closeAll();
}
pub fn showNeighbour(m: nl.Message, one_dev: bool, deleted: bool) void {
    const n = m.head(NeighInfo);
    const at = m.attrs(NeighInfo);
    k.begin('{', null);
    defer k.finish('}');
    if (deleted) k.word("deleted", "Deleted ");
    if (at.get(1)) |d| {
        const t = k.hostText(n.family, d);
        if (k.brief and !k.json) k.paint(k.colorOf(n.family), "dst", "{s:<40}", t) else k.paint(k.colorOf(n.family), "dst", "{s} ", t);
    }
    if (!one_dev and n.index != 0) {
        k.text("{s}", .{@as([]const u8, if (k.brief) "" else "dev ")});
        const name = k.device(@bitCast(n.index));
        if (k.brief and !k.json) k.paint(.name, "dev", "{s:<17}", name) else k.paint(.name, "dev", "{s} ", name);
    }
    if (at.get(2)) |l| {
        const t = k.hexText(l);
        if (!k.brief) k.text("lladdr ", .{});
        if (k.brief) k.paint(.mac, "lladdr", "{s}", t) else k.paint(.mac, "lladdr", "{s} ", t);
    }
    if (k.brief) return k.text("\n", .{});
    if (n.flags & 0x80 != 0) k.nothing("router", "router ");
    if (n.flags & 8 != 0) k.nothing("proxy", "proxy ");
    const ext = at.int(u32, 15) orelse 0;
    if (ext & 1 != 0) k.nothing("managed", "managed ");
    if (n.flags & 0x10 != 0) k.nothing("extern_learn", "extern_learn ");
    if (n.flags & 0x20 != 0) k.nothing("offload", "offload ");
    if (k.stats > 0) {
        if (at.get(3)) |d| if (d.len >= 16) {
            const x: [4]u32 = @bitCast(d[0..16].*);
            if (x[3] != 0) k.num("refcnt", " ref {d}", x[3]);
            if (k.json) {
                k.num("used", "", x[1] / 100);
                k.num("confirmed", "", x[0] / 100);
                k.num("updated", "", x[2] / 100);
            } else u.outf(" used {d}/{d}/{d}", .{ x[1] / 100, x[0] / 100, x[2] / 100 });
        };
        if (at.int(u32, 4)) |x| k.num("probes", "probes {d} ", x);
    }
    if (n.state != 0) {
        k.begin('[', "state");
        var rest = n.state;
        for (neigh_states) |x| if (rest & x[0] != 0) {
            rest &= ~x[0];
            k.item("{s} ", x[1]);
        };
        if (rest != 0) k.item("{s} ", k.print("{x}", .{rest}));
        k.finish(']');
    }
    if (at.int(u8, 12)) |p| k.str("protocol", "proto {s} ", k.nameOf(.protocol, p));
    k.text("\n", .{});
}
fn editNeighbour(a: *Args, kind: u16, flags: u16) Fail!void {
    var h = std.mem.zeroes(NeighInfo);
    h.family = k.family;
    h.state = if (kind == 30) 0 else 0x80;
    var to: ?k.Prefix = null;
    var hardware: ?[]const u8 = null;
    var dev: ?[]const u8 = null;
    var proto: ?u32 = null;
    var ext: u32 = 0;
    while (a.next()) |w| {
        if (same(w, "lladdr") or same(w, "lla")) hardware = try k.parseHardware(try a.need()) else if (same(w, "nud")) h.state = try stateOf(a) else if (same(w, "dev")) dev = try a.need() else if (same(w, "router")) h.flags |= 0x80 else if (same(w, "use")) h.flags |= 1 else if (same(w, "managed")) ext |= 1 else if (same(w, "extern_learn")) h.flags |= 0x10 else if (std.mem.startsWith(u8, "protocol", w) and w.len >= 5) proto = try protoOf(a) else {
            var s = w;
            if (same(s, "proxy")) {
                h.flags |= 8;
                s = try a.need();
            } else if (same(s, "to")) s = try a.need();
            if (same(s, "help")) return ip.usage(neigh_usage);
            if (to != null) return k.garbage("to", s);
            to = try k.needAddr(s, h.family);
            h.family = to.?.fam;
        }
    }
    if (dev == null or to == null) return k.fail(255, "Device and destination are required arguments.", .{});
    h.index = @bitCast(k.index(dev.?) orelse return k.noDevice(dev.?));
    var r = nl.Request.init(kind, flags, h);
    r.put(1, to.?.slice());
    if (hardware) |x| r.put(2, x);
    if (proto) |p| r.int(u8, 12, @truncate(p));
    if (ext != 0) r.int(u32, 15, ext);
    if (kind != 30) return ip.change(&r);
    var s = try ip.socket();
    defer s.close();
    var answer: ?nl.Message = null;
    if (s.send(&r)) answer = s.answer();
    const m = answer orelse {
        _ = s.good();
        k.status = 2;
        return error.Fail;
    };
    k.openAll();
    showNeighbour(m, false, false);
    k.closeAll();
}

// ---------------------------------------------------------------- rules
const RuleInfo = extern struct { family: u8, dst: u8, src: u8, tos: u8, table: u8, res1: u8, res2: u8, action: u8, flags: u32 };
const rule_usage =
    \\Usage: ip rule { add | del } SELECTOR ACTION
    \\       ip rule flush [ SELECTOR ]
    \\       ip rule [ list [ SELECTOR ]]
    \\SELECTOR := [ not ] [ from PREFIX ] [ to PREFIX ] [ tos TOS ]
    \\            [ fwmark FWMARK[/MASK] ]
    \\            [ iif STRING ] [ oif STRING ] [ pref NUMBER ] [ l3mdev ]
    \\            [ uidrange NUMBER-NUMBER ]
    \\            [ ipproto PROTOCOL ]
    \\            [ sport [ NUMBER | NUMBER-NUMBER ]
    \\            [ dport [ NUMBER | NUMBER-NUMBER ] ]
    \\ACTION := [ table TABLE_ID ]
    \\          [ protocol PROTO ]
    \\          [ realms [SRCREALM/]DSTREALM ]
    \\          [ goto NUMBER ]
    \\          [ blackhole | unreachable | prohibit ]
    \\          SUPPRESSOR
    \\SUPPRESSOR := [ suppress_prefixlength NUMBER ]
    \\              [ suppress_ifgroup DEVGROUP ]
    \\TABLE_ID := [ local | main | default | NUMBER ]
    \\
;
pub fn rule(a: *Args) Fail!void {
    const Do = enum { list, add, delete, flush, help };
    const w = a.next() orelse return rules(a, false);
    switch (k.pick(Do, w, &.{ .{ "list", .list }, .{ "lst", .list }, .{ "show", .list }, .{ "add", .add }, .{ "delete", .delete }, .{ "flush", .flush }, .{ "help", .help } }) orelse
        return k.fail(255, "Command \"{s}\" is unknown, try \"ip rule help\".", .{w})) {
        .list => return rules(a, false),
        .flush => return rules(a, true),
        .add => return editRule(a, 32, nl.F.create | nl.F.excl),
        .delete => return editRule(a, 33, 0),
        .help => return ip.usage(rule_usage),
    }
}
const Range = extern struct { from: u16, to: u16 };
fn rules(a: *Args, flush: bool) Fail!void {
    var from: ?k.Prefix = null;
    var to: ?k.Prefix = null;
    var table: ?u32 = null;
    var pref: ?u32 = null;
    var iif: ?[]const u8 = null;
    var oif: ?[]const u8 = null;
    var mark: ?u32 = null;
    var proto: ?u32 = null;
    while (a.next()) |w| {
        if (same(w, "from")) from = try k.needPrefix(try a.need(), k.family) else if (same(w, "to")) to = try k.needPrefix(try a.need(), k.family) else if (same(w, "table") or same(w, "lookup")) table = try tableOf(a) else if (same(w, "pref") or same(w, "priority") or same(w, "preference") or same(w, "order") or same(w, "prio")) pref = try a.number(u32, "preference") else if (same(w, "iif") or same(w, "dev")) iif = try a.need() else if (same(w, "oif")) oif = try a.need() else if (same(w, "fwmark")) mark = try a.number(u32, "fwmark") else if (std.mem.startsWith(u8, "protocol", w) and w.len >= 5) proto = try protoOf(a) else if (same(w, "help")) return ip.usage(rule_usage) else {
            const s = w;
            from = try k.needPrefix(s, k.family);
        }
    }
    const fam = if (k.family == 0 or k.family == AF.PACKET) AF.INET else k.family;
    var s = try ip.socket();
    defer s.close();
    var h = std.mem.zeroes(RuleInfo);
    h.family = fam;
    var r = nl.Request.init(34, nl.F.dump, h);
    const all = try ip.collect(&s, &r, 32);
    if (!flush) k.openAll();
    for (all) |m| {
        const x = m.head(RuleInfo);
        const at = m.attrs(RuleInfo);
        if (x.family != fam) continue;
        const prio = at.int(u32, 6) orelse 0;
        if (pref) |p| if (prio != p) continue;
        if (table) |t| if ((at.int(u32, 15) orelse x.table) != t) continue;
        if (from) |p| if (!p.any and (x.src != p.len or !p.covers(at.get(2) orelse zero(), p.len))) continue;
        if (to) |p| if (!p.any and (x.dst != p.len or !p.covers(at.get(1) orelse zero(), p.len))) continue;
        if (iif) |n| if (!same(n, at.str(3) orelse "")) continue;
        if (oif) |n| if (!same(n, at.str(17) orelse "")) continue;
        if (mark) |n| if ((at.int(u32, 10) orelse 0) != n) continue;
        if (proto) |n| if ((at.int(u8, 21) orelse 0) != n) continue;
        if (!flush) {
            showRule(m, false);
            continue;
        }
        if (prio == 0) continue; // the rule for the local table stays
        var d = nl.Request.init(33, 0, x);
        d.buf.pushSlice(at.data);
        if (!s.change(&d)) {
            k.status = 2;
            return error.Fail;
        }
    }
    if (!flush) k.closeAll();
}
pub fn showRule(m: nl.Message, deleted: bool) void {
    const h = m.head(RuleInfo);
    const at = m.attrs(RuleInfo);
    const col = k.colorOf(h.family);
    k.begin('{', null);
    if (deleted) k.word("deleted", "Deleted ");
    k.num("priority", "{d}:\t", at.int(u32, 6) orelse 0);
    if (h.flags & 2 != 0) k.nothing("not", "not ");
    const full: u8 = if (h.family == AF.INET6) 128 else 32;
    k.text("from ", .{});
    if (at.get(2)) |s| {
        k.paint(col, "src", "{s}", k.hostText(h.family, s));
        if (h.src != full) k.num("srclen", "/{d} ", h.src) else k.text(" ", .{});
    } else if (h.src != 0) {
        k.str("src", "{s}", "0");
        k.num("srclen", "/{d} ", h.src);
    } else k.str("src", "{s} ", "all");
    if (at.get(1)) |s| {
        k.text("to ", .{});
        k.paint(col, "dst", "{s}", k.hostText(h.family, s));
        if (h.dst != full) k.num("dstlen", "/{d} ", h.dst) else k.text(" ", .{});
    } else if (h.dst != 0) {
        k.str("dst", "to {s}", "0");
        k.num("dstlen", "/{d} ", h.dst);
    }
    if (h.tos != 0) k.str("tos", "tos {s} ", k.nameOf(.field, h.tos));
    const mark = at.int(u32, 10) orelse 0;
    const mask = at.int(u32, 16);
    if (mark != 0 or mask != null and mask.? != 0) {
        k.str("fwmark", "fwmark {s}", k.print("0x{x}", .{mark}));
        if (mask) |x| if (x != 0xffffffff) k.str("fwmask", "/{s}", k.print("0x{x}", .{x}));
        k.text(" ", .{});
    }
    if (at.str(3)) |n| {
        k.str("iif", "iif {s} ", n);
        if (h.flags & 8 != 0) k.nothing("iif_detached", "[detached] ");
    }
    if (at.str(17)) |n| {
        k.str("oif", "oif {s} ", n);
        if (h.flags & 16 != 0) k.nothing("oif_detached", "[detached] ");
    }
    if (at.int(u8, 19)) |x| if (x != 0) k.nothing("l3mdev", "lookup [l3mdev-table] ");
    if (at.int([2]u32, 20)) |x| {
        k.num("uid_start", "uidrange {d}", x[0]);
        k.num("uid_end", "-{d} ", x[1]);
    }
    if (at.int(u8, 22)) |x| k.str("ipproto", "ipproto {s} ", protocolName(x));
    inline for (.{ .{ "sport", 23 }, .{ "dport", 24 } }) |p| if (at.int(Range, p[1])) |x| {
        if (x.from == x.to) k.num(p[0], p[0] ++ " {d} ", x.from) else {
            k.num(p[0] ++ "_start", p[0] ++ " {d}", x.from);
            k.num(p[0] ++ "_end", "-{d} ", x.to);
        }
    };
    const table = at.int(u32, 15) orelse h.table;
    if (table != 0) {
        k.str("table", "lookup {s} ", k.nameOf(.table, table));
        if (at.int(i32, 14)) |x| if (x != -1) k.num("suppress_prefixlen", "suppress_prefixlength {d} ", x);
        if (at.int(i32, 13)) |x| if (x != -1) k.str("suppress_ifgroup", "suppress_ifgroup {s} ", k.nameOf(.group, @bitCast(x)));
    }
    if (at.int(u32, 11)) |x| if (x != 0) realmText(x);
    switch (h.action) {
        1 => {},
        2 => {
            k.str("action", "{s}", "goto");
            if (at.int(u32, 4)) |x| k.num("goto", " {d} ", x) else k.text(" none ", .{});
            if (h.flags & 4 != 0) k.nothing("unresolved", "[unresolved] ");
        },
        3 => k.nothing("nop", "nop "),
        6...8 => k.str("action", "{s} ", types[h.action]),
        else => k.str("to", "{s} ", k.print("{d}", .{h.action})),
    }
    if (at.int(u8, 21)) |x| if ((x != 2 and x != 0) or k.details) k.str("protocol", "proto {s} ", k.nameOf(.protocol, x));
    k.text("\n", .{});
    k.finish('}');
}
fn rangeOf(a: *Args, comptime T: type, comptime what: []const u8) Fail![2]T {
    const s = try a.need();
    const dash = std.mem.indexOfScalar(u8, s, '-');
    const low = k.parseNumber(T, s[0 .. dash orelse s.len]) orelse return k.wrong(s, "invalid \"" ++ what ++ "\"");
    const high = if (dash) |i| k.parseNumber(T, s[i + 1 ..]) orelse return k.wrong(s, "invalid \"" ++ what ++ "\"") else low;
    return .{ low, high };
}
fn editRule(a: *Args, kind: u16, flags: u16) Fail!void {
    var h = std.mem.zeroes(RuleInfo);
    h.family = k.family;
    if (kind == 32) h.action = 1;
    var r = nl.Request.init(kind, flags, h);
    var table: ?u32 = null;
    var l3 = false;
    var some = false;
    while (a.next()) |w| {
        some = true;
        if (same(w, "not")) h.flags |= 2 else if (same(w, "from") or same(w, "to")) {
            const p = try k.needPrefix(try a.need(), h.family);
            if (h.family == 0) h.family = p.fam;
            const source = w[0] == 'f';
            if (!p.any) r.put(if (source) 2 else 1, p.slice());
            if (source) h.src = if (p.any) 0 else p.len else h.dst = if (p.any) 0 else p.len;
        } else if (same(w, "preference") or same(w, "pref") or same(w, "order") or same(w, "priority") or same(w, "prio")) r.int(u32, 6, try a.number(u32, "preference")) else if (same(w, "tos") or same(w, "dsfield")) {
            const s = try a.need();
            h.tos = @truncate(k.numberOf(.field, s) orelse return k.wrong(s, "TOS value is invalid"));
        } else if (same(w, "fwmark")) {
            const s = try a.need();
            const slash = std.mem.indexOfScalar(u8, s, '/');
            r.int(u32, 10, k.parseNumber(u32, s[0 .. slash orelse s.len]) orelse return k.wrong(s, "fwmark value is invalid"));
            if (slash) |i| r.int(u32, 16, k.parseNumber(u32, s[i + 1 ..]) orelse return k.wrong(s, "fwmask value is invalid"));
        } else if (same(w, "realms")) r.int(u32, 11, try realmOf(a)) else if (std.mem.startsWith(u8, "protocol", w) and w.len >= 5) r.int(u8, 21, @truncate(try protoOf(a))) else if (same(w, "table") or same(w, "lookup")) table = try tableOf(a) else if (same(w, "suppress_prefixlength") or same(w, "sup_pl")) r.int(u32, 14, try a.number(u32, "suppress_prefixlength")) else if (same(w, "suppress_ifgroup") or same(w, "sup_group")) {
            const s = try a.need();
            r.int(u32, 13, k.numberOf(.group, s) orelse return k.wrong(s, "Invalid \"suppress_ifgroup\" value"));
        } else if (same(w, "dev") or same(w, "iif")) r.str(3, try a.need()) else if (same(w, "oif")) r.str(17, try a.need()) else if (same(w, "l3mdev")) {
            r.int(u8, 19, 1);
            l3 = true;
        } else if (same(w, "uidrange")) r.int([2]u32, 20, try rangeOf(a, u32, "uid range")) else if (same(w, "ipproto")) {
            const s = try a.need();
            r.int(u8, 22, protocolNumber(s) orelse return k.wrong(s, "Invalid \"ipproto\" value"));
        } else if (same(w, "sport")) r.int([2]u16, 23, try rangeOf(a, u16, "port range")) else if (same(w, "dport")) r.int([2]u16, 24, try rangeOf(a, u16, "port range")) else {
            var s = w;
            if (same(s, "type")) s = try a.need();
            if (same(s, "help")) return ip.usage(rule_usage);
            if (same(s, "goto")) {
                r.int(u32, 4, try a.number(u32, "target"));
                h.action = 2;
            } else if (same(s, "nop")) h.action = 3 else h.action = typeOf(s) orelse return k.fail(255, "Failed to parse rule type", .{});
        }
    }
    if (!some and kind == 33) return k.fail(1, "\"ip rule del\" requires arguments.", .{});
    if (l3 and table != null) return k.fail(255, "table can not be specified for l3mdev rules", .{});
    if (h.family == 0) h.family = AF.INET;
    if (table == null and kind == 32 and h.action == 1 and !l3) table = 254;
    if (table) |t| {
        h.table = if (t < 256) @intCast(t) else 0;
        if (t >= 256) r.int(u32, 15, t);
    }
    r.body(RuleInfo).* = h;
    return ip.change(&r);
}
