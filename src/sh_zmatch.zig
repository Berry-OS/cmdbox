// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
//
// The rules are those of compmatch.c of zsh 5.9: Copyright (c) 1999 Sven Wischnowsky, all rights
// reserved; used under the licence of zsh, see packaging/zsh/LICENCE.

// sh_zmatch.zig - what the match specifications of zsh's completion mean: does a word fit what is on
// the line, and what do all words have in common. It gives the results of compmatch.c of zsh 5.9.
const std = @import("std");
const u = @import("util.zig");
const S = @import("sh.zig");
const Allocator = std.mem.Allocator;

/// Everything here lives as long as one completion.
pub var al: Allocator = u.alloc;

fn new(comptime T: type, v: T) *T {
    const p = al.create(T) catch @panic("oom");
    p.* = v;
    return p;
}
fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// ===================== specifications =====================
pub const Class = enum { none, alnum, alpha, ascii, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit, ident, ifs, ifsspace, word };
pub const Range = struct { lo: u21 = 0, hi: u21 = 0, class: Class = .none };
const Kind = enum { any, char, class, not_class, equiv };
pub const Pat = struct { kind: Kind, ch: u21 = 0, set: []const Range = &.{} };
const Pats = []const Pat;

pub const LEFT = 1;
pub const RIGHT = 2;
pub const INTER = 4;
pub const LINE = 8;
pub const Matcher = struct {
    flags: u8,
    line: Pats,
    word: Pats,
    wlen: i32, // -1: `*', -2: `**'
    left: Pats,
    right: Pats,
    fn llen(m: *const Matcher) i32 {
        return @intCast(m.line.len);
    }
    fn lalen(m: *const Matcher) i32 {
        return @intCast(m.left.len);
    }
    fn ralen(m: *const Matcher) i32 {
        return @intCast(m.right.len);
    }
};
pub const Matchers = []const *Matcher;

const Spec = struct {
    s: []const u8,
    i: usize = 0,
    err: []const u8 = "",

    fn at(p: *Spec) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }
    fn pats(p: *Spec, end: u8) ?Pats {
        var o = u.Vec(Pat).init(al);
        while (p.i < p.s.len and (if (end != 0) p.s[p.i] != end else p.s[p.i] != ' ' and p.s[p.i] != '\t' and p.s[p.i] != '\n')) {
            switch (p.s[p.i]) {
                '[', '{' => o.push(p.class() orelse {
                    p.err = "unterminated character class";
                    return null;
                }),
                '?' => {
                    o.push(.{ .kind = .any });
                    p.i += 1;
                },
                '*', '(', ')', '=' => {
                    p.err = std.fmt.allocPrint(al, "invalid pattern character `{c}'", .{p.s[p.i]}) catch "";
                    return null;
                },
                else => {
                    if (p.s[p.i] == '\\' and p.i + 1 < p.s.len) p.i += 1;
                    const ch = charAt(p.s[p.i..]);
                    p.i += ch.len;
                    o.push(.{ .kind = .char, .ch = ch.v });
                },
            }
        }
        return o.items;
    }
    fn class(p: *Spec) ?Pat {
        const equiv = p.s[p.i] == '{';
        const end: u8 = if (equiv) '}' else ']';
        p.i += 1;
        var kind: Kind = if (equiv) .equiv else .class;
        if (!equiv and (p.at() == '!' or p.at() == '^') and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
            kind = .not_class;
            p.i += 1;
        }
        if (p.i >= p.s.len or std.mem.indexOfScalarPos(u8, p.s, p.i + 1, end) == null) return null;
        var o = u.Vec(Range).init(al);
        var first = true;
        while (first or p.at() != end) {
            if (p.i >= p.s.len) return null;
            if (std.mem.startsWith(u8, p.s[p.i..], "[:")) if (std.mem.indexOfPos(u8, p.s, p.i + 2, ":]")) |e| {
                if (std.meta.stringToEnum(Class, p.s[p.i + 2 .. e])) |k| o.push(.{ .class = k }) else if (eql(p.s[p.i + 2 .. e], "IDENT")) o.push(.{ .class = .ident }) else if (eql(p.s[p.i + 2 .. e], "WORD")) o.push(.{ .class = .word });
                p.i = e + 2;
                first = false;
                continue;
            };
            const ch = charAt(p.s[p.i..]);
            p.i += ch.len;
            var hi = ch.v;
            if (p.at() == '-' and p.i + 1 < p.s.len and p.s[p.i + 1] != end) {
                const to = charAt(p.s[p.i + 1 ..]);
                p.i += 1 + to.len;
                hi = to.v;
            }
            o.push(.{ .lo = ch.v, .hi = hi });
            first = false;
        }
        p.i += 1;
        return .{ .kind = kind, .set = o.items };
    }
};
pub const Char = struct { v: u21, len: usize };
pub fn charAt(s: []const u8) Char {
    if (s.len == 0) return .{ .v = 0, .len = 0 };
    if (s[0] < 0x80) return .{ .v = s[0], .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .v = 0x10ff00 + @as(u21, s[0]), .len = 1 };
    if (n > s.len) return .{ .v = 0x10ff00 + @as(u21, s[0]), .len = 1 };
    return .{ .v = std.unicode.utf8Decode(s[0..n]) catch return .{ .v = 0x10ff00 + @as(u21, s[0]), .len = 1 }, .len = n };
}
pub fn encode(o: *u.Vec(u8), ch: u21) void {
    if (ch >= 0x10ff00) return o.push(@truncate(ch));
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(ch, &b) catch return;
    o.pushSlice(b[0..n]);
}

/// The matchers of a specification; null and a message if it is wrong.
pub fn parse(s: []const u8, err: *[]const u8) ?Matchers {
    var o = u.Vec(*Matcher).init(al);
    var p = Spec{ .s = s };
    while (true) {
        while (p.i < s.len and (s[p.i] == ' ' or s[p.i] == '\t' or s[p.i] == '\n')) p.i += 1;
        if (p.i >= s.len) break;
        const flags: u8 = switch (s[p.i]) {
            'b' => LEFT | INTER,
            'l' => LEFT,
            'e' => RIGHT | INTER,
            'r' => RIGHT,
            'm', 'x' => 0,
            'B' => LEFT | INTER | LINE,
            'L' => LEFT | LINE,
            'E' => RIGHT | INTER | LINE,
            'R' => RIGHT | LINE,
            'M' => LINE,
            else => {
                err.* = std.fmt.allocPrint(al, "unknown match specification character `{c}'", .{s[p.i]}) catch "";
                return null;
            },
        };
        if (p.i + 1 >= s.len or s[p.i + 1] != ':') {
            err.* = "missing `:'";
            return null;
        }
        if (s[p.i] == 'x') return o.items;
        p.i += 2;
        if (p.i >= s.len) {
            err.* = "missing patterns";
            return null;
        }
        const both_ends = flags & INTER != 0;
        var left: Pats = &.{};
        var right: Pats = &.{};
        var line: Pats = &.{};
        var both = false;
        if (flags & LEFT != 0 and !both_ends) {
            left = p.pats('|') orelse break;
            both = p.i + 1 < s.len and s[p.i + 1] == '|';
            if (both) p.i += 1;
            p.i += 1;
            if (p.i >= s.len) {
                err.* = if (both) "missing right anchor" else "missing line pattern";
                return null;
            }
        }
        line = p.pats(if (flags & RIGHT != 0 and !both_ends) '|' else '=') orelse break;
        if (both) {
            right = line;
            line = &.{};
        }
        if (flags & RIGHT != 0 and !both_ends) {
            p.i += 1;
            if (p.i >= s.len) {
                err.* = "missing right anchor";
                return null;
            }
            if (s[p.i] == '|') {
                left = line;
                line = &.{};
                p.i += 1;
            }
            right = p.pats('=') orelse break;
        }
        if (p.i >= s.len) {
            err.* = "missing word pattern";
            return null;
        }
        p.i += 1;
        var word: Pats = &.{};
        var wlen: i32 = undefined;
        if (p.at() == '*') {
            if (flags & (LEFT | RIGHT) == 0) {
                err.* = "need anchor for `*'";
                return null;
            }
            p.i += 1;
            wlen = -1;
            if (p.at() == '*') {
                p.i += 1;
                wlen = -2;
            }
        } else {
            word = p.pats(0) orelse break;
            wlen = @intCast(word.len);
            if (word.len == 0 and line.len == 0) {
                err.* = "need non-empty word or line pattern";
                return null;
            }
        }
        o.push(new(Matcher, .{ .flags = flags, .line = line, .word = word, .wlen = wlen, .left = left, .right = right }));
    }
    if (p.err.len > 0) {
        err.* = p.err;
        return null;
    }
    return o.items;
}

