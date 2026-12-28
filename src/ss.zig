// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// ss - iproute2 compatible: sockets of the kernel, asked for by netlink (sock_diag) with /proc/net as a fallback
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const nl = @import("netlink.zig");
const k = @import("ipcommon.zig");
const spaces = @import("ipnetns.zig");
const inet = @import("inet.zig");
const dns = @import("nettools2.zig");
const same = u.same;
const AF = linux.AF;
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("fnmatch.h");
});

const usage =
    \\Usage: ss [ OPTIONS ]
    \\       ss [ OPTIONS ] [ FILTER ]
    \\   -h, --help          this message
    \\   -V, --version       output version information
    \\   -n, --numeric       don't resolve service names
    \\   -r, --resolve       resolve host names
    \\   -a, --all           display all sockets
    \\   -l, --listening     display listening sockets
    \\   -B, --bound-inactive display TCP bound but inactive sockets
    \\   -o, --options       show timer information
    \\   -e, --extended      show detailed socket information
    \\   -m, --memory        show socket memory usage
    \\   -p, --processes     show process using socket
    \\   -T, --threads       show thread using socket
    \\   -i, --info          show internal TCP information
    \\   -s, --summary       show socket usage summary
    \\       --tos           show tos and priority information
    \\       --cgroup        show cgroup information
    \\   -N, --net           switch to the specified network namespace name
    \\
    \\   -4, --ipv4          display only IP version 4 sockets
    \\   -6, --ipv6          display only IP version 6 sockets
    \\   -0, --packet        display PACKET sockets
    \\   -t, --tcp           display only TCP sockets
    \\   -M, --mptcp         display only MPTCP sockets
    \\   -S, --sctp          display only SCTP sockets
    \\   -u, --udp           display only UDP sockets
    \\   -d, --dccp          display only DCCP sockets
    \\   -w, --raw           display only RAW sockets
    \\   -x, --unix          display only Unix domain sockets
    \\   -f, --family=FAMILY display sockets of type FAMILY
    \\       FAMILY := {inet|inet6|link|unix|netlink|help}
    \\
    \\   -K, --kill          forcibly close sockets, display what was closed
    \\   -H, --no-header     Suppress header line
    \\   -Q, --no-queues     Suppress sending and receiving queue columns
    \\   -O, --oneline       socket's data printed on a single line
    \\       --inet-sockopt  show various inet socket options
    \\
    \\   -A, --query=QUERY, --socket=QUERY
    \\       QUERY := {all|inet|tcp|mptcp|udp|raw|unix|unix_dgram|unix_stream|unix_seqpacket|packet|packet_raw|packet_dgram|netlink|dccp|sctp}
    \\
    \\   -F, --filter=FILE   read filter information from FILE
    \\       FILTER := [ state STATE-FILTER ] [ EXPRESSION ]
    \\       STATE-FILTER := {all|connected|synchronized|bucket|big|TCP-STATES}
    \\         TCP-STATES := {established|syn-sent|syn-recv|fin-wait-{1,2}|time-wait|closed|close-wait|last-ack|listening|closing}
    \\          connected := {established|syn-sent|syn-recv|fin-wait-{1,2}|time-wait|close-wait|last-ack|closing}
    \\       synchronized := {established|syn-recv|fin-wait-{1,2}|time-wait|close-wait|last-ack|closing}
    \\             bucket := {syn-recv|time-wait}
    \\                big := {established|syn-sent|fin-wait-{1,2}|closed|close-wait|last-ack|listening|closing}
    \\       EXPRESSION := dst HOST[/BITS][:PORT] | src ... | dport OP PORT | sport OP PORT | dev NAME | fwmark MARK[/MASK]
    \\                     | cgroup PATH | autobound, combined by "and", "or", "not" and parentheses
    \\
;

// ---------------------------------------------------------------- states and kinds
const Kind = enum(u5) { netlink, packet_raw, packet_dgram, unix_stream, unix_dgram, unix_seqpacket, raw, udp, sctp, dccp, tcp, mptcp };
const kind_names = [_][]const u8{ "nl", "p_raw", "p_dgr", "u_str", "u_dgr", "u_seq", "raw", "udp", "sctp", "dccp", "tcp", "mptcp" };
const Kinds = std.EnumSet(Kind);
const inet_kinds = [_]Kind{ .raw, .udp, .sctp, .dccp, .tcp, .mptcp };
const packet_kinds = [_]Kind{ .packet_raw, .packet_dgram };
const unix_kinds = [_]Kind{ .unix_stream, .unix_dgram, .unix_seqpacket };

const established = 1;
const closed = 7;
const listening = 10;
const state_names = [_][]const u8{ "UNKNOWN", "ESTAB", "SYN-SENT", "SYN-RECV", "FIN-WAIT-1", "FIN-WAIT-2", "TIME-WAIT", "UNCONN", "CLOSE-WAIT", "LAST-ACK", "LISTEN", "CLOSING", "SYN-RECV", "UNCONN" };
const long_states = [_][]const u8{ "", "established", "syn-sent", "syn-recv", "fin-wait-1", "fin-wait-2", "time-wait", "unconnected", "close-wait", "last-ack", "listening", "closing", "", "bound-inactive" };
fn bit(state: u5) u32 {
    return @as(u32, 1) << state;
}
const all_states: u32 = 0xfff;
const connected: u32 = all_states & ~(bit(listening) | bit(closed) | bit(6) | bit(3));

fn defaultStates(kind: Kind) u32 {
    return switch (kind) {
        .tcp, .dccp, .sctp, .mptcp, .unix_stream, .unix_dgram, .unix_seqpacket => connected,
        .udp, .raw => bit(established),
        else => bit(closed),
    };
}
fn statesOf(name: []const u8) ?u32 {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "close") or eq(name, "closed")) return bit(closed);
    if (eq(name, "syn-rcv")) return bit(3);
    if (eq(name, "all")) return all_states;
    if (eq(name, "connected")) return all_states & ~(bit(closed) | bit(listening));
    if (eq(name, "synchronized")) return all_states & ~(bit(closed) | bit(listening) | bit(2));
    if (eq(name, "bucket")) return bit(3) | bit(6);
    if (eq(name, "big")) return all_states & ~(bit(3) | bit(6));
    for (long_states, 0..) |s, i| if (s.len > 0 and eq(name, s)) return bit(@intCast(i));
    return null;
}

// ---------------------------------------------------------------- options
const Options = struct {
    numeric: bool = false,
    resolve: bool = false,
    timers: bool = false,
    extended: bool = false,
    memory: bool = false,
    processes: bool = false,
    threads: bool = false,
    info: bool = false,
    summary: bool = false,
    tos: bool = false,
    cgroup: bool = false,
    sockopt: bool = false,
    kill: bool = false,
    no_header: bool = false,
    no_queues: bool = false,
    oneline: bool = false,
};
var opt: Options = .{};
var kinds: Kinds = .empty;
var only: u8 = 0; // address family, 0 = both
var states: u32 = 0;
var condition: ?*const Condition = null;

const Long = struct { []const u8, u8 };
const with_value = "fANFD";
const longs = [_]Long{ .{ "numeric", 'n' }, .{ "resolve", 'r' }, .{ "options", 'o' }, .{ "extended", 'e' }, .{ "events", 'E' }, .{ "memory", 'm' }, .{ "info", 'i' }, .{ "processes", 'p' }, .{ "threads", 'T' }, .{ "bpf", 'b' }, .{ "dccp", 'd' }, .{ "tcp", 't' }, .{ "sctp", 'S' }, .{ "udp", 'u' }, .{ "raw", 'w' }, .{ "unix", 'x' }, .{ "tipc", 1 }, .{ "vsock", 1 }, .{ "xdp", 1 }, .{ "all", 'a' }, .{ "listening", 'l' }, .{ "bound-inactive", 'B' }, .{ "ipv4", '4' }, .{ "ipv6", '6' }, .{ "packet", '0' }, .{ "family", 'f' }, .{ "socket", 'A' }, .{ "query", 'A' }, .{ "summary", 's' }, .{ "diag", 'D' }, .{ "filter", 'F' }, .{ "version", 'V' }, .{ "help", 'h' }, .{ "context", 'Z' }, .{ "contexts", 'z' }, .{ "net", 'N' }, .{ "tos", 2 }, .{ "cgroup", 3 }, .{ "kill", 'K' }, .{ "no-header", 'H' }, .{ "no-queues", 'Q' }, .{ "inet-sockopt", 4 }, .{ "oneline", 'O' }, .{ "mptcp", 'M' } };

fn wrong(comptime fmt: []const u8, args: anytype) error{Stop}!noreturn {
    u.errf(fmt ++ "\n", args);
    status = 255;
    return error.Stop;
}
fn wrongUse(comptime fmt: []const u8, args: anytype) error{Stop}!noreturn {
    u.errf(fmt ++ "\n", args);
    u.err(usage);
    status = 255;
    return error.Stop;
}
fn wrongFilter(comptime fmt: []const u8, args: anytype) error{Stop}!noreturn {
    wrong(fmt, args) catch {};
    status = 1;
    return error.Stop;
}
const Stop = error{Stop};
var status: u8 = 0;

