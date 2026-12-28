// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// What the objects of ip(8) share: output as text or JSON, names of protocols,
// tables and scopes, prefixes, the argument cursor.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const inet = @import("inet.zig");
const nl = @import("netlink.zig");
pub const c = @cImport({
    @cInclude("net/if.h");
    @cInclude("time.h");
    @cInclude("netdb.h");
    @cInclude("fnmatch.h");
    @cInclude("sys/time.h");
});

pub const same = u.same;
pub const Fail = error{Fail}; // reported; `status` is the exit code

pub var status: u8 = 0;
pub var family: u8 = 0; // AF_UNSPEC, AF_INET, AF_INET6, or AF_PACKET (-0)
pub var stats: u32 = 0;
pub var details = false;
pub var oneline = false;
pub var brief = false;
pub var human: u32 = 0; // 1000 or 1024
pub var resolve = false;
pub var numeric = false;
pub var stamp: u8 = 0; // monitor: 1 = time, 2 = short time
pub var everything = false;
pub var watching = false; // ip monitor
pub var json = false;
pub var pretty = false;
pub var color = false;

pub fn fail(code: u8, comptime fmt: []const u8, args: anytype) Fail {
    u.flush();
    u.errf(fmt ++ "\n", args);
    status = code;
    return error.Fail;
}
pub fn incomplete() Fail {
    return fail(255, "Command line is not complete. Try option \"help\"", .{});
}
pub fn wrong(arg: []const u8, comptime why: []const u8) Fail {
    return fail(255, "Error: argument \"{s}\" is wrong: " ++ why ++ "\n", .{arg});
}
pub fn garbage(key: []const u8, arg: []const u8) Fail {
    return fail(255, "Error: either \"{s}\" is duplicate, or \"{s}\" is garbage.", .{ key, arg });
}
pub fn noDevice(name: []const u8) Fail {
    return fail(1, "Cannot find device \"{s}\"", .{name});
}

/// The arguments still to be read.
pub const Args = struct {
    list: []const []const u8,
    i: usize = 0,

    pub fn peek(self: *const Args) ?[]const u8 {
        return if (self.i < self.list.len) self.list[self.i] else null;
    }
    pub fn next(self: *Args) ?[]const u8 {
        const a = self.peek() orelse return null;
        self.i += 1;
        return a;
    }
    pub fn need(self: *Args) Fail![]const u8 {
        return self.next() orelse incomplete();
    }
    pub fn is(self: *Args, want: []const u8) bool {
        const a = self.peek() orelse return false;
        if (!same(a, want)) return false;
        self.i += 1;
        return true;
    }
    pub fn number(self: *Args, comptime T: type, comptime what: []const u8) Fail!T {
        const a = try self.need();
        return parseNumber(T, a) orelse wrong(a, "Invalid \"" ++ what ++ "\" value");
    }
    pub fn onOff(self: *Args, what: []const u8) Fail!bool {
        const a = try self.need();
        if (same(a, "on")) return true;
        if (same(a, "off")) return false;
        return fail(255, "Error: argument of \"{s}\" must be one of \"on\" or \"off\", not \"{s}\"", .{ what, a });
    }
    pub fn device(self: *Args) Fail!u32 {
        const a = try self.need();
        return index(a) orelse noDevice(a);
    }
};
pub fn parseNumber(comptime T: type, a: []const u8) ?T {
    if (a.len > 2 and a[0] == '0' and (a[1] | 32) == 'x') return std.fmt.parseInt(T, a[2..], 16) catch null;
    if (a.len == 0 or a[0] == '+' or std.mem.indexOfScalar(u8, a, '_') != null) return null;
    return std.fmt.parseInt(T, a, if (a.len > 1 and a[0] == '0') 8 else 10) catch null;
}
/// `a` may be shortened to any beginning of a word: the first that fits.
pub fn pick(comptime T: type, a: []const u8, table: []const struct { []const u8, T }) ?T {
    for (table) |t| if (a.len > 0 and std.mem.startsWith(u8, t[0], a)) return t[1];
    return null;
}

// ---------------------------------------------------------------- output
var sep: u8 = 0;
var depth: usize = 0;

