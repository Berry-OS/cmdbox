// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// IPv4 and IPv6 addresses for the network applets: parsing, printing,
// socket addresses and name resolution.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const c = @cImport({
    @cInclude("netdb.h");
    @cInclude("net/if.h");
});

pub const Family = enum { any, v4, v6 };

pub const SockAddr = extern union {
    in: linux.sockaddr.in,
    in6: linux.sockaddr.in6,

    pub fn ptr(self: *SockAddr) *linux.sockaddr {
        return @ptrCast(self);
    }
    pub fn addr(self: *const SockAddr) Addr {
        if (self.in.family == linux.AF.INET6) return .{ .v6 = true, .bytes = self.in6.addr, .scope = self.in6.scope_id };
        return fromV4(@bitCast(self.in.addr));
    }
    pub fn port(self: *const SockAddr) u16 {
        return std.mem.bigToNative(u16, self.in.port);
    }
};

pub const Addr = struct {
    v6: bool = false,
    bytes: [16]u8 = @splat(0), // IPv4: the first four
    scope: u32 = 0,

    pub fn slice(self: *const Addr) []const u8 {
        return self.bytes[0..if (self.v6) 16 else 4];
    }
    pub fn eql(self: Addr, other: Addr) bool {
        return self.v6 == other.v6 and std.mem.eql(u8, self.slice(), other.slice());
    }
    pub fn family(self: Addr) u32 {
        return if (self.v6) linux.AF.INET6 else linux.AF.INET;
    }
    pub fn linkLocal(self: Addr) bool {
        return self.v6 and (self.bytes[0] == 0xfe and self.bytes[1] & 0xc0 == 0x80 or self.bytes[0] == 0xff and self.bytes[1] & 15 <= 2);
    }
    pub fn sock(self: Addr, prt: u16) SockAddr {
        const p = std.mem.nativeToBig(u16, prt);
        if (self.v6) return .{ .in6 = .{ .port = p, .flowinfo = 0, .addr = self.bytes, .scope_id = self.scope } };
        return .{ .in = .{ .port = p, .addr = @bitCast(self.bytes[0..4].*) } };
    }
    pub fn sockLen(self: Addr) linux.socklen_t {
        return if (self.v6) @sizeOf(linux.sockaddr.in6) else @sizeOf(linux.sockaddr.in);
    }
    /// "192.0.2.1", "2001:db8::1", "fe80::1%eth0"
    pub fn text(self: Addr) []const u8 {
        if (!self.v6) return std.fmt.allocPrint(u.alloc, "{d}.{d}.{d}.{d}", .{ self.bytes[0], self.bytes[1], self.bytes[2], self.bytes[3] }) catch "";
        const t = fmtV6(self.bytes);
        if (self.scope == 0) return t;
        var name: [c.IF_NAMESIZE]u8 = undefined;
        if (c.if_indextoname(self.scope, &name) == null) return std.fmt.allocPrint(u.alloc, "{s}%{d}", .{ t, self.scope }) catch t;
        return std.fmt.allocPrint(u.alloc, "{s}%{s}", .{ t, std.mem.sliceTo(&name, 0) }) catch t;
    }
    /// The name asked for in a reverse lookup.
    pub fn arpa(self: Addr) []const u8 {
        const b = &self.bytes;
        if (!self.v6) return std.fmt.allocPrint(u.alloc, "{d}.{d}.{d}.{d}.in-addr.arpa", .{ b[3], b[2], b[1], b[0] }) catch "";
        var o = u.Vec(u8).init(u.alloc);
        var i: usize = 16;
        while (i > 0) {
            i -= 1;
            const hex = "0123456789abcdef";
            o.pushSlice(&[_]u8{ hex[b[i] & 15], '.', hex[b[i] >> 4], '.' });
        }
        o.pushSlice("ip6.arpa");
        return o.items;
    }
};

pub fn fromV4(a: [4]u8) Addr {
    var r = Addr{};
    r.bytes[0..4].* = a;
    return r;
}

pub fn parseV4(s: []const u8) ?[4]u8 {
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (it.next()) |p| {
        if (n >= 4 or p.len == 0) return null;
        parts[n] = std.fmt.parseInt(u8, p, 10) catch return null;
        n += 1;
    }
    return if (n == 4) parts else null;
}

pub fn parseV6(s: []const u8) ?[16]u8 {
    var groups: [8]u16 = undefined;
    var n: usize = 0;
    var gap: ?usize = null;
    var rest = s;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
    }
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        if (end == rest.len and std.mem.indexOfScalar(u8, part, '.') != null) { // ::ffff:192.0.2.1
            const v4 = parseV4(part) orelse return null;
            if (n > 6) return null;
            groups[n] = @as(u16, v4[0]) << 8 | v4[1];
            groups[n + 1] = @as(u16, v4[2]) << 8 | v4[3];
            n += 2;
            break;
        }
        if (part.len == 0 or part.len > 4 or n >= 8) return null;
        for (part) |ch| if (!std.ascii.isHex(ch)) return null;
        groups[n] = std.fmt.parseInt(u16, part, 16) catch return null;
        n += 1;
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
        if (rest.len == 0) return null; // "1:"
        if (rest[0] == ':') {
            if (gap != null) return null;
            gap = n;
            rest = rest[1..];
        }
    }
    if (if (gap == null) n != 8 else n > 7) return null;
    var out: [16]u8 = @splat(0);
    const g = gap orelse n;
    for (groups[0..n], 0..) |v, i| {
        const at = if (i < g) i else 8 - n + i;
        std.mem.writeInt(u16, out[at * 2 ..][0..2], v, .big);
    }
    return out;
}

