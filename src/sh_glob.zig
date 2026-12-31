// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_glob.zig - the patterns of zsh: matching, captures, file names with qualifiers
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const S = @import("sh.zig");
const P = @import("sh_parse.zig");
const Z = @import("sh_zsh.zig");
const c = @cImport({
    @cInclude("wctype.h");
});
const Allocator = std.mem.Allocator;

// ===================== patterns =====================
const Fold = enum { none, both, lower }; // (#I) (#i) (#l)
const Node = union(enum) {
    lit: struct { ch: []const u8, fold: Fold },
    any,
    star,
    class: struct { text: []const u8, fold: Fold },
    group: struct { alts: []const []const Node, cap: usize },
    range: struct { lo: u64, hi: u64 },
    rep: struct { node: *const Node, min: usize, max: usize },
    not: []const Node, // ^x: the rest of the sequence
    except: struct { base: []const Node, not: []const Node }, // x~y
    start,
    end,
};
const Seq = []const Node;

pub const max_caps = 32;

const Compiler = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    ext: bool,
    fold: Fold = .none,
    near: u32 = 0, // (#a2): so many wrong characters
    caps: usize = 0,
    backrefs: bool = false,
    whole: bool = false,

    fn alts(p: *Compiler, depth: u32) []const Seq {
        var list = u.Vec(Seq).init(p.a);
        const fold = p.fold;
        while (true) {
            list.push(p.seq(depth));
            if (p.i < p.s.len and p.s[p.i] == '|') {
                p.i += 1;
                continue;
            }
            break;
        }
        if (depth > 0) p.fold = fold;
        return list.items;
    }

    fn seq(p: *Compiler, depth: u32) Seq {
        var o = u.Vec(Node).init(p.a);
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            if (ch == '|' or ch == ')' and depth > 0) break;
            if (p.ext and ch == '#' and o.items.len > 0) {
                // x# and x##: zero or one or more times
                p.i += 1;
                var min: usize = 0;
                if (p.i < p.s.len and p.s[p.i] == '#') {
                    min = 1;
                    p.i += 1;
                }
                p.repeat(&o, min, std.math.maxInt(usize));
                continue;
            }
            if (p.ext and ch == '^') {
                p.i += 1;
                o.push(.{ .not = p.seqUntilTilde(depth) });
                continue;
            }
            if (p.ext and ch == '~' and o.items.len > 0 and p.i + 1 < p.s.len and p.s[p.i + 1] != ')' and p.s[p.i + 1] != '|' and p.s[p.i + 1] != '/') {
                p.i += 1;
                const base = p.a.dupe(Node, o.items) catch @panic("oom");
                o.items.len = 0;
                o.push(.{ .except = .{ .base = base, .not = p.seqUntilTilde(depth) } });
                continue;
            }
            if (p.ext and std.mem.startsWith(u8, p.s[p.i..], "(#")) if (p.flags(&o)) continue;
            o.push(p.atom());
        }
        return o.items;
    }
    fn seqUntilTilde(p: *Compiler, depth: u32) Seq {
        const from = p.i;
        var level: usize = 0;
        var k = from;
        while (k < p.s.len) : (k += 1) switch (p.s[k]) {
            '\\' => k += 1,
            '[' => if (classEnd(p.s, k)) |e| {
                k = e - 1;
            },
            '(' => level += 1,
            ')' => {
                if (level == 0) break;
                level -= 1;
            },
            '|', '~' => if (level == 0) break,
            else => {},
        };
        k = @min(k, p.s.len);
        const all = p.s;
        p.s = all[0..k];
        const r = p.seq(depth);
        p.s = all;
        return r;
    }

    fn repeat(p: *Compiler, o: *u.Vec(Node), min: usize, max: usize) void {
        const last = &o.items[o.items.len - 1];
        const copy = p.a.create(Node) catch @panic("oom");
        copy.* = last.*;
        last.* = .{ .rep = .{ .node = copy, .min = min, .max = max } };
    }

    /// (#i) and the like; false if it is something else.
    fn flags(p: *Compiler, o: *u.Vec(Node)) bool {
        const end = std.mem.indexOfScalarPos(u8, p.s, p.i, ')') orelse return false;
        const text = p.s[p.i + 2 .. end];
        if (text.len == 0) {
            p.i = end + 1;
            return true;
        }
        if (text[0] == 'c') {
            // (#c2,5): so many times
            if (o.items.len == 0) return false;
            const comma = std.mem.indexOfScalar(u8, text, ',');
            const lo = std.fmt.parseInt(usize, text[1..(comma orelse text.len)], 10) catch 0;
            const hi = if (comma) |k| std.fmt.parseInt(usize, text[k + 1 ..], 10) catch std.math.maxInt(usize) else lo;
            p.repeat(o, lo, hi);
            p.i = end + 1;
            return true;
        }
        if (text[0] == 'q') {
            p.i = end + 1;
            return true;
        }
        for (text) |ch| if (std.mem.indexOfScalar(u8, "iIlbBmMseaUu0123456789", ch) == null) return false;
        for (text, 0..) |ch, k| switch (ch) {
            'a' => p.near = std.fmt.parseInt(u32, text[k + 1 .. k + 1 + (std.mem.indexOfNone(u8, text[k + 1 ..], "0123456789") orelse text.len - k - 1)], 10) catch 0,
            'i' => p.fold = .both,
            'l' => p.fold = .lower,
            'I' => p.fold = .none,
            'b' => p.backrefs = true,
            'B' => p.backrefs = false,
            'm' => p.whole = true,
            'M' => p.whole = false,
            's' => o.push(.start),
            'e' => o.push(.end),
            else => {},
        };
        p.i = end + 1;
        return true;
    }

    fn atom(p: *Compiler) Node {
        const ch = p.s[p.i];
        switch (ch) {
            '*' => {
                p.i += 1;
                return .star;
            },
            '?' => {
                p.i += 1;
                return .any;
            },
            '[' => if (classEnd(p.s, p.i)) |e| {
                const text = p.s[p.i + 1 .. e - 1];
                p.i = e;
                return .{ .class = .{ .text = text, .fold = p.fold } };
            },
            '<' => if (P.rangeEnd(p.s, p.i)) |e| {
                const dash = std.mem.indexOfScalarPos(u8, p.s, p.i, '-').?;
                const lo = std.fmt.parseInt(u64, p.s[p.i + 1 .. dash], 10) catch 0;
                const hi = std.fmt.parseInt(u64, p.s[dash + 1 .. e - 1], 10) catch std.math.maxInt(u64);
                p.i = e;
                return .{ .range = .{ .lo = lo, .hi = hi } };
            },
            '(' => {
                const from = p.i;
                p.i += 1;
                var cap: usize = 0;
                if (p.backrefs and p.caps + 1 < max_caps) {
                    p.caps += 1;
                    cap = p.caps;
                }
                const list = p.alts(1);
                if (p.i < p.s.len and p.s[p.i] == ')') {
                    p.i += 1;
                    return .{ .group = .{ .alts = list, .cap = cap } };
                }
                p.i = from;
            },
            '\\' => if (p.i + 1 < p.s.len) {
                p.i += 1;
            },
            else => {},
        }
        const n = S.charLen(p.s, p.i, S.isWide(p.s[p.i..@min(p.i + 4, p.s.len)]));
        const text = p.s[p.i..][0..n];
        p.i += n;
        return .{ .lit = .{ .ch = text, .fold = p.fold } };
    }
};