fn separate() void {
    if (sep != 0) u.out(&.{sep});
    sep = ',';
}
fn eol() void {
    if (!pretty) return;
    u.out("\n");
    for (0..depth) |_| u.out("    ");
}
fn quoted(s: []const u8) void {
    u.out("\"");
    for (s) |b| switch (b) {
        '\n' => u.out("\\n"),
        '\t' => u.out("\\t"),
        '\r' => u.out("\\r"),
        '\\' => u.out("\\\\"),
        '"' => u.out("\\\""),
        0...8, 11, 12, 14...31 => u.outf("\\u{x:0>4}", .{b}),
        else => u.out(&.{b}),
    };
    u.out("\"");
}
fn name_(key: []const u8) void {
    separate();
    eol();
    sep = 0;
    quoted(key);
    u.out(if (pretty) ": " else ":");
}
pub fn begin(what: u8, key: ?[]const u8) void {
    if (!json) return;
    if (key) |k| name_(k);
    separate();
    u.out(&.{what});
    depth += 1;
    sep = 0;
    if (what == '[' and pretty) u.out(" ");
}
pub fn finish(what: u8) void {
    if (!json) return;
    if (what == ']') {
        if (pretty and sep != 0) u.out(" ");
        sep = 0;
    }
    depth -= 1;
    if (sep != 0) eol();
    u.out(&.{what});
    sep = ',';
}
/// The whole output is one array.
pub fn openAll() void {
    begin('[', null);
}
pub fn closeAll() void {
    if (!json) return;
    finish(']');
    u.out("\n");
    sep = 0;
}

pub const Color = enum(u8) { none = 0, name = 36, mac = 33, inet = 35, inet6 = 94, up = 32, down = 31 };
pub fn colorOf(fam: u8) Color {
    return switch (fam) {
        linux.AF.INET => .inet,
        linux.AF.INET6 => .inet6,
        else => .none,
    };
}
/// Text only.
pub fn text(comptime fmt: []const u8, args: anytype) void {
    if (!json) u.outf(fmt, args);
}
pub fn nextLine() void {
    if (!json) u.out(if (oneline) "\\" else "\n");
}
pub fn paint(col: Color, key: []const u8, comptime fmt: []const u8, s: []const u8) void {
    if (json) {
        name_(key);
        separate();
        quoted(s);
        return;
    }
    if (fmt.len == 0) return;
    if (color and col != .none) u.outf("\x1b[1;{d}m", .{@intFromEnum(col)});
    u.outf(fmt, .{s});
    if (color and col != .none) u.out("\x1b[0m");
}
pub fn str(key: []const u8, comptime fmt: []const u8, s: []const u8) void {
    paint(.none, key, fmt, s);
}
pub fn num(key: []const u8, comptime fmt: []const u8, n: anytype) void {
    if (json) {
        name_(key);
        separate();
        u.outf("{d}", .{n});
    } else if (fmt.len > 0) u.outf(fmt, .{n});
}
/// A word without a value: `"key":true`, or null.
pub fn word(key: []const u8, t: []const u8) void {
    if (json) {
        name_(key);
        separate();
        u.out("true");
    } else u.out(t);
}
pub fn nothing(key: []const u8, t: []const u8) void {
    if (json) {
        name_(key);
        separate();
        u.out("null");
    } else u.out(t);
}
/// An element of a list.
pub fn item(comptime fmt: []const u8, s: []const u8) void {
    if (json) {
        separate();
        quoted(s);
    } else u.outf(fmt, .{s});
}
pub fn print(comptime fmt: []const u8, args: anytype) []const u8 {
    return u.allocPrint(u.alloc, fmt, args) catch "";
}