const Family = enum { any, inet, inet6, unix, link, netlink };
var family: Family = .any;
var chosen = false; // the user has named a kind or a family
var asked_states: u32 = 0;
var queried = false;

fn choose(list: []const Kind) void {
    for (list) |x| {
        kinds.insert(x);
        states |= defaultStates(x);
    }
    chosen = true;
}
fn chooseFamily(f: Family) void {
    family = f;
    chosen = true;
    states |= switch (f) {
        .inet, .inet6, .unix => connected,
        .link, .netlink => bit(closed),
        .any => 0,
    };
}
fn query(list: []const u8) Stop!void {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |w0| {
        const out = std.mem.startsWith(u8, w0, "!");
        const w = if (out) w0[1..] else w0;
        const every = comptime std.enums.values(Kind);
        const set: []const Kind = if (same(w, "all")) every else if (same(w, "inet")) &inet_kinds else if (same(w, "unix") or same(w, "u")) &unix_kinds else if (same(w, "packet") or same(w, "p")) &packet_kinds else blk: {
            const others = [_]struct { []const u8, Kind }{ .{ "u_str", .unix_stream }, .{ "unix_st", .unix_stream }, .{ "u_dgr", .unix_dgram }, .{ "unix_dgr", .unix_dgram }, .{ "u_seq", .unix_seqpacket }, .{ "unix_seq", .unix_seqpacket }, .{ "p_raw", .packet_raw }, .{ "p_dgr", .packet_dgram } };
            for (every) |*x| if (same(w, @tagName(x.*))) break :blk x[0..1];
            for (&others) |*x| if (same(w, x[0])) break :blk (&x[1])[0..1];
            if (same(w, "vsock") or same(w, "vsock_stream") or same(w, "vsock_dgram") or same(w, "tipc") or same(w, "xdp")) try wrong("ss: \"{s}\" sockets are not supported", .{w});
            try wrongUse("ss: \"{s}\" is illegal socket table id", .{w});
        };
        if (out) {
            for (set) |x| kinds.remove(x);
            chosen = true;
        } else choose(set);
    }
}

fn option(o: u8, value: []const u8) Stop!void {
    switch (o) {
        'n' => opt.numeric = true,
        'r' => opt.resolve = true,
        'o', 'b' => opt.timers = true,
        'e' => {
            opt.timers = true;
            opt.extended = true;
        },
        'm' => opt.memory = true,
        'i' => opt.info = true,
        'p' => opt.processes = true,
        'T' => opt.threads = true,
        't' => choose(&.{.tcp}),
        'u' => choose(&.{.udp}),
        'w' => choose(&.{.raw}),
        'd' => choose(&.{.dccp}),
        'S' => choose(&.{.sctp}),
        'M' => choose(&.{.mptcp}),
        'x' => {
            choose(&unix_kinds);
            family = .unix;
        },
        '0' => {
            choose(&packet_kinds);
            family = .link;
        },
        '4' => chooseFamily(.inet),
        '6' => chooseFamily(.inet6),
        'f' => {
            if (same(value, "help")) {
                u.out(usage);
                return error.Stop;
            }
            const names = [_]struct { []const u8, Family }{ .{ "inet", .inet }, .{ "inet6", .inet6 }, .{ "unix", .unix }, .{ "link", .link }, .{ "netlink", .netlink } };
            for (names) |x| {
                if (same(value, x[0])) break chooseFamily(x[1]);
            } else try wrongUse("ss: \"{s}\" is invalid family", .{value});
        },
        'A' => {
            if (!queried) {
                kinds = .empty;
                if (asked_states == 0) asked_states = connected;
            }
            queried = true;
            try query(value);
        },
        'a' => asked_states = all_states,
        'l' => asked_states = bit(listening) | bit(closed),
        'B' => asked_states = bit(13),
        's' => opt.summary = true,
        'K' => opt.kill = true,
        'H' => opt.no_header = true,
        'Q' => opt.no_queues = true,
        'O' => opt.oneline = true,
        'N' => spaces.enter(value) catch {
            status = k.status;
            return error.Stop;
        },
        'F' => {
            const d = k.contents(if (same(value, "-")) "/dev/stdin" else value) orelse try wrong("fopen filter file: {s}", .{u.strerr(.NOENT)});
            words.append(d);
        },
        2 => opt.tos = true,
        3 => opt.cgroup = true,
        4 => opt.sockopt = true,
        'V' => {
            u.out("ss utility, cmdbox (iproute2 compatible)\n");
            return error.Stop;
        },
        'h' => {
            u.out(usage);
            return error.Stop;
        },
        'Z', 'z' => try wrong("ss: SELinux is not enabled.", .{}),
        'E', 'D', 1 => try wrong("ss: this option is not supported", .{}),
        else => unreachable,
    }
}
const letters = "nroebmipTtuwdSMx046fAalBsKHQONFVhZzED";

const words = struct {
    var text: u.Vec(u8) = undefined;
    fn append(s: []const u8) void {
        if (text.items.len > 0) text.push(' ');
        text.pushSlice(s);
    }
};

pub fn run(args: []const []const u8) u8 {
    words.text = .init(u.alloc);
    work(args) catch {};
    return status;
}
fn work(args: []const []const u8) Stop!void {
    var plain = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (same(a, "--")) {
            for (args[i + 1 ..]) |x| plain.push(x);
            break;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[2 .. eq orelse a.len];
            var found: ?Long = null;
            var many = false;
            for (longs) |l| if (std.mem.startsWith(u8, l[0], name)) {
                if (l[0].len == name.len) {
                    found = l;
                    many = false;
                    break;
                }
                if (found) |f| many = many or f[1] != l[1];
                found = l;
            };
            const l = found orelse try wrongUse("ss: unrecognized option '--{s}'", .{name});
            if (many) try wrongUse("ss: option '--{s}' is ambiguous", .{name});
            const wants = std.mem.indexOfScalar(u8, with_value, l[1]) != null;
            if (!wants and eq != null) try wrongUse("ss: option '--{s}' doesn't allow an argument", .{l[0]});
            var value: []const u8 = if (eq) |e| a[e + 1 ..] else "";
            if (wants and eq == null) {
                i += 1;
                if (i >= args.len) try wrongUse("ss: option '--{s}' requires an argument", .{l[0]});
                value = args[i];
            }
            try option(l[1], value);
        } else if (a.len > 1 and a[0] == '-') {
            var j: usize = 1;
            while (j < a.len) : (j += 1) {
                if (std.mem.indexOfScalar(u8, letters, a[j]) == null) try wrongUse("ss: invalid option -- '{c}'", .{a[j]});
                if (std.mem.indexOfScalar(u8, with_value, a[j]) != null) {
                    var value = a[j + 1 ..];
                    if (value.len == 0) {
                        i += 1;
                        if (i >= args.len) try wrongUse("ss: option requires an argument -- '{c}'", .{a[j]});
                        value = args[i];
                    }
                    try option(a[j], value);
                    break;
                }
                try option(a[j], "");
            }
        } else plain.push(a);
    }
    if (opt.summary) {
        summary();
        if (!chosen and asked_states == 0 and plain.items.len == 0) return;
    }
    if (!chosen) {
        if (asked_states == 0) asked_states = connected;
        kinds = .full;
    }
    if (asked_states != 0) states = asked_states;
    if (kinds.count() == 0) for (switch (family) {
        .inet, .inet6 => &inet_kinds,
        .unix => &unix_kinds,
        .link => &packet_kinds,
        .netlink => @as([]const Kind, &.{.netlink}),
        .any => &.{},
    }) |x| kinds.insert(x);
    if (kinds.count() == 0) try wrong("ss: no socket tables to show with such filter.", .{});
    only = switch (family) {
        .inet => AF.INET,
        .inet6 => AF.INET6,
        else => 0,
    };

    // state NAME, exclude NAME, then the expression
    var at: usize = 0;
    var named = false;
    while (at < plain.items.len) : (at += 2) {
        const w = plain.items[at];
        const out = same(w, "exclude") or same(w, "excl");
        if (!out and !same(w, "state")) break;
        if (at + 1 >= plain.items.len) try wrong("Command line is not complete. Try option \"help\"", .{});
        const s = statesOf(plain.items[at + 1]) orelse try wrong("ss: wrong state name: {s}", .{plain.items[at + 1]});
        if (!named) states = if (out) all_states else 0;
        named = true;
        if (out) states &= ~s else states |= s;
    }
    for (plain.items[@min(at, plain.items.len)..]) |w| words.append(w);
    if (std.mem.trim(u8, words.text.items, " \t\n").len > 0) {
        var p = Parser{ .text = words.text.items };
        condition = try p.list();
        if (p.word() != null) try p.syntax();
    }

    hidden[@intFromEnum(Column.netid)] = kinds.count() == 1;
    hidden[@intFromEnum(Column.state)] = @popCount(states) == 1;
    hidden[@intFromEnum(Column.received)] = opt.no_queues;
    hidden[@intFromEnum(Column.sending)] = opt.no_queues;
    hidden[@intFromEnum(Column.process)] = !opt.processes;
    if (opt.processes) users.scan();
    if (!opt.no_header) {
        row = .{ "Netid", "State", "Recv-Q", "Send-Q", "Local Address:", "Port", "Peer Address:", "Port", "Process", "" };
        endRow();
    }
    if (kinds.contains(.netlink)) netlinkSockets();
    if (kinds.contains(.packet_raw) or kinds.contains(.packet_dgram)) packetSockets();
    if (kinds.contains(.unix_stream) or kinds.contains(.unix_dgram) or kinds.contains(.unix_seqpacket)) unixSockets();
    for (inet_kinds) |x| if (kinds.contains(x)) inetSockets(x);
    show();
}

