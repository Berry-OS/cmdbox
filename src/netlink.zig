// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Netlink: requests, dumps and attributes, for ip and ss.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");

pub const F = struct {
    pub const request = 1;
    pub const ack = 4;
    pub const dump = 0x300;
    pub const replace = 0x100;
    pub const excl = 0x200;
    pub const create = 0x400;
    pub const append = 0x800;
};

/// One request: header, fixed part, attributes.
pub const Request = struct {
    buf: u.Vec(u8),

    pub fn init(kind: u16, flags: u16, fixed: anytype) Request {
        var r = Request{ .buf = .init(u.alloc) };
        r.buf.pushSlice(std.mem.asBytes(&linux.nlmsghdr{ .len = 0, .type = @enumFromInt(kind), .flags = flags | F.request, .seq = 0, .pid = 0 }));
        r.buf.pushSlice(std.mem.asBytes(&fixed));
        r.pad();
        return r;
    }
    fn pad(self: *Request) void {
        while (self.buf.items.len % 4 != 0) self.buf.push(0);
    }
    /// The fixed part, to be changed after the fact.
    pub fn body(self: *Request, comptime T: type) *align(1) T {
        return @ptrCast(self.buf.items.ptr + 16);
    }
    pub fn put(self: *Request, kind: u16, d: []const u8) void {
        self.end(self.data(kind, d));
    }
    fn data(self: *Request, kind: u16, d: []const u8) usize {
        const at = self.nest(kind);
        self.buf.pushSlice(d);
        return at;
    }
    pub fn int(self: *Request, comptime T: type, kind: u16, v: T) void {
        self.put(kind, std.mem.asBytes(&v));
    }
    pub fn str(self: *Request, kind: u16, s: []const u8) void {
        const at = self.data(kind, s);
        self.buf.push(0);
        self.end(at);
    }
    pub fn nest(self: *Request, kind: u16) usize {
        const at = self.buf.items.len;
        self.buf.pushSlice(&.{ 0, 0, @truncate(kind), @truncate(kind >> 8) });
        if (std.mem.nativeToLittle(u16, 1) != 1) std.mem.reverse(u8, self.buf.items[at + 2 ..][0..2]);
        return at;
    }
    pub fn end(self: *Request, at: usize) void {
        const n: u16 = @intCast(self.buf.items.len - at);
        self.buf.items[at..][0..2].* = @bitCast(n);
        self.pad();
    }
};

pub const Message = struct {
    kind: u16,
    flags: u16,
    data: []const u8,

    /// The fixed part; missing bytes read as zero.
    pub fn head(self: Message, comptime T: type) T {
        var t = std.mem.zeroes(T);
        const n = @min(@sizeOf(T), self.data.len);
        @memcpy(std.mem.asBytes(&t)[0..n], self.data[0..n]);
        return t;
    }
    pub fn attrs(self: Message, comptime T: type) Attrs {
        const n = std.mem.alignForward(usize, @sizeOf(T), 4);
        return .{ .data = if (n < self.data.len) self.data[n..] else "" };
    }
};

pub const Attr = struct { kind: u16, data: []const u8 };
pub const Attrs = struct {
    data: []const u8 = "",

    pub fn next(self: *Attrs) ?Attr {
        if (self.data.len < 4) return null;
        const n: usize = @as(u16, @bitCast(self.data[0..2].*));
        if (n < 4 or n > self.data.len) return null;
        const a = Attr{ .kind = @as(u16, @bitCast(self.data[2..4].*)) & 0x3fff, .data = self.data[4..n] };
        self.data = self.data[@min(std.mem.alignForward(usize, n, 4), self.data.len)..];
        return a;
    }
    pub fn get(self: Attrs, kind: u16) ?[]const u8 {
        var it = self;
        while (it.next()) |a| if (a.kind == kind) return a.data;
        return null;
    }
    pub fn int(self: Attrs, comptime T: type, kind: u16) ?T {
        const d = self.get(kind) orelse return null;
        if (d.len < @sizeOf(T)) return null;
        return @bitCast(d[0..@sizeOf(T)].*);
    }
    pub fn str(self: Attrs, kind: u16) ?[]const u8 {
        const d = self.get(kind) orelse return null;
        return std.mem.sliceTo(d, 0);
    }
    pub fn sub(self: Attrs, kind: u16) ?Attrs {
        return .{ .data = self.get(kind) orelse return null };
    }
};