/// The index after the ] of a bracket expression.
fn classEnd(s: []const u8, at: usize) ?usize {
    var i = at + 1;
    if (i < s.len and (s[i] == '!' or s[i] == '^')) i += 1;
    if (i < s.len and s[i] == ']') i += 1;
    while (i < s.len) : (i += 1) switch (s[i]) {
        ']' => return i + 1,
        '\\' => i += 1,
        '[' => if (i + 1 < s.len and s[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, s, i + 2, ":]")) |e| i = e + 1;
        },
        else => {},
    };
    return null;
}

const Cont = struct { call: *const fn (*Cont, *Matcher, usize) bool };

const Matcher = struct {
    text: []const u8,
    wide: bool,
    caps: [max_caps]?[2]usize = @splat(null),
    left: u32 = 0, // errors that may still be made

    /// The rest with one error: a character replaced, missing, too much or swapped with the next.
    fn withError(m: *Matcher, seq: Seq, at: usize, k: *Cont) bool {
        m.left -= 1;
        defer m.left += 1;
        const n = if (at < m.text.len) S.charLen(m.text, at, m.wide) else 0;
        if (n > 0 and seq.len > 0 and m.run(seq[1..], at + n, k)) return true;
        if (seq.len > 0 and m.run(seq[1..], at, k)) return true;
        if (n > 0 and m.run(seq, at + n, k)) return true;
        if (n > 0 and seq.len > 1 and seq[0] == .lit and seq[1] == .lit) {
            const x = seq[0].lit.ch;
            const y = seq[1].lit.ch;
            const t = m.text[at..];
            if (std.mem.startsWith(u8, t, y) and std.mem.startsWith(u8, t[y.len..], x) and m.run(seq[2..], at + x.len + y.len, k)) return true;
        }
        return false;
    }

    fn code(m: *Matcher, at: usize) struct { cp: u32, len: usize } {
        const n = S.charLen(m.text, at, m.wide);
        return .{ .cp = if (n == 1) m.text[at] else std.unicode.utf8Decode(m.text[at..][0..n]) catch 0, .len = n };
    }

    fn run(m: *Matcher, seq: Seq, from: usize, k: *Cont) bool {
        var at = from;
        for (seq, 0..) |*node, i| if (m.left > 0 and (node.* == .lit or node.* == .any or node.* == .class)) {
            // first as if it were right
            const left = m.left;
            m.left = 0;
            var end = Reach{};
            const okay = m.run(seq[i .. i + 1], at, &end.k);
            m.left = left;
            if (okay and m.run(seq[i + 1 ..], end.at, k)) return true;
            return m.withError(seq[i..], at, k);
        } else switch (node.*) {
            .lit => |l| {
                if (at + l.ch.len > m.text.len) return false;
                const have = m.text[at..][0..l.ch.len];
                if (!std.mem.eql(u8, have, l.ch)) {
                    if (l.fold == .none or l.ch.len != 1) return false;
                    if (l.fold == .lower and std.ascii.isUpper(l.ch[0])) return false;
                    if (std.ascii.toLower(have[0]) != std.ascii.toLower(l.ch[0])) return false;
                }
                at += l.ch.len;
            },
            .any => {
                if (at >= m.text.len) return false;
                at += S.charLen(m.text, at, m.wide);
            },
            .class => |cl| {
                if (at >= m.text.len) return false;
                const ch = m.code(at);
                if (!inClass(cl.text, ch.cp, cl.fold)) return false;
                at += ch.len;
            },
            .start => if (at != 0) return false,
            .end => if (at != m.text.len) return false,
            .star => {
                const rest = seq[i + 1 ..];
                var q = m.text.len + 1;
                while (q > at) {
                    q -= 1;
                    if (rest.len > 0 and rest[0] == .lit and rest[0].lit.fold == .none and (q == m.text.len or m.text[q] != rest[0].lit.ch[0])) continue;
                    if (S.charEdge(m.text, q, m.wide) and m.run(rest, q, k)) return true;
                }
                return false;
            },
            .range => |r| {
                var q = at;
                while (q < m.text.len and std.ascii.isDigit(m.text[q])) q += 1;
                while (q > at) : (q -= 1) {
                    const v = std.fmt.parseInt(u64, m.text[at..q], 10) catch continue;
                    if (v >= r.lo and v <= r.hi and m.run(seq[i + 1 ..], q, k)) return true;
                }
                return false;
            },
            .group => |g| {
                const Next = struct {
                    k: Cont = .{ .call = call },
                    rest: Seq,
                    outer: *Cont,
                    cap: usize,
                    from: usize,
                    fn call(kk: *Cont, mm: *Matcher, q: usize) bool {
                        const self: *@This() = @fieldParentPtr("k", kk);
                        const old = mm.caps[self.cap];
                        if (self.cap > 0) mm.caps[self.cap] = .{ self.from, q };
                        if (mm.run(self.rest, q, self.outer)) return true;
                        mm.caps[self.cap] = old;
                        return false;
                    }
                };
                var next = Next{ .rest = seq[i + 1 ..], .outer = k, .cap = g.cap, .from = at };
                for (g.alts) |alt| if (m.run(alt, at, &next.k)) return true;
                return false;
            },
            .rep => |r| {
                const Next = struct {
                    k: Cont = .{ .call = call },
                    rest: Seq,
                    outer: *Cont,
                    node: *const Node,
                    n: usize,
                    min: usize,
                    max: usize,
                    from: usize,
                    fn call(kk: *Cont, mm: *Matcher, q: usize) bool {
                        const self: *@This() = @fieldParentPtr("k", kk);
                        if (q == self.from and self.n > self.min) return false; // nothing gained
                        if (self.n < self.max) {
                            var more = self.*;
                            more.n += 1;
                            more.from = q;
                            if (mm.run(self.node[0..1], q, &more.k)) return true;
                        }
                        return self.n >= self.min and mm.run(self.rest, q, self.outer);
                    }
                };
                var next = Next{ .rest = seq[i + 1 ..], .outer = k, .node = r.node, .n = 0, .min = r.min, .max = r.max, .from = m.text.len + 1 };
                return next.k.call(&next.k, m, at);
            },
            .not => |x| {
                var q = m.text.len + 1;
                while (q > at) {
                    q -= 1;
                    if (S.charEdge(m.text, q, m.wide) and !m.exact(x, at, q) and m.run(seq[i + 1 ..], q, k)) return true;
                }
                return false;
            },
            .except => |x| {
                const Next = struct {
                    k: Cont = .{ .call = call },
                    rest: Seq,
                    outer: *Cont,
                    not: Seq,
                    from: usize,
                    fn call(kk: *Cont, mm: *Matcher, q: usize) bool {
                        const self: *@This() = @fieldParentPtr("k", kk);
                        return !mm.exact(self.not, self.from, q) and mm.run(self.rest, q, self.outer);
                    }
                };
                var next = Next{ .rest = seq[i + 1 ..], .outer = k, .not = x.not, .from = at };
                return m.run(x.base, at, &next.k);
            },
        };
        return k.call(k, m, at) or m.left > 0 and at < m.text.len and m.withError(&.{}, at, k);
    }

    const Reach = struct {
        k: Cont = .{ .call = call },
        at: usize = 0,
        fn call(kk: *Cont, _: *Matcher, q: usize) bool {
            const self: *@This() = @fieldParentPtr("k", kk);
            self.at = q;
            return true;
        }
    };
    /// Every end is looked at once: the first or last one that is `min` or more.
    const Ends = struct {
        k: Cont = .{ .call = call },
        min: usize,
        long: bool,
        best: ?usize = null,
        fn call(kk: *Cont, m: *Matcher, q: usize) bool {
            const self: *@This() = @fieldParentPtr("k", kk);
            if (q < self.min or !S.charEdge(m.text, q, m.wide)) return false;
            if (self.best == null or (q > self.best.?) == self.long) self.best = q;
            return self.best.? == if (self.long) m.text.len else self.min;
        }
    };
    const Exact = struct {
        k: Cont = .{ .call = call },
        end: usize,
        fn call(kk: *Cont, _: *Matcher, q: usize) bool {
            const self: *@This() = @fieldParentPtr("k", kk);
            return q == self.end;
        }
    };
    /// Does the sequence match exactly text[from..to]?
    fn exact(m: *Matcher, seq: Seq, from: usize, to: usize) bool {
        const all = m.text;
        m.text = all[0..to];
        defer m.text = all;
        var k = Exact{ .end = to };
        return m.run(seq, from, &k.k);
    }
};