// ---------------------------------------------------------------- the table
const Column = enum { netid, state, received, sending, local, local_port, peer, peer_port, process, more };
const columns = std.enums.values(Column).len;
var hidden: [columns]bool = @splat(false);
var row: [columns][]const u8 = @splat("");
var rows: ?u.Vec([columns][]const u8) = null;
var ext: ?u.Vec(u8) = null; // the last column of this row

fn endRow() void {
    if (rows == null) rows = .init(u.alloc);
    if (ext) |e| {
        row[columns - 1] = e.items;
        ext = null;
    }
    rows.?.push(row);
    row = @splat("");
}
fn more(comptime fmt: []const u8, args: anytype) void {
    if (ext == null) ext = .init(u.alloc);
    ext.?.pushSlice(k.print(fmt, args));
}
fn show() void {
    const list = (rows orelse return).items;
    var width: [columns]usize = @splat(0);
    for (list) |r| for (r, 0..) |x, i| {
        if (!hidden[i]) width[i] = @max(width[i], x.len);
    };
    var gap: [columns]usize = undefined;
    for (&gap, 0..) |*g, i| g.* = switch (@as(Column, @enumFromInt(i))) {
        .state, .received, .sending, .local, .peer => 1,
        else => 0,
    };
    var started = false;
    for (&width, gap) |*w, g| if (w.* > 0) {
        if (started) w.* += g;
        started = true;
    };
    if (screenWidth()) |screen| spread(&width, screen);
    var last: usize = 0;
    for (width, 0..) |w, i| if (w > 0) {
        last = i;
    };
    for (list) |r| {
        started = false;
        for (r, 0..) |x, i| {
            if (width[i] == 0) continue;
            const used = x.len + if (started) gap[i] else 0;
            if (started and gap[i] > 0) u.out(" ");
            started = true;
            const pad = width[i] -| used;
            const right = i == @intFromEnum(Column.local) or i == @intFromEnum(Column.peer);
            if (right) spacesOut(pad);
            u.out(x);
            if (!right) spacesOut(pad);
        }
        u.out("\n");
    }
}
fn spacesOut(n: usize) void {
    var left = n;
    const blank: [64]u8 = @splat(' ');
    while (left > 0) {
        const now = @min(left, blank.len);
        u.out(blank[0..now]);
        left -= now;
    }
}
fn screenWidth() ?usize {
    if (u.getEnv("COLUMNS")) |t| if (number(usize, t) > 0) return number(usize, t);
    if (!u.isTty(1)) return null;
    var w: std.posix.winsize = undefined;
    if (!u.ok(linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&w))) or w.col == 0) return null;
    return w.col;
}
/// Use the whole width of a terminal: the columns of every line share what is left.
fn spread(width: *[columns]usize, screen: usize) void {
    for (width) |*w| w.* = @min(w.*, screen);
    var from: usize = 0; // first column of the line
    var i: usize = 0;
    var len: usize = 0;
    var n: usize = 0;
    while (i < columns) : (i += 1) {
        if (width[i] == 0) continue;
        n += 1;
        len += width[i];
        const last = for (width[i + 1 ..]) |w| {
            if (w > 0) break false;
        } else true;
        if (!last and len < screen) continue;
        if (len != screen) {
            if (len > screen) {
                len -= width[i];
                n -= 1;
                i -= 1;
            }
            const pad = screen - len;
            var rest = pad % n;
            var j = i + 1;
            while (j > from) {
                j -= 1;
                if (width[j] == 0) continue;
                width[j] += pad / n;
                if (rest > 0) {
                    width[j] += 1;
                    rest -= 1;
                }
            }
        }
        from = i + 1;
        len = 0;
        n = 0;
    }
}

// ---------------------------------------------------------------- which process has it
const users = struct {
    const User = struct { next: ?*User, name: []const u8, pid: []const u8, tid: []const u8, fd: []const u8 };
    var map: std.AutoHashMapUnmanaged(u64, *User) = .empty;

    fn numbers(path: []const u8) []const u.DirEnt {
        var l = u.Vec(u.DirEnt).init(u.alloc);
        _ = u.listDirRaw(path, &l);
        var n: usize = 0;
        for (l.items) |e| if (std.ascii.isDigit(e.name[0])) {
            l.items[n] = e;
            n += 1;
        };
        return l.items[0..n];
    }
    fn scan() void {
        for (numbers("/proc")) |p| if (opt.threads) {
            const dir = k.print("/proc/{s}/task", .{p.name});
            for (numbers(dir)) |t| process(k.print("{s}/{s}", .{ dir, t.name }), p.name, t.name);
        } else process(k.print("/proc/{s}", .{p.name}), p.name, "");
    }
    fn process(dir: []const u8, pid: []const u8, tid: []const u8) void {
        var name: ?[]const u8 = null;
        const fds = k.print("{s}/fd", .{dir});
        for (numbers(fds)) |f| {
            var b: [64]u8 = undefined;
            const n = linux.readlink(u.zstr(k.print("{s}/{s}", .{ fds, f.name })), &b, b.len);
            if (!u.ok(n)) continue;
            const l = b[0..n];
            if (!std.mem.startsWith(u8, l, "socket:[")) continue;
            const ino = std.fmt.parseInt(u64, l[8 .. l.len - 1], 10) catch continue;
            if (name == null) name = processName(dir);
            const slot = map.getOrPut(u.alloc, ino) catch @panic("out of memory");
            const user = u.alloc.create(User) catch @panic("out of memory");
            user.* = .{ .next = if (slot.found_existing) slot.value_ptr.* else null, .name = name.?, .pid = pid, .tid = tid, .fd = f.name };
            slot.value_ptr.* = user;
        }
    }
    fn text(ino: u64) []const u8 {
        if (!opt.processes or ino == 0) return "";
        var o = u.Vec(u8).init(u.alloc);
        var it: ?*User = map.get(ino) orelse return "";
        o.pushSlice(" users:(");
        while (it) |x| : (it = x.next) {
            o.pushSlice(k.print("(\"{s}\",pid={s},", .{ x.name, x.pid }));
            if (opt.threads) o.pushSlice(k.print("tid={s},", .{x.tid}));
            o.pushSlice(k.print("fd={s})", .{x.fd}));
            if (x.next != null) o.push(',');
        }
        o.push(')');
        return o.items;
    }
};
fn processName(dir: []const u8) []const u8 {
    const d = k.contents(k.print("{s}/stat", .{dir})) orelse return "";
    const from = std.mem.indexOfScalar(u8, d, '(') orelse return "";
    const to = std.mem.lastIndexOfScalar(u8, d, ')') orelse return "";
    return if (to > from) d[from + 1 .. to] else "";
}

// ---------------------------------------------------------------- one socket
const Address = struct { v6: bool = false, bytes: [16]u8 = @splat(0) };
const Socket = struct {
    kind: Kind,
    state: u5 = closed,
    received: u64 = 0,
    sending: u64 = 0,
    local: Address = .{},
    peer: Address = .{},
    lport: u32 = 0,
    rport: u32 = 0,
    interface: u32 = 0,
    v6only: ?u8 = null,
    ino: u64 = 0,
    uid: u32 = 0,
    id: u64 = 0,
    mark: u32 = 0,
    cgroup: ?u64 = null,
    name: []const u8 = "", // of a Unix socket; the address column of others
    peer_name: []const u8 = "",
};

fn queue(n: u64) []const u8 {
    return k.print("{d:<6}", .{n});
}
fn put(s: *const Socket, addr: []const u8, port: []const u8, peer: []const u8, peer_port: []const u8) void {
    row[0] = kind_names[@intFromEnum(s.kind)];
    row[1] = state_names[@min(s.state, state_names.len - 1)];
    row[2] = queue(s.received);
    row[3] = queue(s.sending);
    row[4] = addr;
    row[5] = port;
    row[6] = peer;
    row[7] = peer_port;
    row[8] = users.text(s.ino);
}
fn details(s: *const Socket) void {
    if (s.uid != 0) more(" uid:{d}", .{s.uid});
    more(" ino:{d} sk:{x}", .{ s.ino, s.id });
    if (s.mark != 0) more(" fwmark:0x{x}", .{s.mark});
    if (s.cgroup) |g| more(" cgroup:{s}", .{cgroups.path(g)});
}
fn shutdown(mask: u8) void {
    more(" {c}-{c}", .{ @as(u8, if (mask & 1 != 0) '-' else '<'), @as(u8, if (mask & 2 != 0) '-' else '>') });
}
fn memory(d: []const u8) void {
    const w = struct {
        fn at(x: []const u8, i: usize) u32 {
            return if (x.len >= i * 4 + 4) @bitCast(x[i * 4 ..][0..4].*) else 0;
        }
    }.at;
    more(" skmem:(r{d},rb{d},t{d},tb{d},f{d},w{d},o{d}", .{ w(d, 0), w(d, 1), w(d, 2), w(d, 3), w(d, 4), w(d, 5), w(d, 6) });
    if (d.len >= 32) more(",bl{d}", .{w(d, 7)});
    if (d.len >= 36) more(",d{d}", .{w(d, 8)});
    more(")", .{});
}