pub const Socket = struct {
    fd: i32,
    seq: u32 = 1,
    buf: []align(8) u8,
    left: []const u8 = "",
    done: bool = false,
    problem: linux.E = .SUCCESS,
    watching: bool = false, // takes the answers to others too
    explained: bool = false, // the kernel has said why

    pub fn open(protocol: u32, groups: u32) ?Socket {
        const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, protocol);
        if (!u.ok(rc)) return null;
        const fd: i32 = @intCast(rc);
        const one: u32 = 1;
        const big: u32 = 1 << 20;
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&big), 4);
        _ = linux.setsockopt(fd, 270, 11, std.mem.asBytes(&one), 4); // extended errors
        var addr = linux.sockaddr.nl{ .pid = 0, .groups = groups };
        if (!u.ok(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl)))) {
            _ = linux.close(fd);
            return null;
        }
        return .{ .fd = fd, .watching = groups != 0, .buf = u.alloc.alignedAlloc(u8, .@"8", 1 << 17) catch @panic("out of memory") };
    }
    pub fn close(self: *Socket) void {
        _ = linux.close(self.fd);
        u.alloc.free(self.buf);
    }
    pub fn send(self: *Socket, r: *Request) bool {
        const h: *align(1) linux.nlmsghdr = @ptrCast(r.buf.items.ptr);
        self.seq += 1;
        h.len = @intCast(r.buf.items.len);
        h.seq = self.seq;
        self.done = false;
        self.left = "";
        self.problem = .SUCCESS;
        const rc = linux.sendto(self.fd, r.buf.items.ptr, r.buf.items.len, 0, null, 0);
        r.buf.deinit();
        if (u.ok(rc)) return true;
        self.problem = u.errno(rc);
        return false;
    }
    fn fill(self: *Socket) bool {
        while (true) {
            const rc = linux.recvfrom(self.fd, self.buf.ptr, self.buf.len, 0, null, null);
            if (u.ok(rc)) {
                self.left = self.buf[0..rc];
                return rc > 0;
            }
            switch (u.errno(rc)) {
                .INTR, .NOBUFS => {},
                else => |e| {
                    self.problem = e;
                    return false;
                },
            }
        }
    }
    /// Any message, as for a monitor; the data is valid until the next call.
    pub fn receive(self: *Socket) ?Message {
        while (true) {
            if (self.left.len < 16) if (!self.fill()) return null;
            const h: linux.nlmsghdr = @bitCast(self.left[0..16].*);
            if (h.len < 16 or h.len > self.left.len) {
                self.left = "";
                continue;
            }
            const m = Message{ .kind = @intFromEnum(h.type), .flags = h.flags, .data = self.left[16..h.len] };
            self.left = self.left[@min(std.mem.alignForward(usize, h.len, 4), self.left.len)..];
            if (!self.watching and h.seq != self.seq and h.seq != 0) continue;
            return m;
        }
    }
    /// The next answer to the request; null at the end, or on an error (`problem`).
    pub fn answer(self: *Socket) ?Message {
        if (self.done) return null;
        const m = self.receive() orelse return null;
        switch (m.kind) {
            2, 3 => { // error (or acknowledgement), end of a dump
                self.done = true;
                if (m.data.len >= 4) {
                    const code: i32 = @bitCast(m.data[0..4].*);
                    if (code < 0) self.problem = @enumFromInt(@as(u16, @intCast(@min(-@as(i64, code), 4095))));
                    self.explain(m, code);
                }
                return null;
            },
            else => return m,
        }
    }
    fn explain(self: *Socket, m: Message, code: i32) void {
        self.explained = false;
        if (m.flags & 0x200 == 0) return;
        var at: usize = 4;
        if (m.kind == 2) {
            if (m.data.len < 20) return;
            const len: usize = @as(u32, @bitCast(m.data[4..8].*));
            at = 4 + if (m.flags & 0x100 != 0) 16 else std.mem.alignForward(usize, len, 4);
        }
        if (at >= m.data.len) return;
        const why = (Attrs{ .data = m.data[at..] }).str(1) orelse return;
        u.errf("{s}: {s}{s}\n", .{ @as([]const u8, if (code == 0) "Warning" else "Error"), why, @as([]const u8, if (std.mem.endsWith(u8, why, ".")) "" else ".") });
        self.explained = true;
    }
    /// Send a change and wait for the verdict; false after a message.
    pub fn change(self: *Socket, r: *Request) bool {
        const h: *align(1) linux.nlmsghdr = @ptrCast(r.buf.items.ptr);
        h.flags |= F.ack;
        if (self.send(r)) while (self.answer()) |_| {};
        return self.good();
    }
    /// False after telling what went wrong.
    pub fn good(self: *Socket) bool {
        if (self.problem == .SUCCESS) return true;
        if (!self.explained) u.errf("RTNETLINK answers: {s}\n", .{u.strerr(self.problem)});
        self.explained = false;
        return false;
    }
};
