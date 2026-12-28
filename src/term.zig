// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// What the applets that lay out text need to know about terminals.
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const c = @cImport({
    @cInclude("wchar.h");
});

pub const Size = extern struct { row: u16 = 0, col: u16 = 0, x: u16 = 0, y: u16 = 0 };
pub fn size() ?Size {
    var ws = Size{};
    for ([_]i32{ 1, 2, 0 }) |fd| if (u.ok(linux.ioctl(fd, 0x5413, @intFromPtr(&ws))) and ws.col > 0) return ws;
    return null;
}
pub fn columns() usize {
    if (u.getEnv("COLUMNS")) |v| if (u.toInt(v)) |n| if (n > 0) return @intCast(n);
    return if (size()) |s| s.col else 80;
}
/// Bytes and columns of the character at the start of `s`.
pub fn char(s: []const u8) struct { len: usize, width: usize } {
    if (s[0] < 0x80) return .{ .len = 1, .width = @intFromBool(s[0] >= 32 and s[0] != 127) };
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .len = 1, .width = 1 };
    if (n > s.len) return .{ .len = 1, .width = 1 };
    const cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .len = 1, .width = 1 };
    return .{ .len = n, .width = @intCast(@max(0, c.wcwidth(cp))) };
}
pub fn width(s: []const u8) usize {
    var i: usize = 0;
    var w: usize = 0;
    while (i < s.len) {
        const ch = char(s[i..]);
        i += ch.len;
        w += ch.width;
    }
    return w;
}
/// The part of `s` that fits into `max` columns.
pub fn fit(s: []const u8, max: usize) []const u8 {
    var i: usize = 0;
    var w: usize = 0;
    while (i < s.len) {
        const ch = char(s[i..]);
        if (w + ch.width > max) break;
        i += ch.len;
        w += ch.width;
    }
    return s[0..i];
}
/// The quoted form of a JSON string.
pub fn json(o: *u.Vec(u8), s: []const u8) void {
    o.push('"');
    for (s) |ch| switch (ch) {
        '"', '\\' => o.pushSlice(&.{ '\\', ch }),
        '\n' => o.pushSlice("\\n"),
        '\r' => o.pushSlice("\\r"),
        '\t' => o.pushSlice("\\t"),
        0x08 => o.pushSlice("\\b"),
        0x0c => o.pushSlice("\\f"),
        0...7, 0x0b, 0x0e...0x1f => {
            o.pushSlice("\\u");
            u.putUint(o, ch, 16, 4, '0');
        },
        else => o.push(ch),
    };
    o.push('"');
}