fn inClass(text0: []const u8, ch0: u32, fold: Fold) bool {
    var text = text0;
    const neg = text.len > 0 and (text[0] == '!' or text[0] == '^');
    if (neg) text = text[1..];
    var hit = classHas(text, ch0);
    if (!hit and fold != .none and ch0 < 128) {
        const ch: u8 = @intCast(ch0);
        hit = classHas(text, std.ascii.toLower(ch)) or fold == .both and classHas(text, std.ascii.toUpper(ch));
    }
    return hit != neg;
}
fn classHas(text: []const u8, ch: u32) bool {
    var i: usize = 0;
    const wide = S.isWide(text);
    while (i < text.len) {
        if (text[i] == '[' and i + 1 < text.len and text[i + 1] == ':') if (std.mem.indexOfPos(u8, text, i + 2, ":]")) |e| {
            if (named(text[i + 2 .. e], ch)) return true;
            i = e + 2;
            continue;
        };
        if (text[i] == '\\' and i + 1 < text.len) i += 1;
        const n = S.charLen(text, i, wide);
        const lo: u32 = if (n == 1) text[i] else std.unicode.utf8Decode(text[i..][0..n]) catch 0;
        i += n;
        if (i + 1 < text.len and text[i] == '-') {
            i += 1;
            if (text[i] == '\\' and i + 1 < text.len) i += 1;
            const n2 = S.charLen(text, i, wide);
            const hi: u32 = if (n2 == 1) text[i] else std.unicode.utf8Decode(text[i..][0..n2]) catch 0;
            i += n2;
            if (ch >= lo and ch <= hi) return true;
        } else if (ch == lo) return true;
    }
    return false;
}
fn named(name: []const u8, ch: u32) bool {
    if (u.same(name, "IDENT")) return ch < 128 and (std.ascii.isAlphanumeric(@intCast(ch)) or ch == '_');
    if (u.same(name, "WORD")) return c.iswalnum(ch) != 0 or ch < 128 and std.mem.indexOfScalar(u8, S.getVar("WORDCHARS") orelse "", @intCast(ch)) != null;
    if (u.same(name, "ascii")) return ch < 128;
    return c.iswctype(ch, c.wctype(u.zstr(name).ptr)) != 0;
}