fn samePats(x: Pats, y: Pats) bool {
    if (x.len != y.len) return false;
    for (x, y) |a, b| {
        if (a.kind != b.kind or a.ch != b.ch or a.set.len != b.set.len) return false;
        for (a.set, b.set) |r, q| if (!std.meta.eql(r, q)) return false;
    }
    return true;
}
fn sameMatcher(a: *const Matcher, b: *const Matcher) bool {
    return a == b or a.flags == b.flags and a.wlen == b.wlen and samePats(a.line, b.line) and samePats(a.word, b.word) and samePats(a.left, b.left) and samePats(a.right, b.right);
}

pub var stack = u.Vec(Matchers).init(u.alloc); // the matchers now in use
pub var common: []const *Matcher = &.{}; // those that decide what the matches have in common

pub fn addCommon(ms: Matchers) void {
    var o = u.Vec(*Matcher).init(al);
    for (ms) |m| {
        if (m.flags == 0 and m.wlen > 0 and m.line.len > 0 or m.flags == RIGHT and m.wlen < 0 and m.line.len == 0) o.push(m);
    }
    if (o.items.len == 0) return;
    o.pushSlice(common);
    common = o.items;
}
pub fn updateCommon() void {
    var from: usize = 0;
    for (common, 0..) |m, i| {
        const there = outer: for (stack.items) |ms| {
            for (ms) |x| if (sameMatcher(x, m)) break :outer true;
        } else false;
        if (!there) from = i + 1;
    }
    common = common[from..];
}

fn inClass(ch: u21, class: Class) bool {
    const small: u8 = if (ch < 128) @intCast(ch) else 0;
    if (ch < 128) return switch (class) {
        .none => false,
        .alnum => std.ascii.isAlphanumeric(small),
        .alpha => std.ascii.isAlphabetic(small),
        .ascii => true,
        .blank => small == ' ' or small == '\t',
        .cntrl => std.ascii.isControl(small),
        .digit => std.ascii.isDigit(small),
        .graph => small > ' ' and small < 127,
        .lower => std.ascii.isLower(small),
        .print => small >= ' ' and small < 127,
        .punct => small > ' ' and small < 127 and !std.ascii.isAlphanumeric(small),
        .space => std.ascii.isWhitespace(small),
        .upper => std.ascii.isUpper(small),
        .xdigit => std.ascii.isHex(small),
        .ident => std.ascii.isAlphanumeric(small) or small == '_',
        .ifs => std.mem.indexOfScalar(u8, S.getVar("IFS") orelse " \t\n", small) != null,
        .ifsspace => small == ' ' or small == '\t' or small == '\n',
        .word => std.ascii.isAlphanumeric(small) or std.mem.indexOfScalar(u8, S.getVar("WORDCHARS") orelse "", small) != null,
    };
    return switch (class) {
        .lower => S.upperOf(ch) != ch,
        .upper => S.lowerOf(ch) != ch,
        .alnum, .alpha, .graph, .print, .word => ch < 0x10ff00,
        else => false,
    };
}
/// In a set: which one of its characters it is (counted from 1), and by which class.
fn inSet(set: []const Range, ch: u21, class: *Class) u32 {
    var n: u32 = 1;
    for (set) |r| {
        if (r.class != .none) {
            if (inClass(ch, r.class)) {
                class.* = r.class;
                return n;
            }
        } else {
            if (ch >= r.lo and ch <= r.hi) return n + (ch - r.lo);
            if (r.hi > r.lo) n += r.hi - r.lo;
        }
        n += 1;
    }
    return 0;
}
pub fn match1(p: Pat, ch: u21, class: *Class) u32 {
    class.* = .none;
    return switch (p.kind) {
        .any => 1,
        .char => @intFromBool(p.ch == ch),
        .class => @intFromBool(inSet(p.set, ch, class) != 0),
        .not_class => @intFromBool(inSet(p.set, ch, class) == 0),
        .equiv => inSet(p.set, ch, class),
    };
}
/// The character of the line that belongs to one of the word.
pub fn equivalent(line: Pat, index: u32, class: Class, ch: u21) ?u21 {
    var n = index;
    var there: Class = .none;
    for (line.set) |r| {
        if (r.class == .none) {
            const w: u32 = if (r.hi > r.lo) r.hi - r.lo else 0;
            if (n - 1 <= w) return @intCast(r.lo + (n - 1));
            n -= w;
        } else if (n == 1) {
            there = r.class;
            break;
        }
        n -= 1;
        if (n == 0) return null;
    } else return null;
    if (class == .upper and there == .lower) return S.lowerOf(ch);
    if (class == .lower and there == .upper) return S.upperOf(ch);
    return if (class == there) ch else null;
}
fn otherCase(a: Class, b: Class, x: u21, y: u21) bool {
    if (a == b) return true;
    if ((a == .lower or a == .upper) and (b == .lower or b == .upper)) return S.lowerOf(x) == S.lowerOf(y);
    return false;
}
fn fits(p: Pats, s0: []const u8, wp: Pats, ws0: []const u8) bool {
    var s = s0;
    var ws = ws0;
    var i: usize = 0;
    var mt: Class = .none;
    var wt: Class = .none;
    while (i < p.len and i < wp.len and s.len > 0 and ws.len > 0) : (i += 1) {
        const wc = charAt(ws);
        const wind = match1(wp[i], wc.v, &wt);
        if (wind == 0) return false;
        const ch = charAt(s);
        if (p[i].kind != .any or wp[i].kind != .any) {
            const ind = match1(p[i], ch.v, &mt);
            if (ind == 0 or ind != wind or !otherCase(mt, wt, ch.v, wc.v)) return false;
        }
        s = s[ch.len..];
        ws = ws[wc.len..];
    }
    var k = i;
    while (k < p.len and s.len > 0) : (k += 1) {
        const ch = charAt(s);
        if (match1(p[k], ch.v, &mt) == 0) return false;
        s = s[ch.len..];
    }
    k = i;
    while (k < wp.len and ws.len > 0) : (k += 1) {
        const ch = charAt(ws);
        if (match1(wp[k], ch.v, &mt) == 0) return false;
        ws = ws[ch.len..];
    }
    return true;
}
pub fn fit(p: Pats, s: []const u8) bool {
    return fits(p, s, &.{}, "");
}