/// The path of a cgroup by its number, which is the inode of its directory.
const cgroups = struct {
    var map: ?std.AutoHashMapUnmanaged(u64, []const u8) = null;
    fn path(id: u64) []const u8 {
        if (map == null) {
            map = .empty;
            var lines = std.mem.splitScalar(u8, k.contents("/proc/self/mounts") orelse "", '\n');
            while (lines.next()) |l| {
                var it = std.mem.splitScalar(u8, l, ' ');
                _ = it.next();
                const at = it.next() orelse continue;
                if (!same(it.next() orelse "", "cgroup2")) continue;
                walk(at, "/", 0);
                break;
            }
        }
        return map.?.get(id) orelse k.print("unreachable:{x}", .{id});
    }
    fn walk(root: []const u8, below: []const u8, depth: usize) void {
        const full = k.print("{s}{s}", .{ root, below });
        const st = u.stat(full, false) orelse return;
        map.?.put(u.alloc, st.ino, below) catch @panic("out of memory");
        if (depth > 32) return;
        var l = u.Vec(u.DirEnt).init(u.alloc);
        defer u.freeDir(&l);
        if (u.listDirRaw(full, &l)) for (l.items) |e| {
            if (e.typ != linux.DT.DIR or same(e.name, ".") or same(e.name, "..")) continue;
            walk(root, k.print("{s}{s}{s}", .{ below, @as([]const u8, if (below.len > 1) "/" else ""), e.name }), depth + 1);
        };
    }
};

// ---------------------------------------------------------------- TCP, UDP and the others over IP
const SockId = extern struct { sport: [2]u8, dport: [2]u8, src: [16]u8, dst: [16]u8, interface: u32, cookie: [2]u32 };
const DiagRequest = extern struct { family: u8, protocol: u8, ext: u8 = 0, pad: u8 = 0, states: u32, id: SockId = std.mem.zeroes(SockId) };
const DiagInfo = extern struct { family: u8, state: u8, timer: u8, retrans: u8, id: SockId, expires: u32, received: u32, sending: u32, uid: u32, ino: u32 };
const BY_FAMILY = 20;
const DESTROY = 21;

fn protocolOf(kind: Kind) u8 {
    return switch (kind) {
        .udp => 17,
        .raw, .mptcp => 255,
        .sctp => 132,
        .dccp => 33,
        else => 6,
    };
}
fn port16(p: [2]u8) u16 {
    return std.mem.readInt(u16, &p, .big);
}

fn inetSockets(kind: Kind) void {
    for ([_]u8{ AF.INET, AF.INET6 }) |f| {
        if (only != 0 and only != f) continue;
        ask(kind, f);
    }
}
fn request(kind: Kind, f: u8) nl.Request {
    var q = DiagRequest{ .family = f, .protocol = protocolOf(kind), .states = states };
    if (states & bit(3) != 0) q.states |= bit(12);
    if (opt.memory) q.ext |= 1 << 0 | 1 << 6;
    if (opt.info) q.ext |= 1 << 1 | 1 << 2 | 1 << 3;
    if (opt.tos) q.ext |= 1 << 4 | 1 << 5;
    if (opt.extended) q.ext |= 1 << 7;
    var r = nl.Request.init(BY_FAMILY, nl.F.dump, q);
    if (kind == .mptcp) r.int(u32, 2, 262);
    return r;
}
fn ask(kind: Kind, f: u8) void {
    if (condition) |x| x.prepare(kind, f);
    var s = nl.Socket.open(4, 0) orelse return fromProc(kind, f);
    defer s.close();
    var r = request(kind, f);
    if (!s.send(&r)) return fromProc(kind, f);
    var any = false;
    while (s.answer()) |m| if (m.kind == BY_FAMILY) {
        any = true;
        one(kind, m);
    };
    if (!any and s.problem != .SUCCESS) fromProc(kind, f);
}
fn address(f: u8, b: [16]u8) Address {
    var a = Address{ .v6 = f == AF.INET6, .bytes = b };
    if (!a.v6) @memset(a.bytes[4..], 0);
    return a;
}
fn one(kind: Kind, m: nl.Message) void {
    const d = m.head(DiagInfo);
    const at = m.attrs(DiagInfo);
    var s = Socket{ .kind = kind, .state = @truncate(d.state), .received = d.received, .sending = d.sending, .local = address(d.family, d.id.src), .peer = address(d.family, d.id.dst), .lport = port16(d.id.sport), .rport = port16(d.id.dport), .interface = d.id.interface, .v6only = at.int(u8, 11), .ino = d.ino, .uid = d.uid, .id = @as(u64, d.id.cookie[1]) << 32 | d.id.cookie[0], .mark = at.int(u32, 15) orelse 0, .cgroup = at.int(u64, 21) };
    if (states & bit(s.state) == 0 and s.state != 12) return;
    if (condition) |x| if (!x.holds(&s)) return;
    if (opt.kill and !kill(kind, d)) return;
    inetRow(&s);
    if (opt.timers and d.timer != 0) {
        const names = [_][]const u8{ "off", "on", "keepalive", "timewait", "persist", "unknown" };
        more(" timer:({s},{s},{d})", .{ names[@min(d.timer, 5)], duration(d.expires), d.retrans });
    }
    if (opt.extended) {
        details(&s);
        if (s.v6only) |x| if (s.local.v6) more(" v6only:{d}", .{x});
        if (at.int(u8, 8)) |x| shutdown(x);
    }
    if (opt.tos) {
        inline for (.{ .{ 5, "tos", u8 }, .{ 6, "tclass", u8 }, .{ 17, "class_id", u32 } }) |p| {
            if (at.int(p[2], p[0])) |x| more(" " ++ p[1] ++ ":{s}{x}", .{ @as([]const u8, if (x != 0) "0x" else ""), x });
        }
    }
    if (opt.cgroup and !opt.extended) if (s.cgroup) |g| more(" cgroup:{s}", .{cgroups.path(g)});
    if (opt.sockopt) if (at.get(22)) |x| {
        more("{s}inet-sockopt: (", .{@as([]const u8, if (opt.oneline) " " else "\n\t")});
        const names = [_][]const u8{ "recverr", "is_icsk", "freebind", "hdrincl", "mc_loop", "transparent", "mc_all", "nodefrag", "bind_addr_no_port", "recverr_rfc4884", "defer_connect" };
        for (names, 0..) |n, i| if (i / 8 < x.len and x[i / 8] >> @intCast(i % 8) & 1 != 0) more(" {s}", .{n});
        more(")", .{});
    };
    if (opt.memory or opt.info and kind != .udp) {
        if (!opt.oneline) more("\n\t", .{});
        if (opt.memory) if (at.get(7)) |x| memory(x) else if (at.get(1)) |x| if (x.len >= 16) {
            const v: [4]u32 = @bitCast(x[0..16].*);
            more(" mem:(r{d},w{d},f{d},t{d})", .{ v[0], v[1], v[2], v[3] });
        };
        if (opt.info) information(at, s.state);
    }
    endRow();
}
fn kill(kind: Kind, d: DiagInfo) bool {
    var s = nl.Socket.open(4, 0) orelse return false;
    defer s.close();
    var r = nl.Request.init(DESTROY, nl.F.ack, DiagRequest{ .family = d.family, .protocol = protocolOf(kind), .states = bit(@truncate(d.state)), .id = d.id });
    if (s.send(&r)) while (s.answer()) |_| {};
    switch (s.problem) {
        .SUCCESS => return true,
        .OPNOTSUPP, .NOENT => {},
        else => |e| {
            u.errf("SOCK_DESTROY answers: {s}\n", .{u.strerr(e)});
            status = 255;
        },
    }
    return false;
}
fn inetRow(s: *const Socket) void {
    put(s, host(s.local, s.v6only, s.interface), service(s.kind, s.lport), host(s.peer, s.v6only, 0), service(s.kind, s.rport));
}
fn host(a: Address, v6only: ?u8, interface: u32) []const u8 {
    const zero = std.mem.allEqual(u8, &a.bytes, 0);
    var t: []const u8 = "";
    const full = inet.Addr{ .bytes = a.bytes, .v6 = a.v6 };
    if (a.v6 and zero and (v6only orelse 0) == 0) {
        t = "*";
    } else {
        t = full.text();
        if (opt.resolve and !zero) t = resolved(full) orelse t;
        if (std.mem.indexOfScalar(u8, t, ':') != null) t = k.print("[{s}]", .{t});
    }
    if (interface != 0) return k.print("{s}%{s}:", .{ t, k.device(interface) });
    return k.print("{s}:", .{t});
}
var known: ?std.AutoHashMapUnmanaged([17]u8, ?[]const u8) = null;
fn resolved(a: inet.Addr) ?[]const u8 {
    var x = a;
    if (a.v6 and mapped(a.bytes)) {
        x.v6 = false;
        x.bytes = @splat(0);
        x.bytes[0..4].* = a.bytes[12..16].*;
    }
    var key: [17]u8 = undefined;
    key[0..16].* = x.bytes;
    key[16] = @intFromBool(x.v6);
    if (known == null) known = .empty;
    const slot = known.?.getOrPut(u.alloc, key) catch @panic("out of memory");
    if (!slot.found_existing) slot.value_ptr.* = dns.reverseName(x);
    return slot.value_ptr.*;
}
fn mapped(b: [16]u8) bool {
    return std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff;
}