/// A compiled pattern. Characters after a backslash stand for themselves.
pub const Pattern = struct {
    root: [1]Node,
    plain: ?[]const u8, // no pattern at all
    caps: usize,
    backrefs: bool,
    whole: bool,
    near: u32 = 0,
    m: Matcher = undefined,

    pub fn init(a: Allocator, text: []const u8) Pattern {
        if (std.mem.indexOfAny(u8, text, "*?[]()|<^~#\\") == null) return .{ .root = undefined, .plain = text, .caps = 0, .backrefs = false, .whole = false };
        var p = Compiler{ .a = a, .s = text, .ext = Z.opt(.extendedglob) };
        if (Z.opt(.kshglob)) p.s = kshPattern(a, text);
        const list = p.alts(0);
        return .{ .root = .{.{ .group = .{ .alts = list, .cap = 0 } }}, .plain = null, .caps = p.caps, .backrefs = p.caps > 0, .whole = p.whole, .near = p.near };
    }
    pub fn matches(p: *Pattern, text: []const u8) bool {
        return p.matchesPart(text, 0, text.len);
    }
    /// Where the longest or shortest match that starts at `from` ends; at `min` or later.
    pub fn matchEnd(p: *Pattern, text: []const u8, from: usize, min: usize, long: bool) ?usize {
        if (p.plain) |x| return if (from + x.len >= min and std.mem.startsWith(u8, text[from..], x)) from + x.len else null;
        p.m = .{ .text = text, .wide = S.isWide(text), .left = p.near };
        var k = Matcher.Ends{ .min = min, .long = long };
        _ = p.m.run(&p.root, from, &k.k);
        const end = k.best orelse return null;
        if (p.caps > 0) _ = p.matchesPart(text, from, end); // for $match
        return end;
    }
    /// Does it match exactly text[from..to]?
    pub fn matchesPart(p: *Pattern, text: []const u8, from: usize, to: usize) bool {
        if (p.plain) |x| return std.mem.eql(u8, x, text[from..to]);
        p.m = .{ .text = text, .wide = S.isWide(text), .left = p.near };
        var k = Matcher.Exact{ .end = to };
        return p.m.run(&p.root, from, &k.k);
    }
    /// Set $match, $mbegin, $mend and $MATCH, $MBEGIN, $MEND for the match text[from..to].
    pub fn report(p: *Pattern, a: Allocator, text: []const u8, from: usize, to: usize) void {
        const base: usize = if (Z.opt(.ksharrays)) 0 else 1;
        if (p.whole) {
            _ = S.setVar("MATCH", text[from..to]);
            _ = S.setVar("MBEGIN", S.fmtU(a, S.charCount(text[0..from]) + base));
            _ = S.setVar("MEND", S.fmtU(a, S.charCount(text[0..to]) + base - 1));
        }
        if (!p.backrefs) return;
        var lists: [3]u.Vec([]const u8) = undefined;
        for (&lists) |*l| l.* = u.Vec([]const u8).init(a);
        for (p.m.caps[1 .. p.caps + 1]) |cap| {
            const x = cap orelse {
                lists[0].push("");
                lists[1].push("-1");
                lists[2].push("-1");
                continue;
            };
            lists[0].push(text[x[0]..x[1]]);
            lists[1].push(S.fmtU(a, S.charCount(text[0..x[0]]) + base));
            lists[2].push(S.fmtU(a, S.charCount(text[0..x[1]]) + base - 1));
        }
        for ([_][]const u8{ "match", "mbegin", "mend" }, lists) |name, l| S.setArrayVar(name, l.items);
    }
};

/// @(x) ?(x) *(x) +(x) of ksh in the terms of zsh; needs extendedglob for the last two.
fn kshPattern(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            o.pushSlice(s[i .. i + 2]);
            i += 1;
        } else if (i + 1 < s.len and s[i + 1] == '(' and std.mem.indexOfScalar(u8, "@?", s[i]) != null) {
            if (s[i] == '?') {
                o.pushSlice("(|");
                i += 1;
            }
        } else o.push(s[i]);
    }
    return o.items;
}