// ===================== the parts of a match =====================
pub const F_MISS = 1;
pub const F_DIFF = 2;
pub const F_SUF = 4;
pub const F_MID = 8;
pub const F_NEW = 16;
pub const F_LINE = 32;
pub const F_JOIN = 64;
pub const F_MATCHED = 128;
pub const F_SKIP = 256;
pub const Part = struct {
    next: ?*Part = null,
    min: i32 = 0,
    max: i32 = 0,
    line: ?[*]const u8 = null,
    llen: i32 = 0,
    word: ?[*]const u8 = null,
    wlen: i32 = 0,
    orig: ?[*]const u8 = null,
    olen: i32 = 0,
    slen: i32 = 0,
    flags: u32 = 0,
    prefix: ?*Part = null,
    suffix: ?*Part = null,
};
pub fn cut(p: ?[*]const u8, n: i32) []const u8 {
    return if (p) |x| (if (n > 0) x[0..@intCast(n)] else "") else "";
}
pub fn part(l: ?[*]const u8, ll: i32, w: ?[*]const u8, wl: i32, o: ?[*]const u8, ol: i32, flags: u32) *Part {
    return new(Part, .{ .line = l, .llen = ll, .word = w, .wlen = wl, .orig = o, .olen = ol, .flags = flags });
}
pub fn copyParts(from: ?*Part, deep: bool) ?*Part {
    var first: ?*Part = null;
    var at = &first;
    var l = from;
    while (l) |x| : (l = x.next) {
        const t = new(Part, x.*);
        if (deep) {
            t.prefix = copyParts(t.prefix, false);
            t.suffix = copyParts(t.suffix, false);
        }
        at.* = t;
        at = &t.next;
    }
    at.* = null;
    return first;
}
pub fn lengthOf(l: *Part) i32 {
    var len = if (l.flags & F_LINE != 0) l.llen else l.wlen;
    if (l.olen != 0 and (if (l.flags & F_SUF != 0) l.suffix else l.prefix) == null) return len + l.olen;
    for ([2]?*Part{ l.prefix, l.suffix }) |sub| {
        var p = sub;
        while (p) |x| : (p = x.next) len += if (x.flags & F_LINE != 0) x.llen else x.wlen;
    }
    return len;
}
pub fn setLengths(list: ?*Part, both: bool) void {
    var l = list;
    while (l) |x| : (l = x.next) {
        x.min = lengthOf(x);
        if (both) x.max = x.min;
    }
}
pub fn markMatched(list: ?*Part) void {
    var l = list;
    while (l) |x| : (l = x.next) {
        x.flags |= F_MATCHED;
        markMatched(x.prefix);
        markMatched(x.suffix);
    }
}
pub fn reversed(list: ?*Part) ?*Part {
    var r: ?*Part = null;
    var p = list;
    while (p) |x| {
        p = x.next;
        x.next = r;
        r = x;
    }
    return r;
}
pub fn lastOf(p: *Part) *Part {
    var x = p;
    while (x.next) |n| x = n;
    return x;
}

pub var buf = u.Vec(u8).init(u.alloc);
pub var parts: ?*Part = null;
pub var last_part: ?*Part = null;
pub var subs: ?*Part = null;
var last_sub: ?*Part = null;

fn addStr(m: ?*const Matcher, l: []const u8, w0: []const u8, sfx: bool) void {
    const w = if (m != null and m.?.flags & LINE != 0) l else w0;
    if (w.len == 0) return;
    buf.pushSlice(w);
    if (!sfx) return;
    std.mem.copyBackwards(u8, buf.items[w.len..], buf.items[0 .. buf.items.len - w.len]);
    @memcpy(buf.items[0..w.len], w);
}

/// Split a string at the anchors of `r:|x=*' matchers. `plen`: how much of it is on the line.
pub fn split(str: [*]const u8, len0: i32, plen0: i32, last: ?*?*Part, rest: ?*?*Part) *Part {
    var first: ?*Part = null;
    var at = &first;
    var n: ?*Part = null;
    var len = len0;
    var plen = plen0;
    var op = plen0;
    var p: usize = 0;
    var s: usize = 0;
    const all = str[0..@intCast(len0)];
    while (len > 0) {
        const hit = for (common) |m| {
            if (m.flags == RIGHT and m.wlen < 0 and m.right.len > 0 and m.line.len == 0 and len >= m.ralen() and s >= m.left.len and
                fit(m.right, all[s..]) and (m.left.len == 0 or fit(m.left, all[s - m.left.len ..]))) break m;
        } else null;
        if (hit) |m| {
            const olen: i32 = @intCast(s - p);
            const x = part(null, m.ralen(), str + s, m.ralen(), null, 0, if (plen <= 0) F_NEW else 0);
            at.* = x;
            if (p != s) x.prefix = part(null, @min(@max(op, 0), olen), str + p, olen, null, 0, 0);
            n = x;
            at = &x.next;
            s += m.right.len;
            len -= m.ralen();
            plen -= m.ralen();
            op -= olen;
            p = s;
        } else {
            s += 1;
            len -= 1;
            plen -= 1;
        }
    }
    if (p != s) {
        const olen: i32 = @intCast(s - p);
        const x = part(null, 0, null, 0, null, 0, if (plen <= 0) F_NEW else 0);
        at.* = x;
        n = x;
        x.prefix = part(null, @min(@max(op, 0), olen), str + p, olen, null, 0, 0);
        if (rest) |r| r.* = x;
    } else if (first == null) {
        const x = part(null, 0, null, 0, null, 0, if (plen <= 0) F_NEW else 0);
        at.* = x;
        n = x;
        if (rest) |r| r.* = x;
    } else if (rest) |r| r.* = null;
    n.?.next = null;
    if (last) |l| l.* = n;
    return first.?;
}

fn addPart(m: ?*const Matcher, l0: ?[*]const u8, w: ?[*]const u8, wl: i32, o: ?[*]const u8, ol: i32, s: [*]const u8, sl: i32, osl: i32, sfx: bool) void {
    const l = if (l0 != null and eql(cut(l0, wl), cut(w, wl))) null else l0;
    var last: ?*Part = null;
    var rest: ?*Part = null;
    var p = split(s, sl, osl, &last, &rest);
    if (rest) |r| if (m != null and m.?.flags & LEFT != 0) {
        r.flags |= F_SUF;
        r.suffix = r.prefix;
        r.prefix = null;
    };
    var lp = last.?;
    if (sfx) {
        lp = p;
        p = reversed(p).?;
    }
    if (subs) |have| {
        if (sfx) {
            if (lp.prefix) |q| lastOf(q).next = have else lp.prefix = have;
            last_sub.?.next = null;
        } else {
            last_sub.?.next = p.prefix;
            p.prefix = have;
        }
        subs = null;
        last_sub = null;
    }
    if (lp.llen != 0 or lp.wlen != 0) {
        lp.next = part(l, wl, w, wl, o, ol, F_NEW);
        lp = lp.next.?;
    } else {
        lp.line = l;
        lp.llen = wl;
        lp.word = w;
        lp.wlen = wl;
        lp.orig = o;
        lp.olen = ol;
    }
    if (o != null or ol != 0) lp.flags &= ~@as(u32, F_NEW);
    if (last_part) |x| x.next = p else parts = p;
    last_part = lp;
}
fn addSub(m: ?*const Matcher, l: ?[*]const u8, ll: i32, w0: ?[*]const u8, wl0: i32) void {
    var w = w0;
    var wl = wl0;
    var flags: u32 = 0;
    if (m != null and m.?.flags & LINE != 0) {
        w = null;
        wl = 0;
        flags = F_LINE;
    }
    if (wl == 0 and ll == 0) return;
    var last: ?*Part = null;
    var n = split(w orelse "", wl, ll, &last, null);
    if (n != last.?) {
        var p = n;
        while (p.next != last) p = p.next.?;
        if (subs) |have| {
            last_sub.?.next = n.prefix;
            n.prefix = have;
        }
        subs = last;
        last_sub = last;
        if (last_part) |x| x.next = n else parts = n;
        p.next = null;
        last_part = p;
        return;
    }
    n = part(l, ll, w, wl, null, 0, flags | (if (m != null and m.?.wlen == -2) @as(u32, F_SKIP) else 0));
    if (last_sub) |x| x.next = n else subs = n;
    last_sub = n;
}