/// RFC 5952: the longest run of zero groups becomes "::"
pub fn fmtV6(a: [16]u8) []const u8 {
    if (std.mem.eql(u8, a[0..12], &([_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff }))) // IPv4-mapped
        return std.fmt.allocPrint(u.alloc, "::ffff:{d}.{d}.{d}.{d}", .{ a[12], a[13], a[14], a[15] }) catch "";
    var groups: [8]u16 = undefined;
    for (0..8) |i| groups[i] = std.mem.readInt(u16, a[i * 2 ..][0..2], .big);
    var best_start: usize = 8;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        var j = i;
        while (j < 8 and groups[j] == 0) j += 1;
        if (j - i > best_len) {
            best_len = j - i;
            best_start = i;
        }
        i = @max(j, i + 1);
    }
    var o = u.Vec(u8).init(u.alloc);
    i = 0;
    while (i < 8) {
        if (best_len >= 2 and i == best_start) {
            o.pushSlice("::");
            i += best_len;
            continue;
        }
        if (o.items.len > 0 and o.items[o.items.len - 1] != ':') o.push(':');
        o.pushSlice(std.fmt.allocPrint(u.alloc, "{x}", .{groups[i]}) catch "");
        i += 1;
    }
    return o.items;
}

pub fn ifIndex(name: []const u8) ?u32 {
    const n = c.if_nametoindex(u.zstr(name).ptr);
    return if (n == 0) null else n;
}

/// A numeric address; IPv6 may be in brackets and carry a zone ("%eth0").
pub fn parse(text_in: []const u8) ?Addr {
    var s = text_in;
    if (parseV4(s)) |a| return fromV4(a);
    if (s.len > 2 and s[0] == '[' and s[s.len - 1] == ']') s = s[1 .. s.len - 1];
    var scope: u32 = 0;
    if (std.mem.indexOfScalar(u8, s, '%')) |i| {
        const zone = s[i + 1 ..];
        scope = ifIndex(zone) orelse std.fmt.parseInt(u32, zone, 10) catch return null;
        s = s[0..i];
    }
    return .{ .v6 = true, .bytes = parseV6(s) orelse return null, .scope = scope };
}

/// Every address of a host, the best one first (RFC 6724, by the C library).
pub fn resolveAll(name: []const u8, fam: Family) []Addr {
    var out = u.Vec(Addr).init(u.alloc);
    if (parse(name)) |a| {
        if (fam == .any or (fam == .v6) == a.v6) out.push(a);
        return out.items;
    }
    const hints = std.mem.zeroInit(c.struct_addrinfo, .{
        .ai_family = switch (fam) {
            .any => c.AF_UNSPEC,
            .v4 => c.AF_INET,
            .v6 => c.AF_INET6,
        },
        .ai_socktype = c.SOCK_STREAM,
    });
    var list: [*c]c.struct_addrinfo = null;
    if (c.getaddrinfo(u.zstr(name).ptr, null, &hints, &list) != 0) return out.items;
    defer c.freeaddrinfo(list);
    var ai = list;
    while (ai != null) : (ai = ai.*.ai_next) {
        var sa: SockAddr = undefined;
        const n: usize = @intCast(ai.*.ai_addrlen);
        if (n > @sizeOf(SockAddr) or ai.*.ai_family != c.AF_INET and ai.*.ai_family != c.AF_INET6) continue;
        const src: [*]const u8 = @ptrCast(ai.*.ai_addr);
        @memcpy(std.mem.asBytes(&sa)[0..n], src[0..n]);
        out.push(sa.addr());
    }
    return out.items;
}

pub fn resolve(name: []const u8, fam: Family) ?Addr {
    const all = resolveAll(name, fam);
    return if (all.len > 0) all[0] else null;
}

/// "host", "host:port", "2001:db8::1" or "[2001:db8::1]:port"
pub fn splitPort(s: []const u8, port: *u16) []const u8 {
    if (s.len > 0 and s[0] == '[') {
        const e = std.mem.indexOfScalar(u8, s, ']') orelse return s;
        if (e + 1 < s.len and s[e + 1] == ':') port.* = std.fmt.parseInt(u16, s[e + 2 ..], 10) catch port.*;
        return s[1..e];
    }
    const i = std.mem.indexOfScalar(u8, s, ':') orelse return s;
    if (std.mem.indexOfScalarPos(u8, s, i + 1, ':') != null) return s;
    port.* = std.fmt.parseInt(u16, s[i + 1 ..], 10) catch port.*;
    return s[0..i];
}

/// Send through one interface (-I): bound to it, or without the privilege
/// for that, as the interface to leave by.
pub fn useInterface(fd: i32, v6: bool, name: []const u8, index: u32) void {
    if (u.ok(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.BINDTODEVICE, name.ptr, @intCast(name.len)))) return;
    const be = std.mem.nativeToBig(u32, index);
    _ = linux.setsockopt(fd, if (v6) linux.IPPROTO.IPV6 else linux.IPPROTO.IP, if (v6) 76 else 50, std.mem.asBytes(&be), 4); // IPV6_UNICAST_IF, IP_UNICAST_IF
}