/// Match, and set $match, $MATCH and the like if the pattern asks for it.
/// The last failure was a pattern without a match.
pub var no_match = false;
pub var any_match = false;

/// The first part of the text from `at` on that matches.
pub fn search(a: Allocator, pat: []const u8, text: []const u8, at: usize) ?[2]usize {
    var p = Pattern.init(a, pat);
    var i = at;
    while (i <= text.len) : (i += 1) if (p.matchEnd(text, i, 0, true)) |e| if (e > i) return .{ i, e };
    return null;
}
pub fn test_(a: Allocator, pat: []const u8, text: []const u8) bool {
    var p = Pattern.init(a, pat);
    if (!p.matches(text)) return false;
    p.report(a, text, 0, text.len);
    return true;
}

// ===================== file names =====================
/// Has the word something that makes it a pattern for file names?
pub fn isPattern(f: S.Field) bool {
    const ext = Z.opt(.extendedglob);
    for (f.buf, 0..) |ch, k| {
        if (f.q[k]) continue;
        switch (ch) {
            '*', '?', '(' => return true,
            '[' => {
                var j = k + 2;
                while (j < f.buf.len) : (j += 1) if (f.buf[j] == ']' and !f.q[j]) return true;
            },
            '<' => if (P.rangeEnd(f.buf, k) != null) return true,
            '^', '#' => if (ext and (ch == '^' or k > 0)) return true,
            else => {},
        }
    }
    return false;
}

const Qual = struct { kind: u8, neg: bool, follow: bool, n: i64 = 0, cmp: u8 = 0, unit: u8 = 0, text: []const u8 = "" };
const Sort = struct { by: u8, down: bool, unit: u8 = 0 };