const services = struct {
    var udp: ?std.AutoHashMapUnmanaged(u32, []const u8) = null;
    var tcp: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var raw: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var low: u32 = 1024;
    var high: u32 = 4999;

    fn load() void {
        if (udp != null) return;
        udp = .empty;
        var it = std.mem.tokenizeAny(u8, k.contents("/proc/sys/net/ipv4/ip_local_port_range") orelse "", " \t\n");
        if (it.next()) |a| if (it.next()) |b| {
            low = k.parseNumber(u32, a) orelse low;
            high = k.parseNumber(u32, b) orelse high;
        };
        file("/etc/services", true);
        file("/etc/protocols", false);
    }
    fn file(path: []const u8, ports: bool) void {
        var lines = std.mem.splitScalar(u8, k.contents(path) orelse return, '\n');
        while (lines.next()) |l| {
            var w = std.mem.tokenizeAny(u8, std.mem.sliceTo(l, '#'), " \t\r");
            const name = w.next() orelse continue;
            const value = w.next() orelse continue;
            var p = std.mem.splitScalar(u8, value, '/');
            const n = std.fmt.parseInt(u32, p.first(), 10) catch continue;
            const map = if (!ports) &raw else if (p.next()) |x| (if (same(x, "tcp")) &tcp else if (same(x, "udp")) &udp.? else continue) else continue;
            const slot = map.getOrPut(u.alloc, n) catch @panic("out of memory");
            if (!slot.found_existing) slot.value_ptr.* = name;
        }
    }
    fn named(name: []const u8) ?u32 {
        load();
        for ([_]*std.AutoHashMapUnmanaged(u32, []const u8){ &tcp, &udp.? }) |m| {
            var it = m.iterator();
            while (it.next()) |e| if (same(e.value_ptr.*, name)) return e.key_ptr.*;
        }
        return null;
    }
};
fn service(kind: Kind, p: u32) []const u8 {
    if (p == 0) return "*";
    if (!opt.numeric) {
        services.load();
        if (kind == .raw) {
            if (services.raw.get(p)) |n| return n;
        } else if (p < services.low or p > services.high) {
            if ((if (kind == .udp) services.udp.? else services.tcp).get(p)) |n| return n;
        }
    }
    return k.print("{d}", .{p});
}
fn duration(ms: u32) []const u8 {
    var min = ms / 1000;
    var sec = min % 60;
    min /= 60;
    var msec = ms % 1000;
    var o = u.Vec(u8).init(u.alloc);
    if (min > 0) {
        msec = 0;
        o.pushSlice(k.print("{d}min", .{min}));
        if (min > 9) sec = 0;
    }
    if (sec > 0) {
        if (sec > 9) msec = 0;
        o.pushSlice(k.print("{d}{s}", .{ sec, @as([]const u8, if (msec > 0) "." else "sec") }));
    }
    if (msec > 0) o.pushSlice(k.print("{d:0>3}ms", .{msec}));
    return o.items;
}

// ---------------------------------------------------------------- -i
/// As printf's %g.
fn general(v: f64) []const u8 {
    var b: [64]u8 = undefined;
    const n = c.snprintf(&b, b.len, "%g", v);
    return u.alloc.dupe(u8, b[0..@intCast(n)]) catch @panic("out of memory");
}
fn rate(v: f64) []const u8 {
    var b: [64]u8 = undefined;
    const n = if (opt.numeric) c.snprintf(&b, b.len, "%.0f", v) else if (v > 1e12) c.snprintf(&b, b.len, "%.3gT", v / 1e12) else if (v > 1e9) c.snprintf(&b, b.len, "%.3gG", v / 1e9) else if (v > 1e6) c.snprintf(&b, b.len, "%.3gM", v / 1e6) else if (v > 1e3) c.snprintf(&b, b.len, "%.3gk", v / 1e3) else c.snprintf(&b, b.len, "%g", v);
    return u.alloc.dupe(u8, b[0..@intCast(n)]) catch @panic("out of memory");
}
fn information(at: nl.Attrs, state: u5) void {
    const raw = at.get(2) orelse return;
    var b: [256]u8 = @splat(0);
    const n = @min(raw.len, b.len);
    @memcpy(b[0..n], raw[0..n]);
    const T = struct {
        d: *const [256]u8,
        fn w(t: @This(), i: usize) u32 {
            return @bitCast(t.d[i..][0..4].*);
        }
        fn q(t: @This(), i: usize) u64 {
            return @bitCast(t.d[i..][0..8].*);
        }
        fn plain(t: @This(), i: usize, comptime name: []const u8) void {
            if (t.w(i) != 0) more(" " ++ name ++ ":{d}", .{t.w(i)});
        }
        fn big(t: @This(), i: usize, comptime name: []const u8) void {
            if (t.q(i) != 0) more(" " ++ name ++ ":{d}", .{t.q(i)});
        }
        fn thousandth(t: @This(), i: usize, comptime name: []const u8) void {
            if (t.w(i) != 0) more(" " ++ name ++ ":{s}", .{general(@as(f64, @floatFromInt(t.w(i))) / 1000)});
        }
    };
    const t = T{ .d = &b };
    if (opt.timers or opt.extended) {
        inline for (.{ .{ 1, "ts" }, .{ 2, "sack" }, .{ 8, "ecn" }, .{ 16, "ecnseen" }, .{ 32, "fastopen" } }) |p| if (b[5] & p[0] != 0) more(" " ++ p[1], .{});
    }
    if (at.str(4)) |x| more(" {s}", .{x});
    if (b[5] & 4 != 0) more(" wscale:{d},{d}", .{ b[6] & 15, b[6] >> 4 });
    if (t.w(8) != 3000000) t.thousandth(8, "rto");
    if (b[4] != 0) more(" backoff:{d}", .{b[4]});
    if (t.w(68) != 0) more(" rtt:{s}/{s}", .{ general(@as(f64, @floatFromInt(t.w(68))) / 1000), general(@as(f64, @floatFromInt(t.w(72))) / 1000) });
    t.thousandth(12, "ato");
    t.plain(16, "mss");
    t.plain(60, "pmtu");
    t.plain(20, "rcvmss");
    t.plain(84, "advmss");
    t.plain(80, "cwnd");
    if (t.w(76) < 0xffff) t.plain(76, "ssthresh");
    t.big(200, "bytes_sent");
    t.big(208, "bytes_retrans");
    t.big(120, "bytes_acked");
    t.big(128, "bytes_received");
    t.plain(136, "segs_out");
    t.plain(140, "segs_in");
    t.plain(156, "data_segs_out");
    t.plain(152, "data_segs_in");
    if (at.get(9)) |x| if (x.len >= 16) {
        const s: [2]u16 = @bitCast(x[0..4].*);
        const l: [3]u32 = @bitCast(x[4..16].*);
        if (s[0] != 0) more(" dctcp:(ce_state:{d},alpha:{d},ab_ecn:{d},ab_tot:{d})", .{ s[1], l[0], l[1], l[2] }) else more(" dctcp:fallback_mode", .{});
    };
    if (at.get(16)) |x| if (x.len >= 20) {
        const l: [5]u32 = @bitCast(x[0..20].*);
        more(" bbr:(bw:{s}bps,mrtt:{s}", .{ rate(@as(f64, @floatFromInt(@as(u64, l[1]) << 32 | l[0])) * 8), general(@as(f64, @floatFromInt(l[2])) / 1000) });
        if (l[3] != 0) more(",pacing_gain:{s}", .{general(@as(f64, @floatFromInt(l[3])) / 256)});
        if (l[4] != 0) more(",cwnd_gain:{s}", .{general(@as(f64, @floatFromInt(l[4])) / 256)});
        more(")", .{});
    };
    if (t.w(68) > 0 and t.w(16) > 0 and t.w(80) > 0)
        more(" send {s}bps", .{rate(@as(f64, @floatFromInt(@as(u64, t.w(80)) * t.w(16))) * 8000000 / @as(f64, @floatFromInt(t.w(68))))});
    t.plain(44, "lastsnd");
    t.plain(52, "lastrcv");
    t.plain(56, "lastack");
    if (t.q(104) != 0 and t.q(104) != std.math.maxInt(u64)) {
        more(" pacing_rate {s}bps", .{rate(@as(f64, @floatFromInt(t.q(104))) * 8)});
        if (t.q(112) != 0 and t.q(112) != std.math.maxInt(u64)) more("/{s}bps", .{rate(@as(f64, @floatFromInt(t.q(112))) * 8)});
    }
    if (t.q(160) != 0) more(" delivery_rate {s}bps", .{rate(@as(f64, @floatFromInt(t.q(160))) * 8)});
    t.plain(192, "delivered");
    t.plain(196, "delivered_ce");
    if (b[7] & 1 != 0) more(" app_limited", .{});
    if (t.q(168) != 0) {
        more(" busy:{d}ms", .{t.q(168) / 1000});
        inline for (.{ .{ 176, "rwnd_limited" }, .{ 184, "sndbuf_limited" } }) |p| if (t.q(p[0]) != 0)
            more(" " ++ p[1] ++ ":{d}ms({d:.1}%)", .{ t.q(p[0]) / 1000, 100 * @as(f64, @floatFromInt(t.q(p[0]))) / @as(f64, @floatFromInt(t.q(168))) });
    }
    t.plain(24, "unacked");
    if (t.w(36) != 0 or t.w(100) != 0) more(" retrans:{d}/{d}", .{ t.w(36), t.w(100) });
    t.plain(32, "lost");
    if (state != listening) t.plain(28, "sacked");
    t.plain(216, "dsack_dups");
    t.plain(40, "fackets");
    if (t.w(88) != 3) t.plain(88, "reordering");
    t.plain(220, "reord_seen");
    t.thousandth(92, "rcv_rtt");
    t.plain(96, "rcv_space");
    t.plain(64, "rcv_ssthresh");
    t.plain(144, "notsent");
    if (t.w(148) != 0xffffffff) t.thousandth(148, "minrtt");
    t.plain(224, "rcv_ooopack");
    t.plain(228, "snd_wnd");
    t.plain(232, "rcv_wnd");
    t.plain(236, "rehash");
    if (at.sub(14)) |x| if (x.str(1)) |name| more(" tcp-ulp-{s}", .{name});
}

