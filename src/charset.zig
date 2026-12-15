// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// charset.zig - legacy encodings for archive member names (Windows ZIP etc.)
const std = @import("std");
const u = @import("util.zig");
const t = @import("charset_tables.zig");

pub const Charset = enum { auto, utf8, cp932, eucjp, cp437, latin1 };

pub fn parse(name: []const u8) ?Charset {
    var buf: [32]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return null;
    for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const n = buf[0..name.len];
    const tab = [_]struct { []const u8, Charset }{
        .{ "auto", .auto },       .{ "utf-8", .utf8 },        .{ "utf8", .utf8 },
        .{ "cp932", .cp932 },     .{ "ms932", .cp932 },       .{ "windows-31j", .cp932 },
        .{ "sjis", .cp932 },      .{ "shift_jis", .cp932 },   .{ "shift-jis", .cp932 },
        .{ "shiftjis", .cp932 },  .{ "ms_kanji", .cp932 },    .{ "csshiftjis", .cp932 },
        .{ "euc-jp", .eucjp },    .{ "eucjp", .eucjp },       .{ "ujis", .eucjp },
        .{ "cp437", .cp437 },     .{ "ibm437", .cp437 },      .{ "437", .cp437 },
        .{ "latin1", .latin1 },   .{ "iso-8859-1", .latin1 }, .{ "iso8859-1", .latin1 },
    };
    for (tab) |e| if (std.mem.eql(u8, e[0], n)) return e[1];
    return null;
}

pub fn validUtf8(s: []const u8) bool {
    return std.unicode.utf8ValidateSlice(s);
}
fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

fn isSjisLead(c: u8) bool {
    return (c >= 0x81 and c <= 0x9f) or (c >= 0xe0 and c <= 0xfc);
}
fn sjisLookup(lead: u8, trail: u8) u16 {
    if (!isSjisLead(lead) or trail < 0x40 or trail > 0xfc) return 0;
    const row: usize = if (lead <= 0x9f) lead - 0x81 else lead - 0xe0 + 31;
    return t.cp932_double[row * 189 + (trail - 0x40)];
}
/// decode one CP932 character: returns (codepoint, bytes consumed) or null
fn sjisNext(s: []const u8, i: usize) ?struct { u21, usize } {
    const c = s[i];
    if (c < 0x80) return .{ c, 1 };
    if (c >= 0xa1 and c <= 0xdf) return .{ 0xff61 + @as(u21, c - 0xa1), 1 };
    if (isSjisLead(c) and i + 1 < s.len) {
        const v = sjisLookup(c, s[i + 1]);
        if (v != 0) return .{ v, 2 };
    }
    return null;
}
fn eucNext(s: []const u8, i: usize) ?struct { u21, usize } {
    const c = s[i];
    if (c < 0x80) return .{ c, 1 };
    if (c == 0x8e and i + 1 < s.len and s[i + 1] >= 0xa1 and s[i + 1] <= 0xdf) return .{ 0xff61 + @as(u21, s[i + 1] - 0xa1), 2 };
    if (c >= 0xa1 and c <= 0xfe and i + 1 < s.len and s[i + 1] >= 0xa1 and s[i + 1] <= 0xfe) {
        // JIS X 0208 row/cell -> Shift_JIS bytes
        const r: u32 = c - 0xa0;
        const k: u32 = s[i + 1] - 0xa0;
        const lead: u32 = (if (r <= 62) (r + 1) / 2 + 0x80 else (r + 1) / 2 + 0xc0);
        const trail: u32 = if (r & 1 == 1) (if (k <= 63) k + 0x3f else k + 0x40) else k + 0x9e;
        if (lead > 0xff or trail > 0xff) return null;
        const v = sjisLookup(@intCast(lead), @intCast(trail));
        if (v != 0) return .{ v, 2 };
    }
    return null;
}

pub fn validCp932(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const r = sjisNext(s, i) orelse return false;
        i += r[1];
    }
    return true;
}
pub fn validEucjp(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const r = eucNext(s, i) orelse return false;
        i += r[1];
    }
    return true;
}