// ===================== braces =====================
pub const Brace = struct { next: ?*Brace = null, prev: ?*Brace = null, str: []const u8, pos: i32, qpos: i32 = 0, curpos: i32 = 0 };
var quoted_braces = false;
fn posOf(b: *Brace) i32 {
    return if (quoted_braces) b.qpos else b.pos;
}

// ===================== matching =====================
const Test = enum { top, inner, inner_sfx };

/// Does the string from the line fit the beginning (or the end) of the word? How much of it; null: no.
/// At the top level what belongs into the line goes to `buf`, and its parts to `parts` and `subs`.
pub fn matchStr(ls: []const u8, ws: []const u8, bpp: ?*?*Brace, bc0: i32, rest_len: ?*i32, sfx: bool, how: Test, partly: bool) ?i32 {
    const top = how == .top;
    var ll: i32 = @intCast(ls.len);
    var lw: i32 = @intCast(ws.len);
    const all_l = ll;
    const all_w = lw;
    var il: i32 = 0;
    var iw: i32 = 0;
    var exact: i32 = 0;
    var wexact: i32 = 0;
    var he = false;
    var lm: ?*const Matcher = null;
    var bc = bc0;
    var bp: ?*Brace = null;
    if (top) {
        buf.items.len = 0;
        parts = null;
        last_part = null;
        subs = null;
        last_sub = null;
        bp = bpp.?.*;
    }
    const ind: i32 = if (sfx) -1 else 0;
    const add: i32 = if (sfx) -1 else 1;
    var l: i32 = if (sfx) ll else 0;
    var w: i32 = if (sfx) lw else 0;
    var ow = w;
    const at = struct {
        fn at(s: []const u8, i: i32) u8 {
            return if (i >= 0 and i < s.len) s[@intCast(i)] else 0;
        }
        fn from(s: []const u8, i: i32) []const u8 {
            return if (i <= 0) s else if (i >= s.len) "" else s[@intCast(i)..];
        }
        fn ptr(s: []const u8, i: i32) [*]const u8 {
            return s.ptr + @as(usize, @intCast(@max(i, 0)));
        }
        fn mid(s: []const u8, i: i32, n: i32) []const u8 {
            return if (n <= 0) "" else s[@intCast(i)..@intCast(i + n)];
        }
    };
    if (top) if (bp) |b| if (bc >= b.pos) {
        b.curpos = bc;
        bp = b.next;
    };
    outer: while (ll > 0) {
        if (!sfx and lw > 0 and (!partly or !top)) {
            const bslash = at.at(ls, l) != at.at(ws, w) and lw > 1 and at.at(ws, w) == '\\' and at.at(ws, w + 1) == at.at(ls, l);
            if (at.at(ls, l) == at.at(ws, w) or bslash) {
                const n: i32 = if (bslash) 2 else 1;
                l += 1;
                w += n;
                il += 1;
                iw += n;
                ll -= 1;
                lw -= n;
                bc += 1;
                exact += 1;
                wexact += n;
                if (top) while (bp) |b| {
                    if (bc < posOf(b)) break;
                    b.curpos = @as(i32, @intCast(buf.items.len)) + (w - ow) + bc0;
                    bp = b.next;
                };
                lm = null;
                he = false;
                continue;
            }
        }
        retry: while (true) {
            var again = false;
            const used = found: {
                var k = stack.items.len;
                while (k > 0) {
                    k -= 1;
                    for (stack.items[k]) |m| {
                        if (lm != null and lm.? == m or (all_l == ll or all_w == lw) and (how == .inner or !top and m.left.len == 0 and m.right.len == 0) and m.wlen < 0) continue;
                        if (m.wlen < 0) {
                            const llen = m.llen();
                            const alen = if (m.flags & LEFT != 0) m.lalen() else m.ralen();
                            const aol = if (m.flags & LEFT != 0) m.ralen() else m.lalen();
                            if (ll < llen + alen or lw < alen + aol) continue;
                            const is_left = m.flags & LEFT != 0;
                            const ap = if (is_left) m.left else m.right;
                            const aop = if (is_left) m.right else m.left;
                            const moff: i32 = if (is_left) alen else 0;
                            const both = is_left != sfx;
                            const loff: i32 = if (is_left) (if (sfx) -llen else alen) else (if (sfx) -(llen + alen) else 0);
                            const aoff: i32 = if (is_left) (if (sfx) -(llen + alen) else 0) else (if (sfx) -alen else llen);
                            if (!fit(m.line, at.from(ls, l + loff))) continue;
                            if (ap.len > 0) {
                                if (!fit(ap, at.from(ls, l + aoff)) or both and (!fit(ap, at.from(ws, w + aoff)) or aol != 0 and aol <= aoff + iw and !fit(aop, at.from(ws, w + aoff - aol)) or !matchParts(at.mid(ls, l + aoff, alen), at.from(ws, w + aoff), alen, partly))) continue;
                            } else if (!both or (if (m.flags & INTER != 0) (if (m.flags & LINE != 0) iw else il) != 0 else il != 0 or iw != 0)) continue;
                            var t = false;
                            var tp = w;
                            var ct: i32 = 0;
                            var ict = lw - alen + 1;
                            // in a suffix the line ends before the anchor while we look for the rest
                            const line_anchor: []const u8 = if (sfx and aoff == -(llen + alen)) "" else at.mid(ls, l + aoff, alen);
                            while (ict > 0) : ({
                                tp += add;
                                ct += 1;
                                ict -= 1;
                            }) {
                                const here = if (both)
                                    ap.len == 0 or top or !fit(ap, at.from(ws, tp + aoff)) or aol != 0 and aol <= aoff + ct + iw and !fit(aop, at.from(ws, tp + aoff - aol))
                                else
                                    fit(ap, at.from(ws, tp - moff)) and (aol == 0 or aol <= iw + ct - moff and fit(aop, at.from(ws, tp - moff - aol))) and (m.wlen == -1 or matchParts(line_anchor, at.from(ws, tp - moff), alen, partly));
                                if (!here) continue;
                                if (!both and m.wlen == -1 and !matchParts(line_anchor, at.from(ws, tp - moff), alen, partly)) break;
                                if (sfx) {
                                    t = matchStr(ls[0..@intCast(l - (llen + alen))], ws[0..@intCast(@max(0, tp - alen))], null, 0, null, true, .inner_sfx, partly) != null;
                                } else t = matchStr(at.from(ls, l + llen + moff), at.from(ws, tp + moff), null, 0, null, false, .inner, partly) != null;
                                if (t or m.wlen == -1 and !both) break;
                            }
                            ict = ct;
                            if (!t) continue;
                            if (top and (!he or llen + alen > 0)) {
                                var ol: i32 = undefined;
                                var op: i32 = undefined;
                                var lp: i32 = undefined;
                                var map: i32 = undefined;
                                var wap: i32 = undefined;
                                var wmp: i32 = undefined;
                                if (sfx) {
                                    op = w;
                                    ol = ow - w;
                                    lp = l - (llen + alen);
                                    map = tp - alen;
                                    wap = if (is_left) tp - alen else w - alen;
                                    wmp = if (is_left) tp else tp - alen;
                                } else {
                                    op = ow;
                                    ol = w - ow;
                                    lp = l;
                                    map = ow;
                                    wap = if (is_left) w else tp;
                                    wmp = if (is_left) w + alen else ow;
                                }
                                if (m.flags & LINE != 0) {
                                    addStr(null, "", at.mid(ws, op, ol), sfx);
                                    addStr(null, "", at.mid(ls, lp, llen + alen), sfx);
                                    addSub(null, null, ol, at.ptr(ws, op), ol);
                                    addSub(null, null, llen + alen, at.ptr(ls, lp), llen + alen);
                                } else if (sfx) {
                                    addStr(null, "", at.mid(ws, map, ct + ol + alen), sfx);
                                    addPart(m, at.ptr(ls, l + aoff), at.ptr(ws, wap), alen, at.ptr(ls, l + loff), llen, at.ptr(ws, op), ol, ol, sfx);
                                    addSub(null, null, 0, at.ptr(ws, wmp), ct);
                                } else {
                                    addStr(null, "", at.mid(ws, map, ct + ol + alen), sfx);
                                    if (both) {
                                        addSub(null, null, ol, at.ptr(ws, op), ol);
                                        ol = -1;
                                    } else ct += ol;
                                    addPart(m, at.ptr(ls, l + aoff), at.ptr(ws, wap), alen, at.ptr(ls, l + loff), llen, at.ptr(ws, wmp), ct, ol, sfx);
                                }
                            }
                            const nl = llen + alen;
                            const nw = alen + ict;
                            l += add * nl;
                            w += add * nw;
                            ll -= nl;
                            il += nl;
                            lw -= nw;
                            iw += nw;
                            bc += nl;
                            exact = 0;
                            if (top) braces(&bp, bc, bc0);
                            ow = w;
                            if (nl == 0 and nw == 0) {
                                lm = m;
                                if (he) break :found false;
                                he = true;
                            } else {
                                lm = null;
                                he = false;
                            }
                            break :found true;
                        } else if (ll >= m.llen() and lw >= m.wlen) {
                            const mll = m.llen();
                            const mwl = m.wlen;
                            const tl = if (sfx) l - mll else l;
                            const tw = if (sfx) w - mwl else w;
                            if (m.flags & (LEFT | RIGHT) == 0 and mll == mwl and eql(at.mid(ls, tl, mll), at.mid(ws, tw, mll))) continue;
                            const til = if (sfx) ll - mll else il;
                            const tiw = if (sfx) lw - mwl else iw;
                            const tll = if (sfx) il + mll else ll;
                            const tlw = if (sfx) iw + mwl else lw;
                            const inside = if (m.flags & INTER != 0) (if (m.flags & LINE != 0) iw else il) != 0 else il != 0 or iw != 0;
                            var t = true;
                            if (m.flags & LEFT != 0) {
                                if (til < m.lalen() or tiw < m.lalen() + m.ralen()) continue;
                                t = if (m.left.len > 0)
                                    fit(m.left, at.from(ls, tl - m.lalen())) and fit(m.left, at.from(ws, tw - m.lalen())) and (m.right.len == 0 or fit(m.right, at.from(ws, tw - m.lalen() - m.ralen())))
                                else
                                    !sfx and !inside;
                            }
                            if (m.flags & RIGHT != 0) {
                                if (tll < mll + m.ralen() or tlw < mwl + m.ralen() + m.lalen()) continue;
                                t = if (m.right.len > 0)
                                    fit(m.right, at.from(ls, tl + mll)) and fit(m.right, at.from(ws, tw + mwl)) and (m.left.len == 0 or fit(m.left, at.from(ws, tw + mwl - m.ralen() - m.lalen())))
                                else
                                    sfx and !inside;
                            }
                            if (!t or !fits(m.line, at.from(ls, tl), m.word, at.from(ws, tw))) continue;
                            if (top) {
                                const from = @min(w, ow);
                                const n: i32 = @intCast(@abs(ow - w));
                                addStr(null, "", at.mid(ws, from, n), sfx);
                                addStr(m, at.mid(ls, tl, mll), at.mid(ws, tw, mwl), sfx);
                                addSub(null, null, 0, at.ptr(ws, from), n);
                                addSub(m, at.ptr(ls, tl), mll, at.ptr(ws, tw), mwl);
                            }
                            l += add * mll;
                            w += add * mwl;
                            il += mll;
                            iw += mwl;
                            ll -= mll;
                            lw -= mwl;
                            bc += mll;
                            exact = 0;
                            if (top) braces(&bp, bc, bc0);
                            ow = w;
                            lm = null;
                            he = false;
                            break :found true;
                        }
                    }
                }
                break :found false;
            };
            if (used) continue :outer;
            if ((top or sfx) and lw > 0) {
                const same_ch = at.at(ls, l + ind) == at.at(ws, w + ind);
                const bslash = !same_ch and lw > 1 and at.at(ws, w + ind) == '\\' and at.at(ws, w + ind + 1) == at.at(ls, l);
                if (same_ch or bslash) {
                    const n: i32 = if (bslash) 2 else 1;
                    l += add;
                    w += add * n;
                    il += 1;
                    iw += n;
                    ll -= 1;
                    lw -= n;
                    bc += 1;
                    if (top) while (bp) |b| {
                        if (bc < posOf(b)) break;
                        b.curpos = @as(i32, @intCast(buf.items.len)) + (if (sfx) ow - w else w - ow) + bc0;
                        bp = b.next;
                    };
                    lm = null;
                    he = false;
                    continue :outer;
                }
            }
            if (lw == 0) break :outer;
            if (exact > 0 and !partly) {
                // back to before what was the same, now with the matchers first
                il -= exact;
                iw -= wexact;
                ll += exact;
                lw += wexact;
                bc -= exact;
                l -= add * exact;
                w -= add * wexact;
                exact = 0;
                wexact = 0;
                again = true;
            }
            if (again) continue :retry;
            return null;
        }
    }
    if (!top) return if (partly or ll == 0) iw else null;
    if (!partly and ll > 0) return null;
    if (rest_len) |r| r.* = iw - (if (sfx) ow - w else w - ow);
    if (sfx) if (parts) |first| {
        // the anchors are one place off in a suffix
        var head = first;
        const Mark = struct {
            var x: Part = .{};
        };
        if (first.prefix != null or first.suffix != null) {
            head = part(null, 0, null, 0, null, 0, 0);
            head.next = first;
            if (first.prefix != null) head.prefix = &Mark.x else head.suffix = &Mark.x;
            parts = head;
        }
        var t = head;
        while (t.next) |tn| : (t = tn) {
            const s = tn.prefix orelse tn.suffix;
            if (t.suffix != null) t.suffix = s else t.prefix = s;
        }
        t.prefix = null;
        t.suffix = null;
    };
    bpp.?.* = bp;
    return if (partly) il else iw;
}
fn braces(bp: *?*Brace, bc: i32, bc0: i32) void {
    while (bp.*) |b| {
        if (bc < posOf(b)) break;
        b.curpos = @as(i32, @intCast(buf.items.len)) + posOf(b) - bc + bc0;
        bp.* = b.next;
    }
}
fn matchParts(l: []const u8, w: []const u8, n: i32, partly: bool) bool {
    return matchStr(l, w[0..@min(w.len, @as(usize, @intCast(n)))], null, 0, null, false, .inner, partly) != null;
}