// ---------------------------------------------------------------- /proc/net
fn procLines(name: []const u8) std.mem.SplitIterator(u8, .scalar) {
    var it = std.mem.splitScalar(u8, k.contents(k.print("/proc/net/{s}", .{name})) orelse "", '\n');
    _ = it.next(); // heading
    return it;
}
fn hexNumber(comptime T: type, s: ?[]const u8) T {
    return std.fmt.parseInt(T, s orelse "", 16) catch 0;
}
fn number(comptime T: type, s: ?[]const u8) T {
    return std.fmt.parseInt(T, s orelse "", 10) catch 0;
}
/// "0100007F:1F90": words in the order of the machine.
fn endpoint(text: []const u8, a: *Address, port: *u32) void {
    var it = std.mem.splitScalar(u8, text, ':');
    const d = it.first();
    port.* = hexNumber(u32, it.next());
    a.v6 = d.len > 8;
    var i: usize = 0;
    while (i + 8 <= @min(d.len, 32)) : (i += 8) a.bytes[i / 2 ..][0..4].* = @bitCast(hexNumber(u32, d[i .. i + 8]));
}
fn fromProc(kind: Kind, f: u8) void {
    if (kind == .mptcp) return;
    var it = procLines(k.print("{s}{s}", .{ @tagName(kind), @as([]const u8, if (f == AF.INET6) "6" else "") }));
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        _ = w.next() orelse continue;
        var s = Socket{ .kind = kind };
        endpoint(w.next() orelse continue, &s.local, &s.lport);
        endpoint(w.next() orelse continue, &s.peer, &s.rport);
        s.state = @truncate(hexNumber(u8, w.next()));
        var q = std.mem.splitScalar(u8, w.next() orelse continue, ':');
        s.sending = hexNumber(u64, q.next());
        s.received = hexNumber(u64, q.next());
        var timer = std.mem.splitScalar(u8, w.next() orelse continue, ':');
        const what = hexNumber(u8, timer.next());
        const when = hexNumber(u32, timer.next());
        const retrans = hexNumber(u32, w.next());
        s.uid = number(u32, w.next());
        _ = w.next();
        s.ino = number(u64, w.next());
        if (s.state >= 14 or states & bit(s.state) == 0) continue;
        if (condition) |x| if (!x.holds(&s)) continue;
        inetRow(&s);
        if (opt.timers and kind == .tcp and what != 0) {
            const names = [_][]const u8{ "off", "on", "keepalive", "timewait", "persist", "unknown" };
            more(" timer:({s},{s},{d})", .{ names[@min(what, 5)], duration(when *| 10), retrans });
        }
        endRow();
    }
}

fn wantedPlain(s: *const Socket) bool {
    if (!kinds.contains(s.kind) or states & bit(s.state) == 0) return false;
    return if (condition) |x| x.holds(s) else true;
}

const UnixRequest = extern struct { family: u8, protocol: u8 = 0, pad: u16 = 0, states: u32, ino: u32 = 0, show: u32, cookie: [2]u32 = .{ 0, 0 } };
const UnixInfo = extern struct { family: u8, type: u8, state: u8, pad: u8, ino: u32, cookie: [2]u32 };
fn unixKind(t: u32) ?Kind {
    return switch (t) {
        1 => .unix_stream,
        2 => .unix_dgram,
        5 => .unix_seqpacket,
        else => null,
    };
}
fn unixRow(s: *const Socket) void {
    const name = struct {
        fn of(n: []const u8) []const u8 {
            return k.print("{s} ", .{if (n.len > 0) n else "*"});
        }
    }.of;
    put(s, name(s.name), k.print("{d}", .{s.lport}), name(s.peer_name), k.print("{d}", .{s.rport}));
}
fn unixSockets() void {
    if (unixAsked()) return;
    var it = procLines("unix");
    const map = [_]u5{ closed, 2, established, 11 };
    var list = u.Vec(Socket).init(u.alloc);
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        _ = w.next() orelse continue;
        _ = w.next();
        _ = w.next();
        const flags = hexNumber(u32, w.next());
        const t = hexNumber(u32, w.next());
        const state = hexNumber(u32, w.next());
        var s = Socket{ .kind = unixKind(t) orelse continue };
        s.ino = number(u64, w.next());
        s.lport = @truncate(s.ino);
        s.name = std.mem.trimStart(u8, w.rest(), " ");
        s.state = if (flags & 1 << 16 != 0) listening else if (t == 2) established else if (state > 0 and state <= map.len) map[state - 1] else continue;
        if (wantedPlain(&s)) list.push(s);
    }
    u.sort(Socket, list.items, {}, struct {
        fn less(_: void, a: Socket, b: Socket) bool {
            return if (a.kind != b.kind) @intFromEnum(a.kind) < @intFromEnum(b.kind) else a.ino < b.ino;
        }
    }.less);
    for (list.items) |*s| {
        unixRow(s);
        endRow();
    }
}
fn unixAsked() bool {
    var s = nl.Socket.open(4, 0) orelse return false;
    defer s.close();
    var r = nl.Request.init(BY_FAMILY, nl.F.dump, UnixRequest{ .family = AF.UNIX, .states = states, .show = 1 | 4 | 16 | @as(u32, if (opt.memory) 32 else 0) });
    if (!s.send(&r)) return false;
    const Found = struct { s: Socket, memory: ?[]const u8, down: ?u8 };
    var list = u.Vec(Found).init(u.alloc);
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    while (s.answer()) |m| if (m.kind == BY_FAMILY) {
        const d = m.head(UnixInfo);
        const at = m.attrs(UnixInfo);
        var x = Socket{ .kind = unixKind(d.type) orelse continue, .state = @truncate(d.state), .ino = d.ino, .lport = d.ino, .id = @as(u64, d.cookie[1]) << 32 | d.cookie[0] };
        if (at.get(0)) |n| {
            const name = u.alloc.dupe(u8, n) catch @panic("out of memory");
            if (name.len > 0 and name[0] == 0) for (name) |*ch| {
                if (ch.* == 0) ch.* = '@';
            };
            x.name = std.mem.sliceTo(name, 0);
            names.put(u.alloc, d.ino, x.name) catch @panic("out of memory");
        }
        if (at.get(4)) |q| if (q.len >= 8) {
            const v: [2]u32 = @bitCast(q[0..8].*);
            x.received = v[0];
            x.sending = v[1];
        };
        x.rport = at.int(u32, 2) orelse 0;
        x.uid = at.int(u32, 7) orelse 0;
        list.push(.{ .s = x, .memory = if (at.get(5)) |q| u.alloc.dupe(u8, q) catch @panic("out of memory") else null, .down = at.int(u8, 6) });
    };
    if (s.problem != .SUCCESS) return false;
    for (list.items) |*x| {
        if (x.s.rport != 0) x.s.peer_name = names.get(x.s.rport) orelse "";
        if (!wantedPlain(&x.s)) continue;
        unixRow(&x.s);
        if (opt.extended) {
            details(&x.s);
            if (x.down) |d| shutdown(d);
        }
        if (opt.memory) if (x.memory) |d| {
            if (!opt.oneline) more("\n\t", .{});
            memory(d);
        };
        endRow();
    }
    return true;
}