const Quals = struct {
    a: Allocator,
    alts: u.Vec([]const Qual),
    sorts: u.Vec(Sort),
    none_ok: bool = false,
    dots: bool = false,
    mark: bool = false,
    mark_all: bool = false,
    numeric: bool,
    max: usize = std.math.maxInt(usize),
    from: ?[]const u8 = null,
    mods: []const u8 = "",

    /// The text inside of the ( ) at the end of a pattern.
    fn parse(self: *Quals, s: []const u8) S.ShErr!void {
        var cur = u.Vec(Qual).init(self.a);
        var neg = false;
        var follow = false;
        var i: usize = 0;
        while (i < s.len) {
            const ch = s[i];
            i += 1;
            var q = Qual{ .kind = ch, .neg = neg, .follow = follow };
            switch (ch) {
                '^' => neg = !neg,
                '-' => follow = !follow,
                ',' => {
                    self.alts.push(cur.items);
                    cur = u.Vec(Qual).init(self.a);
                    neg = false;
                    follow = false;
                },
                'N' => self.none_ok = !neg,
                'D' => self.dots = !neg,
                'M' => self.mark = !neg,
                'T' => self.mark_all = !neg,
                'n' => self.numeric = !neg,
                '/', '@', '=', 'p', '*', '%', 'r', 'w', 'x', 'A', 'I', 'E', 'R', 'W', 'X', 's', 'S', 't', 'U', 'G', 'F', '.' => {
                    if (ch == '%' and i < s.len and (s[i] == 'b' or s[i] == 'c')) {
                        q.unit = s[i];
                        i += 1;
                    }
                    cur.push(q);
                },
                'u', 'g' => {
                    if (i < s.len and std.ascii.isDigit(s[i])) {
                        q.n = number(s, &i);
                    } else {
                        const name = delimited(s, &i) orelse return S.fatal(1, "missing end of name", .{});
                        q.n = if (ch == 'u') u.findUser(name) orelse -1 else u.findGroup(name) orelse -1;
                    }
                    cur.push(q);
                },
                'f' => {
                    if (i < s.len and (std.ascii.isDigit(s[i]) or std.mem.indexOfScalar(u8, "=+-", s[i]) != null)) {
                        if (!std.ascii.isDigit(s[i])) {
                            q.cmp = s[i];
                            i += 1;
                        }
                        const from = i;
                        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                        q.n = std.fmt.parseInt(i64, s[from..i], 8) catch 0;
                    } else q.text = delimited(s, &i) orelse "";
                    cur.push(q);
                },
                'e' => {
                    q.text = delimited(s, &i) orelse return S.fatal(1, "missing end of string", .{});
                    cur.push(q);
                },
                '+' => {
                    const from = i;
                    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '-')) i += 1;
                    q.text = s[from..i];
                    cur.push(q);
                },
                'd', 'l', 'L', 'm', 'a', 'c' => {
                    if (i < s.len and std.mem.indexOfScalar(u8, if (ch == 'L') "kKmMpPgGtT" else "MwhmsSd", s[i]) != null and ch != 'd' and ch != 'l') {
                        q.unit = s[i];
                        i += 1;
                    }
                    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                        q.cmp = s[i];
                        i += 1;
                    }
                    q.n = number(s, &i);
                    cur.push(q);
                },
                'o', 'O' => {
                    if (i >= s.len) return S.fatal(1, "unknown sort specifier", .{});
                    var by = Sort{ .by = s[i], .down = (ch == 'O') != neg };
                    i += 1;
                    if (by.by == '+' or by.by == 'e') by = .{ .by = 'n', .down = by.down };
                    self.sorts.push(by);
                },
                'Y' => self.max = @intCast(@max(number(s, &i), 0)),
                'P' => _ = delimited(s, &i),
                '[' => {
                    const e = std.mem.indexOfScalarPos(u8, s, i, ']') orelse return S.fatal(1, "invalid subscript", .{});
                    self.from = s[i..e];
                    i = e + 1;
                },
                ':' => {
                    self.mods = s[i - 1 ..];
                    i = s.len;
                },
                else => return S.fatal(1, "unknown file attribute: {c}", .{ch}),
            }
        }
        self.alts.push(cur.items);
    }
    fn number(s: []const u8, i: *usize) i64 {
        const from = i.*;
        while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
        return std.fmt.parseInt(i64, s[from..i.*], 10) catch 0;
    }
    fn delimited(s: []const u8, i: *usize) ?[]const u8 {
        if (i.* >= s.len) return null;
        const open = s[i.*];
        const close: u8 = switch (open) {
            '{' => '}',
            '[' => ']',
            '<' => '>',
            '(' => ')',
            else => open,
        };
        const from = i.* + 1;
        const e = std.mem.indexOfScalarPos(u8, s, from, close) orelse return null;
        i.* = e + 1;
        return s[from..e];
    }

    fn accept(self: *Quals, path0: []const u8) bool {
        const path = if (path0.len == 0) "." else path0;
        for (self.alts.items) |list| {
            for (list) |q| {
                if (self.one(q, path) == q.neg) break;
            } else return true;
        }
        return self.alts.items.len == 0;
    }
    fn access(path: []const u8, mode: u32) bool {
        return u.ok(linux.faccessat(-100, u.zstr(path), mode));
    }
    fn one(self: *Quals, q: Qual, path: []const u8) bool {
        const st = u.stat(path, q.follow) orelse u.stat(path, false) orelse return false;
        const ty = st.mode & linux.S.IFMT;
        const F = linux.S;
        return switch (q.kind) {
            '/' => ty == F.IFDIR,
            '.' => ty == F.IFREG,
            '@' => ty == F.IFLNK,
            '=' => ty == F.IFSOCK,
            'p' => ty == F.IFIFO,
            '%' => ty == F.IFCHR and q.unit != 'b' or ty == F.IFBLK and q.unit != 'c',
            '*' => ty == F.IFREG and st.mode & 0o111 != 0,
            'r' => st.mode & 0o400 != 0,
            'w' => st.mode & 0o200 != 0,
            'x' => st.mode & 0o100 != 0,
            'A' => st.mode & 0o040 != 0,
            'I' => st.mode & 0o020 != 0,
            'E' => st.mode & 0o010 != 0,
            'R' => st.mode & 0o004 != 0,
            'W' => st.mode & 0o002 != 0,
            'X' => st.mode & 0o001 != 0,
            's' => st.mode & 0o4000 != 0,
            'S' => st.mode & 0o2000 != 0,
            't' => st.mode & 0o1000 != 0,
            'U' => st.uid == linux.geteuid(),
            'G' => st.gid == linux.getegid(),
            'u' => q.n == st.uid,
            'g' => q.n == st.gid,
            'd' => q.n == st.dev,
            'l' => compare(q, @intCast(st.nlink)),
            'F' => blk: {
                if (ty != F.IFDIR) break :blk false;
                var ents = u.Vec(u.DirEnt).init(self.a);
                break :blk u.listDir(path, &ents) and ents.items.len > 0;
            },
            'f' => switch (q.cmp) {
                '+' => st.mode & @as(u32, @intCast(q.n)) == q.n,
                '-' => st.mode & @as(u32, @intCast(q.n)) == 0,
                else => if (q.text.len > 0) modeIs(q.text, st.mode) else st.mode & 0o7777 == q.n,
            },
            'L' => blk: {
                const unit: i64 = switch (q.unit) {
                    'k', 'K' => 1024,
                    'm', 'M' => 1 << 20,
                    'g', 'G' => 1 << 30,
                    't', 'T' => 1 << 40,
                    'p', 'P' => 512,
                    else => 1,
                };
                break :blk compare(q, @divTrunc(@as(i64, @intCast(st.size)) + unit - 1, unit));
            },
            'm', 'a', 'c' => blk: {
                const t: i64 = switch (q.kind) {
                    'm' => st.mtime,
                    'a' => st.atime,
                    else => st.ctime,
                };
                const unit: i64 = switch (q.unit) {
                    's', 'S' => 1,
                    'm' => 60,
                    'h' => 3600,
                    'w' => 7 * 86400,
                    'M' => 30 * 86400,
                    else => 86400,
                };
                break :blk compare(q, @divTrunc(u.nowSecs() - t, unit));
            },
            'e', '+' => blk: {
                _ = S.setVar("REPLY", path);
                S.dropVar("reply");
                const saved = S.last_status;
                defer S.last_status = saved;
                break :blk S.evalAs("globqual", self.a.dupe(u8, q.text) catch "") == 0;
            },
            else => false,
        };
    }
    fn compare(q: Qual, have: i64) bool {
        return switch (q.cmp) {
            '+' => have > q.n,
            '-' => have < q.n,
            else => have == q.n,
        };
    }
    fn modeIs(spec: []const u8, mode: u32) bool {
        var it = std.mem.splitScalar(u8, spec, ',');
        while (it.next()) |part| {
            const at = std.mem.indexOfAny(u8, part, "=+-") orelse return false;
            var who: u32 = 0;
            for (part[0..at]) |ch| who |= switch (ch) {
                'u' => 0o700,
                'g' => 0o070,
                'o' => 0o007,
                else => 0o777,
            };
            if (who == 0) who = 0o777;
            var bits: u32 = 0;
            for (part[at + 1 ..]) |ch| bits |= switch (ch) {
                'r' => 0o444,
                'w' => 0o222,
                'x' => 0o111,
                else => 0,
            };
            bits &= who;
            if (!switch (part[at]) {
                '+' => mode & bits == bits,
                '-' => mode & bits == 0,
                else => mode & who == bits,
            }) return false;
        }
        return true;
    }
};