pub const Word = struct { str: []const u8, parts: *Part, exact: bool };

/// The word (already quoted) for what is before and behind the cursor.
pub fn matchWord(pfx: []const u8, sfx: []const u8, w: []const u8, bpl: *?*Brace, bcp: i32, bsl: *?*Brace, bcs: i32, qu: bool) ?Word {
    quoted_braces = qu;
    var rpl: i32 = 0;
    const wl: i32 = @intCast(w.len);
    const mpl = matchStr(pfx, w, bpl, bcp, &rpl, false, .top, false) orelse return null;
    var list: *Part = undefined;
    if (sfx.len > 0) {
        const before = al.dupe(u8, buf.items) catch return null;
        if (subs) |s| {
            const t = part(null, 0, null, 0, null, 0, 0);
            t.prefix = s;
            if (last_part) |x| x.next = t else parts = t;
        }
        const pli = parts;
        const plil = last_part;
        var rsl: i32 = 0;
        const msl = matchStr(sfx, w[@intCast(mpl)..], bsl, bcs, &rsl, true, .top, false) orelse return null;
        if (subs) |s| {
            const t = part(null, 0, null, 0, null, 0, F_SUF);
            t.suffix = s;
            if (last_part) |x| x.next = t else parts = t;
        }
        const n: usize = @intCast(wl - rpl - rsl);
        addStr(null, "", w[@intCast(rpl)..][0..n], true);
        addStr(null, "", before, true);
        var last: ?*Part = null;
        const mli = split(w.ptr + @as(usize, @intCast(rpl)), @intCast(n), (mpl - rpl) + (msl - rsl), &last, null);
        last.?.flags |= F_MID;
        last.?.slen = msl - rsl;
        last.?.next = reversed(parts);
        if (plil) |x| {
            lastOf(x).next = mli;
            list = pli.?;
        } else if (pli) |x| {
            lastOf(x).next = mli;
            list = x;
        } else list = mli;
    } else {
        const rest = w[@intCast(rpl)..];
        addStr(null, "", rest, false);
        addPart(null, null, null, 0, null, 0, rest.ptr, @intCast(rest.len), mpl - rpl, false);
        list = parts.?;
    }
    const exact = if (sfx.len > 0) std.mem.startsWith(u8, w, pfx) and eql(sfx, w[pfx.len..]) else eql(pfx, w);
    return .{ .str = al.dupe(u8, buf.items) catch return null, .parts = list, .exact = exact };
}