fn etherName(p: u32) []const u8 {
    const names = [_]struct { u32, []const u8 }{ .{ 0x800, "ip" }, .{ 0x806, "arp" }, .{ 0x86dd, "ipv6" }, .{ 0x8035, "rarp" }, .{ 0x8100, "802.1Q" }, .{ 0x88a8, "802.1ad" }, .{ 0x8847, "mpls_uc" }, .{ 0x8848, "mpls_mc" }, .{ 0x8863, "ppp_disc" }, .{ 0x8864, "ppp_ses" }, .{ 0x88cc, "LLDP" }, .{ 0x88e5, "802.1ae" }, .{ 4, "802_2" }, .{ 1, "802_3" } };
    if (p == 3) return "*";
    if (!opt.numeric) for (names) |n| if (n[0] == p) return n[1];
    return k.print("[{d}]", .{p});
}
fn packetSockets() void {
    var it = procLines("packet");
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        _ = w.next() orelse continue;
        _ = w.next();
        const t = number(u32, w.next());
        const protocol = hexNumber(u32, w.next());
        const interface = number(u32, w.next());
        _ = w.next();
        var s = Socket{ .kind = if (t == 3) .packet_raw else .packet_dgram };
        s.received = number(u64, w.next());
        s.uid = number(u32, w.next());
        s.ino = number(u64, w.next());
        s.name = etherName(protocol);
        s.peer_name = k.device(interface);
        if (!wantedPlain(&s)) continue;
        put(&s, k.print("{s}:", .{s.name}), s.peer_name, "*", "");
        if (opt.extended) details(&s);
        endRow();
    }
}
fn netlinkSockets() void {
    const names = [_][]const u8{ "rtnl", "unused", "usersock", "fw", "tcpdiag", "nflog", "xfrm", "selinux", "iscsi", "audit", "fiblookup", "connector", "nft", "ip6fw", "dec-rt", "uevent", "genl", "", "scsi-trans", "ecryptfs", "rdma", "crypto" };
    var it = procLines("netlink");
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        const id = w.next() orelse continue;
        const protocol = number(u32, w.next());
        const pid = number(u32, w.next());
        const groups = hexNumber(u32, w.next());
        var s = Socket{ .kind = .netlink, .id = hexNumber(u64, id) };
        s.received = number(u64, w.next());
        s.sending = number(u64, w.next());
        s.name = if (!opt.numeric and protocol < names.len and names[protocol].len > 0) names[protocol] else k.print("{d}", .{protocol});
        s.peer_name = if (opt.numeric) k.print("{d}", .{pid}) else if (pid == 0) "kernel" else blk: {
            const name = processName(k.print("/proc/{d}", .{pid}));
            break :blk if (name.len > 0) k.print("{s}/{d}", .{ name, pid }) else k.print("{d}", .{pid});
        };
        if (!wantedPlain(&s)) continue;
        put(&s, k.print("{s}:", .{s.name}), s.peer_name, "*", "");
        if (opt.extended) {
            const t = k.print(" sk={x} cb=0 groups=0x{x:0>8}", .{ s.id, groups });
            if (opt.processes) row[@intFromEnum(Column.process)] = t else more("{s}", .{t});
        }
        endRow();
    }
}

fn summary() void {
    const v4 = k.contents("/proc/net/sockstat") orelse "";
    const v6 = k.contents("/proc/net/sockstat6") orelse "";
    const get = struct {
        fn of(text: []const u8, line: []const u8, field: []const u8) u64 {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |l| {
                var w = std.mem.tokenizeScalar(u8, l, ' ');
                if (!same(w.next() orelse continue, line)) continue;
                while (w.next()) |x| if (same(x, field)) return number(u64, w.next());
            }
            return 0;
        }
    }.of;
    var estab: u64 = 0;
    var heads: []const u8 = "";
    var lines = std.mem.splitScalar(u8, k.contents("/proc/net/snmp") orelse "", '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "Tcp:")) {
        if (heads.len == 0) {
            heads = l;
            continue;
        }
        var a = std.mem.tokenizeScalar(u8, heads, ' ');
        var b = std.mem.tokenizeScalar(u8, l, ' ');
        while (a.next()) |x| {
            const y = b.next();
            if (same(x, "CurrEstab")) estab = number(u64, y);
        }
    };
    const waiting = get(v4, "TCP:", "tw");
    const total = get(v4, "TCP:", "alloc");
    const hashed = get(v4, "TCP:", "inuse") + get(v6, "TCP6:", "inuse");
    u.outf("Total: {d}\nTCP:   {d} (estab {d}, closed {d}, orphaned {d}, timewait {d})\n\nTransport Total     IP        IPv6\n", .{ get(v4, "sockets:", "used"), total + waiting, estab, (total + waiting) -| hashed, get(v4, "TCP:", "orphan"), waiting });
    var sum: [2]u64 = .{ 0, 0 };
    inline for (.{ "RAW", "UDP", "TCP", "INET", "FRAG" }) |x| {
        const a = if (comptime same(x, "INET")) sum[0] else get(v4, x ++ ":", "inuse");
        const b = if (comptime same(x, "INET")) sum[1] else get(v6, x ++ "6:", "inuse");
        sum[0] += a;
        sum[1] += b;
        u.outf(x ++ "\t  {d:<9} {d:<9} {d:<9}\n", .{ a + b, a, b });
    }
    u.out("\n");
}

// ---------------------------------------------------------------- the filter expression
const Compare = enum { equal, unequal, at_least, at_most, above, below };
const Condition = union(enum) {
    both: [2]*Condition,
    either: [2]*Condition,
    not: *Condition,
    port: struct { local: bool, how: Compare, value: u32 },
    host: struct { local: bool, pattern: ?[]const u8 = null, v6: bool = false, any: bool = true, bytes: [16]u8 = @splat(0), bits: u32 = 0, port: ?u32 = null },
    device: struct { index: u32, how: Compare },
    mark: struct { value: u32, mask: u32, how: Compare },
    cgroup: struct { path: []const u8, how: Compare },
    automatic: *std.AutoHashMapUnmanaged(u64, void), // port chosen by the kernel

    fn holds(self: *const Condition, s: *const Socket) bool {
        const over_ip = @intFromEnum(s.kind) >= @intFromEnum(Kind.raw);
        switch (self.*) {
            .both => |x| return x[0].holds(s) and x[1].holds(s),
            .either => |x| return x[0].holds(s) or x[1].holds(s),
            .not => |x| return (over_ip or x.* == .host) and !x.holds(s),
            .port => |x| return over_ip and compared(if (x.local) s.lport else s.rport, x.value, x.how),
            .host => |x| {
                const a = if (x.local) s.local else s.peer;
                if (x.pattern) |p| {
                    if (over_ip) return false;
                    const shown = if (s.kind == .netlink or s.kind == .packet_raw or s.kind == .packet_dgram) (if (x.local) k.print("{s}:{s}", .{ s.name, s.peer_name }) else "*") else if (x.local) s.name else s.peer_name;
                    return c.fnmatch(u.zstr(p), u.zstr(shown), 0) == 0;
                }
                if (!over_ip) return false;
                if (x.port) |p| if (p != if (x.local) s.lport else s.rport) return false;
                if (x.any) return true;
                var b = a.bytes;
                if (x.v6 != a.v6) {
                    if (x.v6 or !mapped(b)) return false;
                    b[0..4].* = b[12..16].*;
                }
                return prefix(&b, &x.bytes, x.bits);
            },
            .device => |x| return over_ip and (s.interface == x.index) == (x.how == .equal),
            .mark => |x| return over_ip and (s.mark & x.mask == x.value) == (x.how == .equal),
            .cgroup => |x| return over_ip and (if (s.cgroup) |g| same(cgroups.path(g), x.path) else false) == (x.how == .equal),
            .automatic => |x| {
                services.load();
                return over_ip and s.lport >= services.low and s.lport <= services.high and x.contains(s.id);
            },
        }
    }
    /// The kernel alone knows which ports it has chosen: ask before the table is read.
    fn prepare(self: *const Condition, kind: Kind, f: u8) void {
        switch (self.*) {
            .both, .either => |x| for (x) |y| y.prepare(kind, f),
            .not => |x| x.prepare(kind, f),
            .automatic => |map| {
                var s = nl.Socket.open(4, 0) orelse return;
                defer s.close();
                var r = request(kind, f);
                r.put(1, &.{ 6, 4, @bitCast(@as(i8, 8)), 0 }); // INET_DIAG_BC_AUTO
                if (!s.send(&r)) return;
                while (s.answer()) |m| if (m.kind == BY_FAMILY) {
                    const id = m.head(DiagInfo).id;
                    map.put(u.alloc, @as(u64, id.cookie[1]) << 32 | id.cookie[0], {}) catch @panic("out of memory");
                };
            },
            else => {},
        }
    }
};
fn compared(a: u32, b: u32, how: Compare) bool {
    return switch (how) {
        .equal => a == b,
        .unequal => a != b,
        .at_least => a >= b,
        .at_most => a <= b,
        .above => a > b,
        .below => a < b,
    };
}
fn prefix(a: []const u8, b: []const u8, bits: u32) bool {
    const n = bits / 8;
    if (!std.mem.eql(u8, a[0..n], b[0..n])) return false;
    const rest: u3 = @intCast(bits % 8);
    if (rest == 0) return true;
    return (a[n] ^ b[n]) >> @intCast(8 - @as(u4, rest)) == 0;
}