// ---------------------------------------------------------------- addresses
pub fn hexText(d: []const u8) []const u8 {
    var o = u.Vec(u8).init(u.alloc);
    for (d, 0..) |b, i| {
        if (i > 0) o.push(':');
        o.pushSlice(&std.fmt.bytesToHex([1]u8{b}, .lower));
    }
    return o.items;
}
pub fn addrText(fam: u8, d: []const u8) []const u8 {
    if (fam == linux.AF.INET and d.len >= 4) return inet.fromV4(d[0..4].*).text();
    if (fam == linux.AF.INET6 and d.len >= 16) return inet.fmtV6(d[0..16].*);
    return hexText(d);
}
pub fn hostName(a: inet.Addr) ?[]const u8 {
    var sa = a.sock(0);
    var b: [256]u8 = undefined;
    if (c.getnameinfo(@ptrCast(sa.ptr()), a.sockLen(), &b, b.len, null, 0, c.NI_NAMEREQD) != 0) return null;
    return u.alloc.dupe(u8, std.mem.sliceTo(&b, 0)) catch null;
}
pub fn contents(path: []const u8) ?[]const u8 {
    return @import("input.zig").readFile(path, false);
}
/// With -r, the name of the host.
pub fn hostText(fam: u8, d: []const u8) []const u8 {
    if (resolve and (d.len == 4 or d.len == 16)) {
        const a = if (d.len == 4) inet.fromV4(d[0..4].*) else inet.Addr{ .v6 = true, .bytes = d[0..16].* };
        if (hostName(a)) |n| return n;
    }
    return addrText(fam, d);
}
pub const Prefix = struct {
    fam: u8 = 0,
    bytes: [16]u8 = @splat(0),
    len: u8 = 0,
    explicit: bool = false, // "/24" was given
    any: bool = false, // "default", "any", "all"

    pub fn size(self: *const Prefix) usize {
        return if (self.any) 0 else if (self.fam == linux.AF.INET6) 16 else 4;
    }
    pub fn slice(self: *const Prefix) []const u8 {
        return self.bytes[0..self.size()];
    }
    pub fn full(self: *const Prefix) u8 {
        return if (self.fam == linux.AF.INET6) 128 else 32;
    }
    /// The first `bits` bits are those of `d`.
    pub fn covers(self: *const Prefix, d: []const u8, bits: usize) bool {
        const whole = bits / 8;
        if (d.len < (bits + 7) / 8) return bits == 0;
        if (!std.mem.eql(u8, self.bytes[0..whole], d[0..whole])) return false;
        const rest: u3 = @intCast(bits % 8);
        if (rest == 0) return true;
        const m = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
        return (self.bytes[whole] ^ d[whole]) & m == 0;
    }
};
fn parseHost(s: []const u8, fam: u8) ?Prefix {
    if (same(s, "default") or same(s, "any") or same(s, "all")) return .{ .fam = fam, .any = true };
    var r = Prefix{};
    if (std.mem.indexOfScalar(u8, s, ':') != null) {
        if (fam == linux.AF.INET) return null;
        r.bytes = inet.parseV6(s) orelse return null;
        r.fam = linux.AF.INET6;
        return r;
    }
    if (fam == linux.AF.INET6) return null;
    // "10.1" is 10.1.0.0
    var it = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == 4) return null;
        r.bytes[n] = parseNumber(u8, p) orelse return null;
    }
    r.fam = linux.AF.INET;
    return r;
}
pub fn parsePrefix(s: []const u8, fam: u8) ?Prefix {
    const slash = std.mem.indexOfScalar(u8, s, '/');
    var r = parseHost(s[0 .. slash orelse s.len], fam) orelse return null;
    if (r.any) return if (slash == null) r else null;
    r.len = r.full();
    if (slash) |i| {
        r.explicit = true;
        r.len = parseNumber(u8, s[i + 1 ..]) orelse mask: {
            const m = parseHost(s[i + 1 ..], linux.AF.INET) orelse return null;
            const v = std.mem.readInt(u32, m.bytes[0..4], .big);
            const ones = @clz(~v);
            if (ones < 32 and v << @intCast(ones) != 0) return null;
            break :mask ones;
        };
        if (r.len > r.full()) return null;
    }
    return r;
}
pub fn needPrefix(s: []const u8, fam: u8) Fail!Prefix {
    return parsePrefix(s, fam) orelse fail(1, "Error: {s} prefix is expected rather than \"{s}\".", .{ familyWord(fam, "any valid"), s });
}
pub fn needAddr(s: []const u8, fam: u8) Fail!Prefix {
    const r = parseHost(s, fam);
    if (r != null) return r.?;
    return fail(1, "Error: {s} address is expected rather than \"{s}\".", .{ familyWord(fam, "any valid"), s });
}
pub fn familyWord(fam: u8, other: []const u8) []const u8 {
    return switch (fam) {
        linux.AF.INET => "inet",
        linux.AF.INET6 => "inet6",
        linux.AF.PACKET => "link",
        else => other,
    };
}
pub fn parseHardware(s: []const u8) Fail![]const u8 {
    var o = u.Vec(u8).init(u.alloc);
    if (std.mem.indexOfScalar(u8, s, '.') != null) if (inet.parseV4(s)) |a| {
        o.pushSlice(&a);
        return o.items;
    };
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |p| {
        if (p.len > 2) return fail(1, "\"{s}\" is invalid lladdr.", .{s});
        o.push(std.fmt.parseInt(u8, p, 16) catch return fail(1, "\"{s}\" is invalid lladdr.", .{s}));
    }
    return o.items;
}