// ===================== what matches have in common =====================
/// Build the line that a matcher would accept for both words. Length of what was used of `word`.
fn buildLine(m: *const Matcher, line: []u21, mword0: []const u8, word: []const u8, sfx: bool) i32 {
    var chars = u.Vec(u21).init(al);
    var i: usize = 0;
    while (i < word.len) {
        const ch = charAt(word[i..]);
        chars.push(ch.v);
        i += ch.len;
    }
    const gen = al.alloc(Pat, m.line.len) catch return 0;
    var mword = mword0;
    for (m.line, 0..) |lp, k| {
        gen[k] = lp;
        if (lp.kind == .equiv and k < m.word.len and mword.len > 0) {
            const ch = charAt(mword);
            var class: Class = .none;
            const ind = match1(m.word[k], ch.v, &class);
            mword = mword[ch.len..];
            if (ind != 0) gen[k] = .{ .kind = .char, .ch = equivalent(lp, ind, class, ch.v) orelse return 0 };
        }
    }
    var llen = m.line.len;
    var wlen = chars.items.len;
    var used: i32 = 0;
    var g: usize = if (sfx) llen else 0;
    var w: usize = if (sfx) wlen else 0;
    while (llen > 0 and wlen > 0) {
        const gp = gen[if (sfx) g - 1 else g];
        const wc = chars.items[if (sfx) w - 1 else w];
        var class: Class = .none;
        if (match1(gp, wc, &class) != 0) {
            line[if (sfx) g - 1 else g] = if (gp.kind == .char) gp.ch else wc;
            if (sfx) {
                g -= 1;
                w -= 1;
            } else {
                g += 1;
                w += 1;
            }
            llen -= 1;
            wlen -= 1;
            used += 1;
            continue;
        }
        for (common) |x| {
            if (x.flags != 0 or x.wlen > wlen or x.line.len > llen) continue;
            const n: usize = @intCast(x.wlen);
            const gf = if (sfx) g - x.line.len else g;
            const wf = if (sfx) w - n else w;
            if (!restricted(x.line, x.word, chars.items[wf..][0..n], gen[gf..][0..x.line.len], line[gf..])) continue;
            if (sfx) {
                g = gf;
                w = wf;
            } else {
                g += x.line.len;
                w += n;
            }
            llen -= x.line.len;
            wlen -= n;
            used += x.wlen;
            break;
        } else return 0;
    }
    return if (llen == 0) used else 0;
}
fn restricted(p: Pats, wp: Pats, w: []const u21, limits: Pats, out: []u21) bool {
    var i: usize = 0;
    var mt: Class = .none;
    var wt: Class = .none;
    while (i < p.len and i < wp.len and i < w.len and i < limits.len) : (i += 1) {
        const wind = match1(wp[i], w[i], &wt);
        if (wind == 0) return false;
        var ch: u21 = undefined;
        if (limits[i].kind == .char) ch = limits[i].ch else {
            ch = switch (p[i].kind) {
                .char => p[i].ch,
                .equiv => equivalent(p[i], wind, wt, w[i]) orelse return false,
                else => w[i],
            };
            if (match1(limits[i], ch, &mt) == 0) return false;
        }
        if (p[i].kind != .any or wp[i].kind != .any) {
            const ind = match1(p[i], ch, &mt);
            if (ind == 0 or ind != wind or !otherCase(mt, wt, ch, w[i])) return false;
        }
        out[i] = ch;
    }
    var k = i;
    while (k < p.len and k < limits.len) : (k += 1) {
        const ch = if (limits[k].kind == .char) limits[k].ch else if (p[k].kind == .char) p[k].ch else return false;
        if (match1(limits[k], ch, &mt) == 0 or match1(p[k], ch, &mt) == 0) return false;
        out[k] = ch;
    }
    if (k < limits.len) return false;
    while (i < wp.len and i < w.len) : (i += 1) if (match1(wp[i], w[i], &wt) == 0) return false;
    return true;
}
fn lineText(line: []const u21) []const u8 {
    var o = u.Vec(u8).init(al);
    for (line) |ch| encode(&o, ch);
    return o.items;
}
/// A string for the line that fits both.
fn joinStrs(a0: []const u8, b0: []const u8) ?[]const u8 {
    var a = a0;
    var b = b0;
    var o = u.Vec(u8).init(al);
    while (a.len > 0 and b.len > 0) {
        if (a[0] == b[0]) {
            o.push(a[0]);
            a = a[1..];
            b = b[1..];
            continue;
        }
        const ok = for (common) |m| {
            if (m.flags != 0 or m.wlen <= 0 or m.line.len == 0 or m.wlen > a.len or m.wlen > b.len) continue;
            const t = fit(m.word, a);
            if (!t and !fit(m.word, b)) continue;
            const line = al.alloc(u21, m.line.len) catch return null;
            const n = buildLine(m, line, if (t) a else b, if (t) b else a, false);
            if (n == 0) continue;
            o.pushSlice(lineText(line));
            const w: usize = @intCast(m.wlen);
            a = a[if (t) w else @intCast(n)..];
            b = b[if (t) @intCast(n) else w..];
            break true;
        } else false;
        if (!ok) break;
    }
    return if (a.len > 0 or b.len > 0) null else o.items;
}
fn sameAnchors(o: *Part, n: *Part, joined: bool) bool {
    if (o.flags & F_LINE == 0 and o.wlen == n.wlen and (o.word == null or eql(cut(o.word, o.wlen), cut(n.word, o.wlen)))) return true;
    if (o.line == null and n.line == null and o.wlen == 0 and n.wlen == 0 or o.llen == n.llen and o.line != null and n.line != null and eql(cut(o.line, o.llen), cut(n.line, o.llen))) {
        o.flags |= F_LINE;
        o.word = null;
        o.wlen = 0;
        return true;
    }
    if (joined and o.flags & F_JOIN == 0 and o.word != null and n.word != null) if (joinStrs(cut(o.word, o.wlen), cut(n.word, n.wlen))) |j| {
        o.flags |= F_JOIN;
        o.wlen = @intCast(j.len);
        o.word = j.ptr;
        return true;
    };
    return false;
}