const Parser = struct {
    text: []const u8,
    at: usize = 0,

    fn new(x: Condition) *Condition {
        const p = u.alloc.create(Condition) catch @panic("out of memory");
        p.* = x;
        return p;
    }
    fn syntax(_: *Parser) Stop!noreturn {
        try wrongUse("ss: bison bellows (while parsing filter): \"syntax error!\" Sorry.", .{});
    }
    /// The next word or sign, which stays where it is.
    fn word(p: *Parser) ?[]const u8 {
        while (p.at < p.text.len and std.mem.indexOfScalar(u8, " \t\n", p.text[p.at]) != null) p.at += 1;
        const r = p.text[p.at..];
        if (r.len == 0) return null;
        switch (r[0]) {
            '(', ')', ',' => return r[0..1],
            '&', '|' => return r[0..if (r.len > 1 and r[1] == r[0]) 2 else 1],
            '!', '=', '<', '>' => return r[0..if (r.len > 1 and r[1] == '=') 2 else 1],
            else => return r[0 .. std.mem.indexOfAny(u8, r, " \t\n)") orelse r.len],
        }
    }
    fn take(p: *Parser) Stop![]const u8 {
        const w = p.word() orelse try p.syntax();
        p.at += w.len;
        return w;
    }
    fn oneOf(p: *Parser, list_: []const []const u8) bool {
        const w = p.word() orelse return false;
        for (list_) |x| if (same(w, x)) {
            p.at += w.len;
            return true;
        };
        return false;
    }
    /// Left to right; "and" and "or" bind alike, as in the original.
    fn list(p: *Parser) Stop!*Condition {
        var l = try p.single();
        while (p.word()) |w| {
            if (same(w, ")")) break;
            if (p.oneOf(&.{ "|", "||", "or" })) {
                const r = try p.single();
                l = new(.{ .either = .{ l, r } });
            } else {
                _ = p.oneOf(&.{ "&", "&&", "and" });
                const r = try p.single();
                l = new(.{ .both = .{ l, r } });
            }
        }
        return l;
    }
    fn compare(p: *Parser) Compare {
        const signs = [_]struct { Compare, []const []const u8 }{ .{ .equal, &.{ "=", "==", "eq" } }, .{ .unequal, &.{ "!=", "ne", "neq" } }, .{ .at_least, &.{ ">=", "ge", "geq" } }, .{ .at_most, &.{ "<=", "le", "leq" } }, .{ .above, &.{ ">", "gt" } }, .{ .below, &.{ "<", "lt" } } };
        for (signs) |s| if (p.oneOf(s[1])) return s[0];
        return .equal;
    }
    fn single(p: *Parser) Stop!*Condition {
        const w = try p.take();
        if (same(w, "(")) {
            const l = try p.list();
            if (!p.oneOf(&.{")"})) try p.syntax();
            return l;
        }
        if (same(w, "!") or same(w, "not")) return new(.{ .not = try p.single() });
        if (same(w, "autobound")) {
            const map = u.alloc.create(std.AutoHashMapUnmanaged(u64, void)) catch @panic("out of memory");
            map.* = .empty;
            return new(.{ .automatic = map });
        }
        const names = [_][]const u8{ "dport", "sport", "dst", "src", "dev", "fwmark", "cgroup" };
        const which = for (names, 0..) |n, i| {
            if (same(w, n)) break i;
        } else {
            // an address alone is the one at the other end
            if (std.mem.indexOfScalar(u8, "=<>&|,)", w[0]) != null) try p.syntax();
            return hostCondition(w, false);
        };
        const how = p.compare();
        const v = p.word() orelse try p.syntax();
        if (std.mem.indexOfScalar(u8, "()&|=<>!,", v[0]) != null) try p.syntax();
        p.at += v.len;
        if (which < 2) return new(.{ .port = .{ .local = which == 1, .how = how, .value = try portNumber(if (std.mem.lastIndexOfScalar(u8, v, ':')) |i| v[i + 1 ..] else v) } });
        if (how != .equal and how != .unequal) try p.syntax();
        switch (which) {
            2, 3 => {
                const h = try hostCondition(v, which == 3);
                return if (how == .equal) h else new(.{ .not = h });
            },
            4 => return new(.{ .device = .{ .how = how, .index = inet.ifIndex(v) orelse try wrong("Cannot find device \"{s}\"", .{v}) } }),
            5 => {
                var it = std.mem.splitScalar(u8, v, '/');
                const value = k.parseNumber(u32, it.first());
                const mask = if (it.next()) |m| k.parseNumber(u32, m) else 0xffffffff;
                if (value == null or mask == null) try wrong("Cannot parse mask {s}.", .{v});
                return new(.{ .mark = .{ .how = how, .value = value.?, .mask = mask.? } });
            },
            else => return new(.{ .cgroup = .{ .how = how, .path = if (v.len > 1) std.mem.trimEnd(u8, trimRoot(v), "/") else v } }),
        }
    }
};
fn trimRoot(path: []const u8) []const u8 {
    for ([_][]const u8{ "/sys/fs/cgroup/unified", "/sys/fs/cgroup" }) |r| if (std.mem.startsWith(u8, path, r)) return path[r.len..];
    return path;
}
fn portNumber(t: []const u8) Stop!u32 {
    if (t.len == 0 or same(t, "*")) return 0;
    if (k.parseNumber(u32, t)) |n| return n;
    if (services.named(t)) |n| return n;
    try wrongFilter("Error: \"{s}\" does not look like a port.\nCannot parse dst/src address.", .{t});
}
fn hostCondition(text: []const u8, local: bool) Stop!*Condition {
    if (family == .unix or family == .link or family == .netlink) return Parser.new(.{ .host = .{ .local = local, .pattern = text } });
    inline for (.{ "unix:", "link:", "netlink:" }) |x| if (std.mem.startsWith(u8, text, x)) return Parser.new(.{ .host = .{ .local = local, .pattern = text[x.len..] } });
    var t = text;
    inline for (.{ "inet:", "inet6:" }) |x| if (std.mem.startsWith(u8, text, x)) {
        t = text[x.len..];
    };
    var r = Condition{ .host = .{ .local = local } };
    const h = &r.host;
    var addr = t;
    var port: []const u8 = "";
    if (t[0] == '[') {
        const e = std.mem.indexOfScalar(u8, t, ']') orelse try badHost(text);
        addr = t[1..e];
        port = t[e + 1 ..];
        if (std.mem.startsWith(u8, port, "/")) { // [::1]/64
            const colon = std.mem.indexOfScalar(u8, port, ':') orelse port.len;
            addr = k.print("{s}{s}", .{ addr, port[0..colon] });
            port = port[colon..];
        }
    } else if (inet.parseV6(std.mem.sliceTo(t, '/')) == null) if (std.mem.lastIndexOfScalar(u8, t, ':')) |i| {
        addr = t[0..i];
        port = t[i..];
    };
    if (port.len > 0) {
        if (port[0] != ':') try badHost(text);
        if (port.len > 1 and !same(port, ":*")) h.port = try portNumber(port[1..]);
    }
    if (addr.len == 0 or same(addr, "*")) return Parser.new(r);
    h.any = false;
    var it = std.mem.splitScalar(u8, addr, '/');
    const a = it.first();
    const x = shortV4(a) orelse inet.parse(a) orelse inet.resolve(a, .any) orelse try badHost(addr);
    h.v6 = x.v6;
    @memcpy(h.bytes[0..x.slice().len], x.slice());
    h.bits = if (x.v6) 128 else if (shortV4(a) != null and std.mem.count(u8, a, ".") < 3) @intCast(8 * (std.mem.count(u8, a, ".") + 1)) else 32;
    if (it.next()) |n| {
        const b = k.parseNumber(u32, n) orelse try badHost(addr);
        if (b > @as(u32, if (x.v6) 128 else 32)) try badHost(addr);
        h.bits = b;
    }
    return Parser.new(r);
}
/// "10.1" is 10.1.0.0/16.
fn shortV4(t: []const u8) ?inet.Addr {
    var b: [4]u8 = @splat(0);
    var it = std.mem.splitScalar(u8, t, '.');
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        if (i == 4) return null;
        b[i] = std.fmt.parseInt(u8, p, 10) catch return null;
    }
    return inet.fromV4(b);
}
fn badHost(t: []const u8) Stop!noreturn {
    try wrongFilter("Error: an inet prefix is expected rather than \"{s}\".\nCannot parse dst/src address.", .{t});
}