// ---------------------------------------------------------------- devices
pub fn index(name: []const u8) ?u32 {
    if (name.len > 15) return altIndex(name);
    const n = c.if_nametoindex(u.zstr(name).ptr);
    if (n != 0) return n;
    if (std.mem.startsWith(u8, name, "if")) if (std.fmt.parseInt(u32, name[2..], 10) catch null) |k| {
        if (deviceName(k) != null) return k;
    };
    return altIndex(name);
}
fn altIndex(name: []const u8) ?u32 {
    if (name.len == 0 or name.len > 127) return null;
    var s = nl.Socket.open(0, 0) orelse return null;
    defer s.close();
    var r = nl.Request.init(18, 0, std.mem.zeroes(IfInfo));
    r.str(53, name); // IFLA_ALT_IFNAME
    if (!s.send(&r)) return null;
    const m = s.receive() orelse return null;
    return if (m.kind == 16) @intCast(m.head(IfInfo).index) else null;
}
pub const IfInfo = extern struct { family: u8, pad: u8, type: u16, index: i32, flags: u32, change: u32 };
pub fn deviceName(i: u32) ?[]const u8 {
    var b: [16]u8 = undefined;
    if (c.if_indextoname(i, &b) == null) return null;
    return u.alloc.dupe(u8, std.mem.sliceTo(&b, 0)) catch null;
}
/// The devices seen by a monitor, which shows those that are gone too.
pub var seen: ?std.AutoHashMapUnmanaged(u32, []const u8) = null;
pub fn remember(i: u32, name: []const u8) void {
    if (seen) |*m| m.put(u.alloc, i, u.alloc.dupe(u8, name) catch return) catch {};
}
pub fn device(i: u32) []const u8 {
    if (i == 0) return "*";
    if (seen) |m| if (m.get(i)) |n| return n;
    return deviceName(i) orelse print("if{d}", .{i});
}

// ---------------------------------------------------------------- names of numbers
const Entry = struct { u32, []const u8 };
const protocols = [_]Entry{ .{ 0, "unspec" }, .{ 1, "redirect" }, .{ 2, "kernel" }, .{ 3, "boot" }, .{ 4, "static" }, .{ 8, "gated" }, .{ 9, "ra" }, .{ 10, "mrt" }, .{ 11, "zebra" }, .{ 12, "bird" }, .{ 13, "dnrouted" }, .{ 14, "xorp" }, .{ 15, "ntk" }, .{ 16, "dhcp" }, .{ 18, "keepalived" }, .{ 42, "babel" }, .{ 84, "ovn" }, .{ 99, "openr" }, .{ 186, "bgp" }, .{ 187, "isis" }, .{ 188, "ospf" }, .{ 189, "rip" }, .{ 192, "eigrp" } };
const tables = [_]Entry{ .{ 253, "default" }, .{ 254, "main" }, .{ 255, "local" } };
const scopes = [_]Entry{ .{ 0, "global" }, .{ 200, "site" }, .{ 253, "link" }, .{ 254, "host" }, .{ 255, "nowhere" } };
const groups = [_]Entry{.{ 0, "default" }};
const address_protocols = [_]Entry{ .{ 0, "unspec" }, .{ 1, "kernel_lo" }, .{ 2, "kernel_ra" }, .{ 3, "kernel_ll" } };
const realms = [_]Entry{.{ 0, "cosmos" }};
const fields = [_]Entry{};
pub const Names = enum { protocol, table, scope, group, address_protocol, realm, field };
var loaded: [7]?[]const Entry = @splat(null);

/// The built-in names, after those of /etc/iproute2.
fn entries(what: Names) []const Entry {
    const slot = &loaded[@intFromEnum(what)];
    if (slot.*) |l| return l;
    const file: []const u8, const fixed: []const Entry = switch (what) {
        .protocol => .{ "rt_protos", &protocols },
        .table => .{ "rt_tables", &tables },
        .scope => .{ "rt_scopes", &scopes },
        .group => .{ "group", &groups },
        .address_protocol => .{ "rt_addrprotos", &address_protocols },
        .realm => .{ "rt_realms", &realms },
        .field => .{ "rt_dsfield", &fields },
    };
    var o = u.Vec(Entry).init(u.alloc);
    for ([_][]const u8{ "/etc/iproute2/", "/usr/share/iproute2/", "/usr/lib/iproute2/" }) |dir| {
        const d = contents(print("{s}{s}", .{ dir, file })) orelse continue;
        var lines = std.mem.splitScalar(u8, d, '\n');
        while (lines.next()) |l| {
            var w = std.mem.tokenizeAny(u8, std.mem.sliceTo(l, '#'), " \t\r");
            const n = parseNumber(u32, w.next() orelse continue) orelse continue;
            o.push(.{ n, w.next() orelse continue });
        }
        break;
    }
    o.pushSlice(fixed);
    slot.* = o.items;
    return o.items;
}
pub fn nameOf(what: Names, n: u32) []const u8 {
    if (!numeric) for (entries(what)) |e| if (e[0] == n) return e[1];
    return switch (what) {
        .address_protocol, .field => print("0x{x:0>2}", .{n}),
        else => print("{d}", .{n}),
    };
}
pub fn numberOf(what: Names, s: []const u8) ?u32 {
    for (entries(what)) |e| if (same(e[1], s)) return e[0];
    return parseNumber(u32, s);
}
pub fn falsehood(key: []const u8) void {
    name_(key);
    separate();
    u.out("false");
}
pub fn glob(pattern: []const u8, s: []const u8) bool {
    return c.fnmatch(u.zstr(pattern).ptr, u.zstr(s).ptr, 0) == 0;
}