/// A walk through the strings of a list of parts. Positions are at the end of what is left in suffixes.
const Walk = struct {
    cl: ?*Part,
    pcl: ?*Part = null,
    str: ?[*]const u8 = null, // of what is left, from its beginning
    astr: ?[*]const u8 = null,
    len: i32 = 0,
    alen: i32 = 0,
    olen: i32 = 0,
    line: bool = false,

    fn atEnd(m: *Walk) bool {
        if (m.len > 0) return false;
        const x = m.cl orelse return true;
        if (x.flags & F_LINE != 0) {
            m.line = true;
            m.len = x.llen;
            m.str = x.line;
        } else {
            m.line = false;
            m.len = x.wlen;
            m.olen = x.wlen;
            m.str = x.word;
            m.alen = x.llen;
            m.astr = x.line;
        }
        m.pcl = x;
        m.cl = x.next;
        return false;
    }
    fn left(m: *Walk) []const u8 {
        return cut(m.str, m.len);
    }
    fn take(m: *Walk, n: i32, sfx: bool) void {
        m.len -= n;
        if (!sfx) if (m.str) |s| {
            m.str = s + @as(usize, @intCast(n));
        };
    }
    fn undo(m: *Walk) ?*Part {
        const r = m.pcl orelse return null;
        if (m.line) {
            r.word = null;
            r.wlen = 0;
            r.flags |= F_LINE;
            r.llen = m.len;
            r.line = m.str;
        } else if (m.len != m.olen) {
            r.wlen = m.len;
            r.word = m.str;
        }
        return r;
    }
};
fn joinSub(md: *Walk, str: []const u8, used: *i32, sfx: bool, joined: bool) ?*Part {
    if (md.atEnd()) return null;
    const nw = md.left();
    for (common) |m| {
        if (m.flags != 0 or m.wlen <= 0 or m.line.len == 0) continue;
        const wl: usize = @intCast(m.wlen);
        const ll = m.line.len;
        if (ll <= str.len and wl <= nw.len) {
            const of = if (sfx) str.len - ll else 0;
            const nf = if (sfx) nw.len - wl else 0;
            if (fits(m.line, str[of..], m.word, nw[nf..])) {
                md.take(m.wlen, sfx);
                used.* = m.llen();
                return part(null, 0, str.ptr + of, m.llen(), null, 0, 0);
            }
        }
        if (joined and wl <= str.len and wl <= nw.len) {
            const of = if (sfx) str.len - wl else 0;
            const nf = if (sfx) nw.len - wl else 0;
            const t = fit(m.word, str[of..]);
            if (!t and !fit(m.word, nw[nf..])) continue;
            const line = al.alloc(u21, ll) catch return null;
            const n = buildLine(m, line, if (t) str[of..] else nw[nf..], if (t) nw else str, sfx);
            if (n == 0) continue;
            md.take(if (t) n else m.wlen, sfx);
            used.* = if (t) m.wlen else n;
            const s = lineText(line);
            return part(null, 0, s.ptr, @intCast(s.len), null, 0, F_JOIN);
        }
    }
    return null;
}
/// How much of a string (from its beginning, or from its end) is also next in the walk.
fn subMatch(md: *Walk, str: []const u8, sfx: bool) i32 {
    var ret: i32 = 0;
    var s = str;
    while (s.len > 0) {
        if (md.atEnd()) return ret;
        const q = md.left();
        const max = @min(s.len, q.len);
        var l: usize = 0;
        while (l < max and (if (sfx) s[s.len - 1 - l] == q[q.len - 1 - l] else s[l] == q[l])) l += 1;
        // not in the middle of a character
        if (sfx) {
            while (l > 0 and s[s.len - l] & 0xc0 == 0x80) l -= 1;
        } else if (l < s.len) while (l > 0 and s[l] & 0xc0 == 0x80) {
            l -= 1;
        };
        if (l > 0) {
            md.take(@intCast(l), sfx);
            s = if (sfx) s[0 .. s.len - l] else s[l..];
            ret += @intCast(l);
        } else if (md.line or md.len != md.olen or md.astr == null) return ret else {
            md.line = true;
            md.len = md.alen;
            md.str = md.astr;
        }
    }
    return ret;
}
fn joinPsfx(ot: *Part, nt: *Part, orest: ?*?*Part, nrest: ?*?*Part, sfx: bool) void {
    var p: ?*Part = null;
    const o0 = if (sfx) ot.suffix else ot.prefix;
    const n = if (sfx) nt.suffix else nt.prefix;
    if (orest) |r| r.* = null;
    if (o0 == null) {
        if (nrest) |r| r.* = n;
        if (n != null and n.?.wlen != 0) ot.flags |= F_MISS;
        return;
    }
    if (n == null) {
        if (sfx) ot.suffix = null else ot.prefix = null;
        if (orest) |r| r.* = o0;
        if (nrest) |r| r.* = null;
        return;
    }
    var md = Walk{ .cl = n };
    var next = o0;
    while (next) |o1| {
        var o = o1;
        const saved = md;
        var len: i32 = undefined;
        var rest = false;
        var line = false;
        if (o.flags & F_LINE != 0) {
            len = subMatch(&md, cut(o.line, o.llen), sfx);
            rest = len != o.llen;
            line = true;
        } else {
            len = subMatch(&md, cut(o.word, o.wlen), sfx);
            if (len != o.wlen) {
                if (o.line != null) {
                    md = saved;
                    o.flags |= F_LINE | F_DIFF;
                    continue;
                }
                o.llen -= ot.slen;
                rest = true;
            }
        }
        if (rest) {
            const slen = if (line) &o.llen else &o.wlen;
            const sstr = if (line) &o.line else &o.word;
            const all = slen.*;
            const str = sstr.* orelse "";
            var jlen: i32 = 0;
            // (in a suffix the end of the string is what was equal)
            const left = if (sfx) str[0..@intCast(all - len)] else str[@intCast(len)..@intCast(all)];
            if (joinSub(&md, left, &jlen, sfx, o.flags & F_JOIN == 0)) |j| {
                j.flags |= F_DIFF;
                if (len + jlen != all) {
                    const r = part(null, 0, str + @as(usize, if (sfx) 0 else @intCast(len + jlen)), all - len - jlen, null, 0, 0);
                    r.next = o.next;
                    j.next = r;
                } else j.next = o.next;
                if (len != 0) {
                    if (sfx) sstr.* = str + @as(usize, @intCast(all - len));
                    slen.* = len;
                    o.next = j;
                } else if (p) |x| {
                    x.next = j;
                } else if (sfx) {
                    ot.suffix = j;
                } else ot.prefix = j;
                o = j;
                rest = false;
            }
            if (rest) {
                if (len != 0) {
                    if (orest) |out| {
                        const at: usize = if (sfx) 0 else @intCast(len);
                        const r = if (line) part(str + at, all - len, null, 0, null, 0, o.flags) else part(null, 0, str + at, all - len, null, 0, o.flags);
                        r.next = o.next;
                        out.* = r;
                    }
                    if (sfx) sstr.* = str + @as(usize, @intCast(all - len));
                    slen.* = len;
                    o.next = null;
                } else {
                    if (p) |x| x.next = null else if (sfx) ot.suffix = null else ot.prefix = null;
                    if (orest) |out| out.* = o;
                }
                if (orest == null or nrest == null) ot.flags |= F_MISS;
                if (nrest) |out| out.* = md.undo();
                return;
            }
        }
        p = o;
        next = o.next;
    }
    if (md.len > 0 or md.cl != null) ot.flags |= F_MISS;
    if (nrest) |out| out.* = if (md.len > 0) md.undo() else md.cl;
}
fn joinMid(o: *Part, n: *Part) void {
    var nr: ?*Part = null;
    if (o.flags & F_JOIN != 0) {
        joinPsfx(o, n, null, &nr, false);
        n.suffix = reversed(nr);
        joinPsfx(o, n, null, null, true);
    } else {
        var or_: ?*Part = null;
        o.flags |= F_JOIN;
        joinPsfx(o, n, &or_, &nr, false);
        if (or_) |x| x.llen = if (o.slen > x.wlen) x.wlen else o.slen;
        o.suffix = reversed(or_);
        n.suffix = reversed(nr);
        joinPsfx(o, n, null, null, true);
    }
    n.suffix = null;
}
fn subJoin(a: *Part, b0: *Part, e: *Part, anew: bool) i32 {
    if (e.suffix != null or a.prefix == null) return 0;
    const op = e.prefix;
    var n: ?*Part = null;
    var at = &n;
    var min: i32 = 0;
    var max: i32 = 0;
    var b = b0;
    while (b != e) {
        const following = b.next.?;
        at.* = b.prefix;
        if (b.prefix) |t| at = &lastOf(t).next;
        b.suffix = null;
        b.prefix = null;
        b.flags &= ~@as(u32, F_SUF);
        min += b.min;
        max += b.max;
        at.* = b;
        at = &b.next;
        b = following;
    }
    at.* = e.prefix;
    const ca = a.prefix;
    while (n) |x| {
        e.prefix = copyParts(x, true);
        a.prefix = copyParts(ca, true);
        const f = e.flags;
        joinPsfx(if (anew) e else a, if (anew) a else e, null, null, false);
        e.flags = f;
        if ((if (anew) e.prefix else a.prefix) != null) return max - min;
        min -= x.min;
        if (n == op) break;
        n = x.next;
    }
    return max - min;
}