fn put(out: *u.Vec(u8), cp: u21) void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch {
        out.pushSlice("\xef\xbf\xbd");
        return;
    };
    out.pushSlice(b[0..n]);
}

/// Guess the encoding of an undeclared name. UTF-8 wins when valid, then the
/// Japanese Windows code page, then EUC-JP, finally CP437 (the ZIP default).
pub fn detect(s: []const u8) Charset {
    if (isAscii(s)) return .utf8;
    if (validUtf8(s)) return .utf8;
    if (validCp932(s)) return .cp932;
    if (validEucjp(s)) return .eucjp;
    return .cp437;
}

/// Convert `s` from `cs` into UTF-8. Undecodable bytes become U+FFFD.
pub fn toUtf8(cs_in: Charset, s: []const u8, out: *u.Vec(u8)) void {
    const cs = if (cs_in == .auto) detect(s) else cs_in;
    switch (cs) {
        .auto, .utf8 => {
            if (validUtf8(s)) out.pushSlice(s) else {
                var i: usize = 0;
                while (i < s.len) {
                    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                    if (i + n <= s.len) if (std.unicode.utf8Decode(s[i .. i + n])) |cp| {
                        put(out, cp);
                        i += n;
                        continue;
                    } else |_| {};
                    put(out, 0xfffd);
                    i += 1;
                }
            }
        },
        .cp932, .eucjp => {
            var i: usize = 0;
            while (i < s.len) {
                const r = (if (cs == .cp932) sjisNext(s, i) else eucNext(s, i)) orelse {
                    put(out, 0xfffd);
                    i += 1;
                    continue;
                };
                put(out, r[0]);
                i += r[1];
            }
        },
        .cp437 => for (s) |c| put(out, if (c < 0x80) c else t.cp437[c - 0x80]),
        .latin1 => for (s) |c| put(out, c),
    }
}

// ---- reverse mapping (UTF-8 -> CP932), built on first use ----
const Pair = struct { cp: u16, code: u16 };
var rev: []Pair = &.{};
fn lessPair(_: void, a: Pair, b: Pair) bool {
    return a.cp < b.cp or (a.cp == b.cp and a.code < b.code);
}
fn buildRev() void {
    if (rev.len != 0) return;
    var v = u.Vec(Pair).init(u.alloc);
    for (t.cp932_double, 0..) |cp, idx| {
        if (cp == 0) continue;
        const row = idx / 189;
        const lead: u16 = if (row < 31) @intCast(0x81 + row) else @intCast(0xe0 + row - 31);
        v.push(.{ .cp = cp, .code = (lead << 8) | @as(u16, @intCast(0x40 + idx % 189)) });
    }
    std.mem.sort(Pair, v.items, {}, lessPair);
    rev = v.items;
}
fn revLookup(cp: u21) ?u16 {
    if (cp > 0xffff) return null;
    buildRev();
    var lo: usize = 0;
    var hi: usize = rev.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (rev[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    if (lo < rev.len and rev[lo].cp == cp) return rev[lo].code;
    return null;
}

/// Convert UTF-8 text into `cs`. Returns false if some character cannot be represented.
pub fn fromUtf8(cs: Charset, s: []const u8, out: *u.Vec(u8)) bool {
    if (cs == .utf8 or cs == .auto) {
        out.pushSlice(s);
        return true;
    }
    var view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x80) {
            out.push(@intCast(cp));
            continue;
        }
        switch (cs) {
            .latin1 => {
                if (cp > 0xff) return false;
                out.push(@intCast(cp));
            },
            .cp437 => {
                var found = false;
                for (t.cp437, 0..) |v, i| if (v == cp) {
                    out.push(@intCast(0x80 + i));
                    found = true;
                    break;
                };
                if (!found) return false;
            },
            .cp932 => {
                if (cp >= 0xff61 and cp <= 0xff9f) {
                    out.push(@intCast(0xa1 + (cp - 0xff61)));
                } else {
                    const code = revLookup(cp) orelse return false;
                    out.push(@intCast(code >> 8));
                    out.push(@intCast(code & 0xff));
                }
            },
            else => return false,
        }
    }
    return true;
}