const Walker = struct {
    a: Allocator,
    dots: bool,
    fold: bool,
    q: *Quals,
    out: u.Vec([]const u8),

    fn join(w: *Walker, base: []const u8, name: []const u8) []const u8 {
        if (base.len == 0) return w.a.dupe(u8, name) catch @panic("oom");
        const slash: []const u8 = if (base[base.len - 1] == '/') "" else "/";
        return std.mem.concat(w.a, u8, &.{ base, slash, name }) catch @panic("oom");
    }
    fn found(w: *Walker, path: []const u8) void {
        if (w.out.items.len < w.q.max and w.q.accept(path)) w.out.push(path);
    }
    fn walk(w: *Walker, base: []const u8, segs: []const []const u8) void {
        if (segs.len == 0) return w.found(base);
        const seg = segs[0];
        const links = u.same(seg, "***");
        if ((links or u.same(seg, "**")) and segs.len > 1) {
            w.walk(base, segs[1..]);
            return w.below(base, segs[1..], links);
        }
        if (seg.len == 0) {
            // the slash at the end: directories only
            if (u.isDir(base)) w.found(w.join(base, ""));
            return;
        }
        const text = if (w.fold) std.mem.concat(w.a, u8, &.{ "(#i)", seg }) catch seg else seg;
        var pat = Pattern.init(w.a, text);
        if (!hasSpecial(seg)) {
            const next = w.join(base, unescape(w.a, seg));
            if (segs.len == 1) {
                if (u.stat(next, false) != null) w.found(next);
            } else if (u.isDir(next)) w.walk(next, segs[1..]);
            return;
        }
        var ents = u.Vec(u.DirEnt).init(w.a);
        if (!u.listDirRaw(if (base.len == 0) "." else base, &ents)) return;
        for (ents.items) |en| {
            const name = std.mem.sliceTo(en.name, 0);
            if (name[0] == '.' and seg[0] != '.' and !w.dots) continue;
            if (!pat.matches(name)) continue;
            const next = w.join(base, name);
            if (segs.len == 1) w.found(next) else if (u.isDir(next)) w.walk(next, segs[1..]);
        }
    }
    fn below(w: *Walker, base: []const u8, rest: []const []const u8, links: bool) void {
        var ents = u.Vec(u.DirEnt).init(w.a);
        if (!u.listDirRaw(if (base.len == 0) "." else base, &ents)) return;
        for (ents.items) |en| {
            if (en.name[0] == '.' and !w.dots) continue;
            const next = w.join(base, std.mem.sliceTo(en.name, 0));
            const st = u.stat(next, links) orelse continue;
            if (st.mode & linux.S.IFMT != linux.S.IFDIR) continue;
            w.walk(next, rest);
            w.below(next, rest, links);
        }
    }
};

fn hasSpecial(s: []const u8) bool {
    const ext = Z.opt(.extendedglob);
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '*', '?', '(', '|' => return true,
        '[' => if (classEnd(s, i) != null) return true,
        '<' => if (P.rangeEnd(s, i) != null) return true,
        '^', '#', '~' => if (ext) return true,
        else => {},
    };
    return false;
}
fn unescape(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
        o.push(s[i]);
    }
    return o.items;
}

/// Where the qualifiers at the end of a pattern begin: "(" that is closed by the last character.
fn qualStart(f: S.Field) ?usize {
    const n = f.buf.len;
    if (n < 2 or f.buf[n - 1] != ')' or f.q[n - 1]) return null;
    var depth: usize = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        if (f.q[i]) continue;
        if (f.buf[i] == ')') depth += 1 else if (f.buf[i] == '(') {
            depth -= 1;
            if (depth == 0) break;
        }
    }
    if (depth != 0) return null;
    const inner = f.buf[i + 1 .. n - 1];
    if (std.mem.startsWith(u8, inner, "#q")) return i;
    if (!Z.opt(.bareglobqual) or std.mem.startsWith(u8, inner, "#")) return null;
    var at: usize = 0;
    while (at < inner.len) : (at += 1) switch (inner[at]) {
        // these have a string of their own
        'e', 'u', 'g', 'f', ':' => break,
        '|', '(', '~' => return null,
        else => {},
    };
    return i;
}

/// A text that stands for itself in a pattern.
pub fn quotedText(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    for (s) |ch| {
        if (ch < 0x80 and !std.ascii.isAlphanumeric(ch) and ch != '/' and ch != '_') o.push('\\');
        o.push(ch);
    }
    return o.items;
}
pub fn escaped(a: Allocator, f: S.Field) []const u8 {
    var o = u.Vec(u8).init(a);
    for (f.buf, f.q) |ch, q| {
        if (q and ch < 0x80 and !std.ascii.isAlphanumeric(ch) and ch != '/' and ch != '_' or ch == '\\' and q) o.push('\\');
        o.push(ch);
    }
    return o.items;
}