/// Reduce the first list to what it has in common with the second.
pub fn join(o0: ?*Part, n0: *Part) *Part {
    setLengths(n0, true);
    var oo = o0 orelse return n0;
    var o: ?*Part = oo;
    var n: ?*Part = n0;
    var po: ?*Part = null;
    var pn: ?*Part = null;
    const kind = F_SUF | F_MID;
    while (o != null and n != null) {
        const x = o.?;
        const y = n.?;
        if (x.flags & F_NEW != 0 and y.flags & F_NEW == 0) {
            var t = x;
            while (t.next) |tn| : (t = tn) if (!(tn.flags & F_NEW != 0 or !sameAnchors(tn, y, false))) break;
            if (t.next) |tn| {
                const diff = subJoin(y, x, tn, true);
                if (po) |q| q.next = tn else oo = tn;
                o = tn;
                missing(po, x, tn, diff);
                continue;
            }
        }
        if (x.flags & F_NEW == 0 and y.flags & F_NEW != 0) {
            var t = y;
            while (t.next) |tn| : (t = tn) if (!(tn.flags & F_NEW != 0 or !sameAnchors(x, tn, false))) break;
            if (t.next) |tn| {
                const of = x.flags & F_MISS;
                const diff = subJoin(x, y, tn, false);
                x.flags = x.flags & ~@as(u32, F_MISS) | of;
                if (po != null and po.?.prefix != null and pn != null and sameAnchors(y, pn.?, false)) {
                    po.?.flags |= F_MISS;
                    po.?.max += diff;
                } else {
                    x.flags |= F_MISS;
                    x.max += diff;
                }
                n = tn;
                continue;
            }
        }
        if (x.flags & kind != y.flags & kind) {
            var t = y;
            while (t.next) |tn| : (t = tn) if (tn.flags & kind == x.flags & kind) break;
            if (t.next) |tn| if (sameAnchors(x, tn, true)) {
                _ = subJoin(x, y, tn, false);
                n = tn;
                continue;
            };
            t = x;
            while (t.next) |tn| : (t = tn) if (tn.flags & kind == y.flags & kind) break;
            if (t.next) |tn| if (sameAnchors(tn, y, true)) {
                _ = subJoin(y, x, tn, true);
                if (po) |q| q.next = tn else oo = tn;
                o = tn;
                continue;
            };
            if (x.flags & F_MID != 0) {
                x.flags = x.flags & ~@as(u32, F_MID) | y.flags & F_SUF;
                if (y.flags & F_SUF != 0) x.prefix = null else x.suffix = null;
            }
            break;
        }
        if (x.flags & F_MID == 0 and !sameAnchors(x, y, true)) {
            // look for a place from where on they are the same again
            var to: ?*Part = null;
            var tn = y.next;
            while (tn) |q| : (tn = q.next) if (q.flags & F_NEW == 0 and q.flags & F_SKIP != 0) {
                to = x.next;
                while (to) |r| : (to = r.next) if (r.flags & F_NEW == 0 and r.flags & F_SKIP != 0 and sameAnchors(q, r, true)) break;
                if (to != null) break;
            };
            if (tn) |q| {
                const r = to.?;
                if (po) |v| v.next = r else oo = r;
                const diff = subJoin(r, y, q, false);
                r.flags |= F_MISS;
                r.max += diff;
                po = r;
                o = r.next;
                pn = q;
                n = q.next;
                continue;
            }
            to = x.next;
            while (to) |r| : (to = r.next) if (r.flags & F_SKIP != 0 and sameAnchors(y, r, true)) break;
            if (to == null) {
                tn = y.next;
                while (tn) |q| : (tn = q.next) {
                    if (q.flags & F_SKIP != 0) {
                        to = x.next;
                        while (to) |r| : (to = r.next) if (r.flags & F_SKIP != 0 and sameAnchors(q, r, true)) break;
                    }
                    if (to != null) break;
                }
            }
            if (to) |r| {
                const diff = subJoin(y, x, r, true);
                if (po) |v| v.next = r else oo = r;
                o = r;
                missing(po, x, r, diff);
                continue;
            }
            tn = y;
            while (tn) |q| : (tn = q.next) if (q.flags & F_NEW == x.flags & F_NEW and sameAnchors(q, x, true)) break;
            if (tn) |q| {
                const of = x.flags & F_MISS;
                const diff = subJoin(x, y, q, false);
                if (diff != 0) {
                    x.flags = x.flags & ~@as(u32, F_MISS) | of;
                    if (po != null and po.?.prefix != null) {
                        po.?.flags |= F_MISS;
                        po.?.max += diff;
                    } else {
                        x.flags |= F_MISS;
                        x.max += diff;
                    }
                }
                po = x;
                o = x.next;
                pn = q;
                n = q.next;
                continue;
            }
            if (x.flags & F_SUF != 0) break;
            x.word = null;
            x.line = null;
            x.orig = null;
            x.wlen = 0;
            x.next = null;
            x.flags |= F_MISS;
        }
        if (x.orig == null and x.olen == 0) {
            x.orig = y.orig;
            x.olen = y.olen;
        }
        x.min = @min(x.min, y.min);
        x.max = @max(x.max, y.max);
        if (x.flags & F_MID != 0) joinMid(x, y) else joinPsfx(x, y, null, null, x.flags & F_SUF != 0);
        po = x;
        o = x.next;
        pn = y;
        n = y.next;
    }
    if (o != null) {
        if (po) |q| q.next = null else return part(null, 0, null, 0, null, 0, 0);
    }
    return oo;
}
fn missing(po: ?*Part, was: *Part, now: *Part, diff: i32) void {
    const to = if (po != null and po.?.prefix != null and sameAnchors(was, po.?, false)) po.? else now;
    to.flags |= F_MISS;
    to.max += diff;
}