const Found = struct { path: []const u8, st: ?u.Stat };
const Order = struct { sorts: []const Sort, numeric: bool };
fn less(o: Order, x: Found, y: Found) bool {
    for (o.sorts) |s| {
        const r: std.math.Order = switch (s.by) {
            'N' => .eq,
            'n' => compareNames(x.path, y.path, o.numeric),
            'd' => std.math.order(std.mem.count(u8, y.path, "/"), std.mem.count(u8, x.path, "/")),
            else => blk: {
                const l = x.st orelse break :blk .eq;
                const r = y.st orelse break :blk .eq;
                break :blk switch (s.by) {
                    'L' => std.math.order(l.size, r.size),
                    'l' => std.math.order(l.nlink, r.nlink),
                    // the youngest first
                    'm' => if (l.mtime != r.mtime) std.math.order(r.mtime, l.mtime) else std.math.order(r.mtime_nsec, l.mtime_nsec),
                    'a' => std.math.order(r.atime, l.atime),
                    'c' => std.math.order(r.ctime, l.ctime),
                    else => .eq,
                };
            },
        };
        if (r != .eq) return (r == .lt) != s.down;
    }
    return false;
}
pub fn compareNames(x: []const u8, y: []const u8, numeric: bool) std.math.Order {
    if (!numeric) return std.mem.order(u8, x, y);
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const fi = i;
            const fj = j;
            while (i < x.len and std.ascii.isDigit(x[i])) i += 1;
            while (j < y.len and std.ascii.isDigit(y[j])) j += 1;
            const l = std.mem.trimStart(u8, x[fi..i], "0");
            const r = std.mem.trimStart(u8, y[fj..j], "0");
            if (l.len != r.len) return std.math.order(l.len, r.len);
            const o = std.mem.order(u8, l, r);
            if (o != .eq) return o;
            continue;
        }
        if (x[i] != y[j]) return std.math.order(x[i], y[j]);
        i += 1;
        j += 1;
    }
    return std.math.order(x.len - i, y.len - j);
}

/// The names that a word stands for. Nothing found is an error unless an option or (N) allows it.
pub fn expand(a: Allocator, f: S.Field, out: *u.Vec([]const u8)) S.ShErr!void {
    var q = Quals{ .a = a, .alts = u.Vec([]const Qual).init(a), .sorts = u.Vec(Sort).init(a), .numeric = Z.opt(.numericglobsort) };
    var body = f;
    if (qualStart(f)) |at| {
        var text = f.buf[at + 1 .. f.buf.len - 1];
        if (std.mem.startsWith(u8, text, "#q")) text = text[2..];
        try q.parse(text);
        body = .{ .buf = f.buf[0..at], .q = f.q[0..at] };
    }
    const pat = escaped(a, body);
    // split at the slashes outside of brackets
    var segs = u.Vec([]const u8).init(a);
    var base: []const u8 = "";
    var depth: usize = 0;
    var from: usize = 0;
    var i: usize = 0;
    while (i <= pat.len) : (i += 1) {
        if (i < pat.len) switch (pat[i]) {
            '\\' => {
                i += 1;
                continue;
            },
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => {},
        };
        if (i < pat.len and (pat[i] != '/' or depth > 0)) continue;
        if (i == 0 and pat.len > 0) base = "/" else if (i > from or i == pat.len and from > 0) segs.push(pat[from..i]);
        from = i + 1;
    }
    var w = Walker{ .a = a, .dots = q.dots or Z.opt(.globdots), .fold = !Z.opt(.caseglob), .q = &q, .out = u.Vec([]const u8).init(a) };
    w.walk(base, segs.items);
    if (S.flow != .none) return error.Abort;
    if (w.out.items.len == 0) {
        if (q.none_ok or Z.opt(.nullglob)) return;
        if (Z.opt(.cshnullglob)) {
            Z.csh_nomatch = true;
            return;
        }
        no_match = Z.opt(.nomatch);
        if (Z.opt(.nomatch)) return S.fatal(1, "no matches found: {s}", .{f.buf});
        out.push(f.buf);
        return;
    }
    any_match = true;
    if (q.sorts.items.len == 0) q.sorts.push(.{ .by = 'n', .down = false });
    const list = a.alloc(Found, w.out.items.len) catch return error.OutOfMemory;
    const need = for (q.sorts.items) |s| {
        if (s.by != 'n' and s.by != 'N') break true;
    } else false;
    for (w.out.items, list) |path, *x| x.* = .{ .path = path, .st = if (need) u.stat(path, false) else null };
    u.sort(Found, list, Order{ .sorts = q.sorts.items, .numeric = q.numeric }, less);
    var lo: usize = 0;
    var hi: usize = list.len;
    if (q.from) |text| {
        const comma = std.mem.indexOfScalar(u8, text, ',');
        const x = try Z.number(a, text[0..(comma orelse text.len)]);
        const y = if (comma) |k| try Z.number(a, text[k + 1 ..]) else x;
        const n: i64 = @intCast(list.len);
        const l = if (x < 0) n + x else x - 1;
        const h = if (y < 0) n + y + 1 else y;
        lo = @intCast(std.math.clamp(l, 0, n));
        hi = @intCast(std.math.clamp(h, @as(i64, @intCast(lo)), n));
        if (l < 0 and comma == null) hi = lo;
    }
    for (list[lo..hi]) |x| {
        var path = x.path;
        if (q.mark or q.mark_all or Z.opt(.markdirs)) if (u.stat(path, false)) |st| {
            const mark: u8 = switch (st.mode & linux.S.IFMT) {
                linux.S.IFDIR => '/',
                linux.S.IFLNK => if (q.mark_all) '@' else 0,
                linux.S.IFIFO => if (q.mark_all) '|' else 0,
                linux.S.IFSOCK => if (q.mark_all) '=' else 0,
                linux.S.IFREG => if (q.mark_all and st.mode & 0o111 != 0) '*' else 0,
                else => 0,
            };
            if (mark != 0) path = std.mem.concat(a, u8, &.{ path, &.{mark} }) catch path;
        };
        if (q.mods.len > 0) path = try Z.modifiers(a, path, q.mods);
        out.push(path);
    }
}
