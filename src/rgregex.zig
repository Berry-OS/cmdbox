// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// The regular expressions of rg: the syntax and the "leftmost-first" matching of Rust's regex
// crate (lazy quantifiers, \d \w \s \b, \p{..}, (?i), class operations, named groups). Not to be
// confused with the POSIX expressions of regex.zig and dfa.zig.
//
// A program works on whole characters, not on bytes: a byte that is not valid UTF-8 counts as a
// character of its own (raw_base + byte), which only (?-u) expressions can match. Searching runs
// a DFA that is built on the fly; captures, and searches that would take quadratic time, go
// through a Pike VM. Both need time linear in the input, whatever the pattern.
const std = @import("std");
const u = @import("util.zig");
const mem = @import("memops.zig");
const tables = @import("rgunicode.zig");
const pcre = @import("pcre.zig");

pub const max_char = 0x10ffff;
pub const raw_base = 0x110000;
const eof_sym = 0x1fffff;
const max_nodes = 1 << 20;
const max_nest = 250;

pub const Options = struct {
    insensitive: bool = false,
    smart: bool = false,
    fixed: bool = false,
    word: bool = false,
    whole: bool = false,
    unicode: bool = true,
    multiline: bool = false, // a match may span lines
    dotall: bool = false,
    crlf: bool = false,
    pcre: bool = false, // Perl-compatible, by backtracking
    term: u8 = '\n', // line terminator: never part of a match unless multiline
};
pub const Match = struct { start: usize, end: usize };
pub const Problem = struct { pattern: []const u8 = "", at: usize = 0, len: usize = 1, text: []const u8 = "" };
/// Why compile() returned null.
pub var problem: Problem = .{};

// ------------------------------------------------------------------ character sets
pub const Range = struct { lo: u32, hi: u32 };
pub const Ranges = u.Vec(Range);

fn lessRange(_: void, a: Range, b: Range) bool {
    return a.lo < b.lo;
}
pub fn normalize(set: *Ranges) void {
    if (set.items.len < 2) return;
    u.sort(Range, set.items, {}, lessRange);
    var n: usize = 0;
    for (set.items[1..]) |r| {
        const last = &set.items[n];
        if (r.lo <= last.hi + 1) {
            last.hi = @max(last.hi, r.hi);
        } else {
            n += 1;
            set.items[n] = r;
        }
    }
    set.items.len = n + 1;
}
pub fn negate(set: *Ranges, top: u32) void {
    normalize(set);
    var res = Ranges.init(u.alloc);
    var next: u32 = 0;
    for (set.items) |r| {
        if (r.lo > next) res.push(.{ .lo = next, .hi = r.lo - 1 });
        next = r.hi + 1;
    }
    if (next <= top) res.push(.{ .lo = next, .hi = top });
    set.* = res;
}
fn intersect(a: *Ranges, b: *Ranges) void {
    normalize(a);
    normalize(b);
    var res = Ranges.init(u.alloc);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.items.len and j < b.items.len) {
        const x = a.items[i];
        const y = b.items[j];
        if (@max(x.lo, y.lo) <= @min(x.hi, y.hi)) res.push(.{ .lo = @max(x.lo, y.lo), .hi = @min(x.hi, y.hi) });
        if (x.hi < y.hi) i += 1 else j += 1;
    }
    a.* = res;
}
pub fn holds(ranges: []const Range, c: u32) bool {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (ranges[mid].hi < c) lo = mid + 1 else hi = mid;
    }
    return lo < ranges.len and ranges[lo].lo <= c;
}
pub fn addTable(set: *Ranges, name: []const u8) bool {
    const data = for (tables.tables) |t| {
        if (u.same(t.name, name)) break t.data;
    } else return false;
    var at: u32 = 0;
    var i: usize = 0;
    var start: ?u32 = null;
    while (i < data.len) {
        var delta: u32 = 0;
        var shift: u5 = 0;
        while (true) {
            const b = data[i];
            i += 1;
            delta |= @as(u32, b & 0x7f) << shift;
            if (b < 0x80) break;
            shift += 7;
        }
        at += delta;
        if (start) |lo| {
            set.push(.{ .lo = lo, .hi = at - 1 });
            start = null;
        } else start = at;
    }
    if (start) |lo| set.push(.{ .lo = lo, .hi = max_char });
    return true;
}
const wctype = @cImport({
    @cInclude("wctype.h");
});
/// The other cases of `c`.
pub fn addCases(set: *Ranges, c: u32) void {
    var i: usize = 0;
    while (i < tables.fold_groups.len) {
        const end = std.mem.indexOfScalarPos(u21, &tables.fold_groups, i, 0).?;
        const group = tables.fold_groups[i..end];
        i = end + 1;
        for (group) |g| if (g == c) {
            for (group) |other| set.push(.{ .lo = other, .hi = other });
            return;
        };
    }
    const lower: u32 = @intCast(wctype.towlower(@intCast(c)));
    const upper: u32 = @intCast(wctype.towupper(@intCast(c)));
    // İ and ı have no simple folding
    if (c == 0x130 or c == 0x131) return;
    if (lower != c) set.push(.{ .lo = lower, .hi = lower });
    if (upper != c) set.push(.{ .lo = upper, .hi = upper });
}
pub fn foldCase(set: *Ranges, unicode: bool) void {
    const n = set.items.len;
    for (0..n) |k| {
        const r = set.items[k];
        if (r.lo == 0 and r.hi >= max_char) continue;
        var c = r.lo;
        const last_cased = if (unicode) @as(u32, 0x1e943) else 127;
        while (c <= @min(r.hi, last_cased)) : (c += 1) {
            if (!unicode) {
                if (std.ascii.isAlphabetic(@intCast(c))) set.push(.{ .lo = c ^ 0x20, .hi = c ^ 0x20 });
            } else addCases(set, c);
        }
    }
}

// ------------------------------------------------------------------ syntax tree
const Look = enum(u8) { bol, eol, text_start, text_end, word, not_word, word_start, word_end, start_half, end_half };
const Ast = union(enum) {
    empty,
    set: u32, // index into Parser.sets
    cat: []*Ast,
    alt: []*Ast,
    rep: struct { sub: *Ast, min: u32, max: u32, greedy: bool },
    group: struct { sub: *Ast, index: u32 },
    look: Look,
};
const inf = std.math.maxInt(u32);
const Flags = struct { i: bool = false, m: bool = true, s: bool = false, swap: bool = false, x: bool = false, u: bool = true };

pub const Set = struct { ascii: [2]u64, high: []const Range };

const Parser = struct {
    pat: []const u8 = "",
    i: usize = 0,
    flags: Flags = .{},
    opts: Options,
    nest: usize = 0,
    sets: u.Vec(Set),
    set_ranges: u.Vec([]const Range),
    names: u.Vec(?[]const u8), // by group number
    ascii_word: bool = false,
    has_literal: bool = false,
    has_upper: bool = false,

    const Error = error{Syntax};

    fn fail(self: *Parser, at: usize, len: usize, text: []const u8) Error {
        problem = .{ .pattern = self.pat, .at = at, .len = len, .text = text };
        return error.Syntax;
    }
    fn node(_: *Parser, value: Ast) *Ast {
        const n = u.alloc.create(Ast) catch @panic("oom");
        n.* = value;
        return n;
    }
    fn more(self: *Parser) bool {
        return self.i < self.pat.len;
    }
    fn sees(self: *Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, self.pat[self.i..], text);
    }
    fn eat(self: *Parser, text: []const u8) bool {
        if (!self.sees(text)) return false;
        self.i += text.len;
        return true;
    }
    fn skipSpace(self: *Parser) void {
        if (!self.flags.x) return;
        while (self.more()) {
            const c = self.pat[self.i];
            if (c == '#') {
                self.i = std.mem.indexOfScalarPos(u8, self.pat, self.i, '\n') orelse self.pat.len;
            } else if (std.ascii.isWhitespace(c)) self.i += 1 else return;
        }
    }
    fn char(self: *Parser) u32 {
        const s = decode(self.pat, self.i, self.pat.len);
        self.i += s.len;
        return s.sym;
    }

    /// `ranges` need not be sorted.
    fn newSet(self: *Parser, ranges: *Ranges) *Ast {
        normalize(ranges);
        if (!self.opts.multiline) {
            var without = Ranges.init(u.alloc);
            const t: u32 = self.opts.term;
            for (ranges.items) |r| {
                if (t < r.lo or t > r.hi) {
                    without.push(r);
                    continue;
                }
                if (r.lo < t) without.push(.{ .lo = r.lo, .hi = t - 1 });
                if (r.hi > t) without.push(.{ .lo = t + 1, .hi = r.hi });
            }
            ranges.* = without;
        }
        for (self.set_ranges.items, 0..) |have, k| {
            if (have.len != ranges.items.len) continue;
            for (have, ranges.items) |x, y| {
                if (x.lo != y.lo or x.hi != y.hi) break;
            } else return self.node(.{ .set = @intCast(k) });
        }
        var set = Set{ .ascii = .{ 0, 0 }, .high = &.{} };
        for (ranges.items, 0..) |r, k| {
            var c = r.lo;
            while (c <= r.hi and c < 128) : (c += 1) set.ascii[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            if (r.hi >= 128) {
                set.high = ranges.items[k..];
                break;
            }
        }
        self.sets.push(set);
        self.set_ranges.push(ranges.items);
        return self.node(.{ .set = @intCast(self.sets.items.len - 1) });
    }
    fn literal(self: *Parser, c: u32, start: usize) Error!*Ast {
        if (c == self.opts.term and !self.opts.multiline)
            return self.fail(start, 1, if (c == '\n') "the literal \"\\n\" is not allowed in a regex" else "the line terminator is not allowed in a regex");
        self.noteLiteral(c);
        var set = Ranges.init(u.alloc);
        set.push(.{ .lo = c, .hi = c });
        if (self.flags.i) foldCase(&set, self.flags.u);
        return self.newSet(&set);
    }
    fn noteLiteral(self: *Parser, c: u32) void {
        self.has_literal = true;
        if (c < 128) {
            if (std.ascii.isUpper(@intCast(c))) self.has_upper = true;
        } else if (c <= max_char and wctype.towlower(@intCast(c)) != c) self.has_upper = true;
    }

    fn parseAlt(self: *Parser) Error!*Ast {
        var list = u.Vec(*Ast).init(u.alloc);
        list.push(try self.parseCat());
        while (self.eat("|")) list.push(try self.parseCat());
        return if (list.items.len == 1) list.items[0] else self.node(.{ .alt = list.items });
    }
    fn parseCat(self: *Parser) Error!*Ast {
        var list = u.Vec(*Ast).init(u.alloc);
        while (true) {
            self.skipSpace();
            if (!self.more() or self.sees("|") or self.sees(")")) break;
            const atom = try self.parseAtom() orelse continue;
            list.push(try self.parseRepeat(atom));
        }
        return switch (list.items.len) {
            0 => self.node(.empty),
            1 => list.items[0],
            else => self.node(.{ .cat = list.items }),
        };
    }
    fn number(self: *Parser) Error!u32 {
        while (self.eat(" ")) {}
        const start = self.i;
        var n: u32 = 0;
        while (self.more() and std.ascii.isDigit(self.pat[self.i])) : (self.i += 1) {
            n = n *| 10 +| (self.pat[self.i] - '0');
        }
        if (self.i == start) return self.fail(start, 1, "repetition quantifier expects a valid decimal");
        while (self.eat(" ")) {}
        return n;
    }
    fn parseRepeat(self: *Parser, first: *Ast) Error!*Ast {
        var atom = first;
        var levels: usize = 0;
        while (true) {
            self.skipSpace();
            if (!self.more()) return atom;
            const start = self.i;
            var min: u32 = 0;
            var max: u32 = inf;
            switch (self.pat[self.i]) {
                '*' => self.i += 1,
                '+' => {
                    self.i += 1;
                    min = 1;
                },
                '?' => {
                    self.i += 1;
                    max = 1;
                },
                '{' => {
                    self.i += 1;
                    min = try self.number();
                    max = min;
                    if (self.eat(",")) {
                        while (self.eat(" ")) {}
                        max = if (self.sees("}")) inf else try self.number();
                    }
                    if (!self.eat("}")) return self.fail(start, 1, "unclosed counted repetition");
                    if (max < min) return self.fail(start, self.i - start, "invalid repetition count range, the start must be <= the end");
                },
                else => return atom,
            }
            levels += 1;
            if (levels > max_nest) return self.fail(start, 1, "exceeds the nest limit");
            const lazy = self.eat("?");
            atom = self.node(.{ .rep = .{ .sub = atom, .min = min, .max = max, .greedy = lazy == self.flags.swap } });
        }
    }
    /// null: nothing to match, only a change of flags
    fn parseAtom(self: *Parser) Error!?*Ast {
        const start = self.i;
        switch (self.pat[self.i]) {
            '(' => return self.parseGroup(),
            '[' => {
                var set = try self.parseClass(0);
                return self.newSet(&set);
            },
            '\\' => return try self.parseEscape(),
            '*', '+', '?', '{' => return self.fail(start, 1, "repetition operator missing expression"),
            '.' => {
                self.i += 1;
                var set = Ranges.init(u.alloc);
                if (!self.flags.s) {
                    set.push(.{ .lo = '\n', .hi = '\n' });
                    if (self.opts.crlf) set.push(.{ .lo = '\r', .hi = '\r' });
                }
                negate(&set, self.top());
                return self.newSet(&set);
            },
            '^' => {
                self.i += 1;
                return self.node(.{ .look = if (self.flags.m) .bol else .text_start });
            },
            '$' => {
                self.i += 1;
                return self.node(.{ .look = if (self.flags.m) .eol else .text_end });
            },
            else => return try self.literal(self.char(), start),
        }
    }
    fn top(self: *Parser) u32 {
        return if (self.flags.u) max_char else raw_base + 255;
    }
    fn parseGroup(self: *Parser) Error!?*Ast {
        const start = self.i;
        const outer = self.flags;
        self.i += 1;
        var index: ?u32 = null;
        if (self.sees("?=") or self.sees("?!") or self.sees("?<=") or self.sees("?<!"))
            return self.fail(start, if (self.sees("?<")) 4 else 3, "look-around, including look-ahead and look-behind, is not supported");
        if (self.eat("?P<") or self.eat("?<")) {
            const from = self.i;
            while (self.more() and self.pat[self.i] != '>') : (self.i += 1) {
                const c = self.pat[self.i];
                if (!(std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or self.i > from and (std.ascii.isDigit(c) or c == '.' or c == '[' or c == ']')))
                    return self.fail(self.i, 1, "invalid capture group character");
            }
            const name = self.pat[from..self.i];
            if (!self.eat(">")) return self.fail(from, 1, "unclosed capture group name");
            if (name.len == 0) return self.fail(from, 1, "empty capture group name");
            for (self.names.items) |have| if (have) |h| if (u.same(h, name))
                return self.fail(from, name.len, "duplicate capture group name");
            index = @intCast(self.names.items.len);
            self.names.push(name);
        } else if (self.eat("?")) {
            var on = true;
            while (true) : (self.i += 1) {
                if (!self.more()) return self.fail(start, 1, "unclosed group");
                switch (self.pat[self.i]) {
                    'i' => self.flags.i = on,
                    'm' => self.flags.m = on,
                    's' => self.flags.s = on,
                    'U' => self.flags.swap = on,
                    'x' => self.flags.x = on,
                    'u' => self.flags.u = on,
                    'R' => {},
                    '-' => {
                        if (!on) return self.fail(self.i, 1, "flag negation operator repeated");
                        on = false;
                    },
                    ':' => break,
                    ')' => {
                        if (self.i == start + 2) return self.fail(self.i - 1, 1, "repetition operator missing expression");
                        self.i += 1;
                        return null; // until the end of the enclosing group
                    },
                    else => return self.fail(self.i, 1, "unrecognized flag"),
                }
            }
            self.i += 1;
        } else {
            index = @intCast(self.names.items.len);
            self.names.push(null);
        }
        self.nest += 1;
        if (self.nest > max_nest) return self.fail(start, 1, "exceeds the nest limit");
        const sub = try self.parseAlt();
        self.nest -= 1;
        if (!self.eat(")")) return self.fail(start, 1, "unclosed group");
        self.flags = outer;
        return if (index) |k| self.node(.{ .group = .{ .sub = sub, .index = k } }) else sub;
    }
    fn lookNode(self: *Parser, look: Look) *Ast {
        if (!self.flags.u) self.ascii_word = true;
        return self.node(.{ .look = look });
    }
    fn parseEscape(self: *Parser) Error!*Ast {
        const start = self.i;
        if (start + 1 >= self.pat.len) return self.fail(start, 1, "incomplete escape sequence, reached end of pattern prematurely");
        const c = self.pat[start + 1];
        const look: ?Look = switch (c) {
            'A' => .text_start,
            'z' => .text_end,
            'B' => .not_word,
            '<' => .word_start,
            '>' => .word_end,
            'b' => blk: {
                self.i += 2;
                if (self.eat("{start}")) break :blk .word_start;
                if (self.eat("{end}")) break :blk .word_end;
                if (self.eat("{start-half}")) break :blk .start_half;
                if (self.eat("{end-half}")) break :blk .end_half;
                self.i -= 2;
                break :blk .word;
            },
            else => null,
        };
        if (look) |l| {
            if (self.i == start) self.i += 2;
            return self.lookNode(l);
        }
        var set = Ranges.init(u.alloc);
        if (try self.escapedClass(&set)) return self.newSet(&set);
        return self.literal(try self.escapedChar(), start);
    }
    /// \d \w \s \p and their opposites
    fn escapedClass(self: *Parser, set: *Ranges) Error!bool {
        const start = self.i;
        const c = self.pat[start + 1];
        switch (c) {
            'd', 'D', 'w', 'W', 's', 'S' => {
                self.i += 2;
                const name = switch (c | 0x20) {
                    'd' => "digit",
                    'w' => "word",
                    else => "space",
                };
                if (self.flags.u) _ = addTable(set, name) else _ = asciiClass(set, name);
                if (c < 'a') negate(set, self.top());
                return true;
            },
            'p', 'P' => {
                self.i += 2;
                if (!self.more()) return self.fail(start, 2, "incomplete escape sequence, reached end of pattern prematurely");
                var name = self.pat[self.i .. self.i + 1];
                if (name[0] == '{') {
                    const end = std.mem.indexOfScalarPos(u8, self.pat, self.i, '}') orelse
                        return self.fail(start, self.pat.len - start, "invalid Unicode character class");
                    name = self.pat[self.i + 1 .. end];
                    self.i = end + 1;
                } else self.i += 1;
                if (!property(set, name)) return self.fail(start, self.i - start, "Unicode property not found");
                if (self.flags.i) foldCase(set, true);
                if (c == 'P') negate(set, max_char);
                return true;
            },
            else => return false,
        }
    }
    fn hexDigits(self: *Parser, start: usize, count: usize) Error!u32 {
        var value: u32 = 0;
        const braces = self.eat("{");
        const from = self.i;
        while (self.more() and (if (braces) self.pat[self.i] != '}' else self.i < from + count)) : (self.i += 1) {
            const digit = std.fmt.charToDigit(self.pat[self.i], 16) catch return self.fail(self.i, 1, "invalid hexadecimal digit");
            value = value *| 16 +| digit;
        }
        if (braces and self.i == from) return self.fail(start, self.i - start, "hexadecimal literal empty");
        if (braces and !self.eat("}") or !braces and self.i < from + count)
            return self.fail(start, self.i - start, "incomplete escape sequence, reached end of pattern prematurely");
        if (value > max_char or value >= 0xd800 and value < 0xe000) return self.fail(start, self.i - start, "hexadecimal literal is not a Unicode scalar value");
        return value;
    }
    fn escapedChar(self: *Parser) Error!u32 {
        const start = self.i;
        self.i += 2;
        const c = self.pat[start + 1];
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 0x0c,
            'v' => return 0x0b,
            'a' => return 0x07,
            'x' => {
                const value = try self.hexDigits(start, 2);
                return if (!self.flags.u and value >= 0x80 and value <= 0xff) raw_base + value else value;
            },
            'u' => return self.hexDigits(start, 4),
            'U' => return self.hexDigits(start, 8),
            '0'...'9' => return self.fail(start, 2, "backreferences are not supported"),
            else => {
                if (std.ascii.isAlphabetic(c) or c >= 0x80 or c == '<' or c == '>') return self.fail(start, 2, "unrecognized escape sequence");
                return c;
            },
        }
    }

    /// From '[' to after the matching ']'.
    fn parseClass(self: *Parser, depth: usize) Error!Ranges {
        const start = self.i;
        if (depth > max_nest) return self.fail(start, 1, "exceeds the nest limit");
        self.i += 1;
        const not = self.eat("^");
        var acc: ?Ranges = null;
        var op: u8 = 0;
        var cur = Ranges.init(u.alloc);
        var first = true;
        while (true) {
            self.skipSpace();
            if (!self.more()) return self.fail(start, 1, "unclosed character class");
            const c = self.pat[self.i];
            const next = if (self.i + 1 < self.pat.len) self.pat[self.i + 1] else 0;
            const is_op = next == c and (c == '&' or c == '~' or c == '-' and !first);
            if (is_op or c == ']' and !first) {
                if (acc) |*have| switch (op) {
                    '&' => intersect(have, &cur),
                    else => {
                        var both = Ranges.init(u.alloc);
                        both.pushSlice(have.items);
                        intersect(&both, &cur);
                        if (op == '~') have.pushSlice(cur.items) else both = cur;
                        negate(&both, raw_base + 255);
                        intersect(have, &both);
                    },
                } else acc = cur;
                cur = Ranges.init(u.alloc);
                if (is_op) {
                    op = c;
                    self.i += 2;
                    first = false;
                    continue;
                }
                self.i += 1;
                break;
            }
            first = false;
            if (c == '[') {
                if (next == ':') if (self.posixClass(&cur)) continue;
                const nested = try self.parseClass(depth + 1);
                cur.pushSlice(nested.items);
                continue;
            }
            if (c == '\\') {
                if (next == 0) return self.fail(self.i, 1, "incomplete escape sequence, reached end of pattern prematurely");
                if (try self.escapedClass(&cur)) continue;
            }
            var range = Ranges.init(u.alloc);
            const from = self.i;
            const lo = try self.classChar();
            var hi = lo;
            if (self.sees("-") and !self.sees("-]") and !self.sees("--")) {
                self.i += 1;
                if (!self.more()) return self.fail(start, 1, "unclosed character class");
                hi = try self.classChar();
                if (hi < lo) return self.fail(from, self.i - from, "invalid character class range, the start must be <= the end");
            }
            range.push(.{ .lo = lo, .hi = hi });
            if (self.flags.i) foldCase(&range, self.flags.u);
            cur.pushSlice(range.items);
        }
        var res = acc.?;
        if (not) negate(&res, self.top()) else normalize(&res);
        return res;
    }
    fn classChar(self: *Parser) Error!u32 {
        const start = self.i;
        const c = if (self.pat[self.i] == '\\') blk: {
            if (self.i + 1 < self.pat.len) switch (self.pat[self.i + 1]) {
                'd', 'D', 'w', 'W', 's', 'S', 'p', 'P' => return self.fail(start, 2, "invalid range boundary, must be a literal"),
                'b', 'B', 'A', 'z' => return self.fail(start, 2, "invalid escape sequence found in character class"),
                else => {},
            } else return self.fail(start, 1, "incomplete escape sequence, reached end of pattern prematurely");
            break :blk try self.escapedChar();
        } else self.char();
        self.noteLiteral(c);
        return c;
    }
    fn posixClass(self: *Parser, set: *Ranges) bool {
        const end = std.mem.indexOfPos(u8, self.pat, self.i, ":]") orelse return false;
        var name = self.pat[self.i + 2 .. end];
        const not = std.mem.startsWith(u8, name, "^");
        if (not) name = name[1..];
        var one = Ranges.init(u.alloc);
        if (!asciiClass(&one, name)) return false;
        if (self.flags.i) foldCase(&one, self.flags.u);
        if (not) negate(&one, self.top());
        set.pushSlice(one.items);
        self.i = end + 2;
        return true;
    }
};

pub fn asciiClass(set: *Ranges, name: []const u8) bool {
    const defs = [_]struct { []const u8, []const u8 }{
        .{ "alnum", "09AZaz" },           .{ "alpha", "AZaz" },     .{ "ascii", "\x00\x7f" }, .{ "blank", "\t\t  " },
        .{ "cntrl", "\x00\x1f\x7f\x7f" }, .{ "digit", "09" },       .{ "graph", "!~" },       .{ "lower", "az" },
        .{ "print", " ~" },               .{ "punct", "!/:@[`{~" }, .{ "space", "\t\r  " },   .{ "upper", "AZ" },
        .{ "word", "09AZ__az" },          .{ "xdigit", "09AFaf" },
    };
    for (defs) |d| if (u.same(d[0], name)) {
        var k: usize = 0;
        while (k < d[1].len) : (k += 2) set.push(.{ .lo = d[1][k], .hi = d[1][k + 1] });
        return true;
    };
    return false;
}
pub fn property(set: *Ranges, raw: []const u8) bool {
    var buf: [40]u8 = undefined;
    var n: usize = 0;
    var text = raw;
    // sc=Han, script=Han, gc=Lu
    if (std.mem.indexOfAny(u8, raw, "=:")) |eq| text = raw[eq + 1 ..];
    for (text) |c| {
        if (c == '_' or c == ' ' or c == '-') continue;
        if (n == buf.len) return false;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    const name = buf[0..n];
    if (u.same(name, "any")) {
        set.push(.{ .lo = 0, .hi = max_char });
        return true;
    }
    if (u.same(name, "ascii")) return asciiClass(set, "ascii");
    const long = [_]struct { []const u8, []const u8 }{
        .{ "letter", "l" },          .{ "uppercaseletter", "lu" },  .{ "lowercaseletter", "ll" }, .{ "titlecaseletter", "lt" },
        .{ "modifierletter", "lm" }, .{ "otherletter", "lo" },      .{ "mark", "m" },             .{ "number", "n" },
        .{ "nd", "digit" },          .{ "decimalnumber", "digit" }, .{ "punctuation", "p" },      .{ "punct", "p" },
        .{ "symbol", "s" },          .{ "currencysymbol", "sc" },   .{ "mathsymbol", "sm" },      .{ "separator", "z" },
        .{ "spaceseparator", "zs" }, .{ "control", "cc" },          .{ "cntrl", "cc" },           .{ "format", "cf" },
        .{ "alpha", "alphabetic" },  .{ "upper", "uppercase" },     .{ "lower", "lowercase" },    .{ "whitespace", "space" },
        .{ "hani", "han" },          .{ "hira", "hiragana" },       .{ "kana", "katakana" },      .{ "hang", "hangul" },
        .{ "latn", "latin" },        .{ "grek", "greek" },          .{ "cyrl", "cyrillic" },      .{ "arab", "arabic" },
        .{ "hebr", "hebrew" },
    };
    for (long) |l| if (u.same(l[0], name)) return addTable(set, l[1]);
    // these two are only our own names for a table
    if (u.same(name, "word") or u.same(name, "digit")) return false;
    return addTable(set, name);
}

// ------------------------------------------------------------------ program
const Op = enum(u8) { set, split, save, look, match };
const Node = struct { op: Op, a: u32 = 0, b: u32 = 0, arg: u32 = 0 };

const Builder = struct {
    nodes: u.Vec(Node),
    looks: bool = false,

    const Error = error{TooBig};
    fn emit(self: *Builder, n: Node) Error!u32 {
        if (self.nodes.items.len >= max_nodes) return error.TooBig;
        self.nodes.push(n);
        return @intCast(self.nodes.items.len - 1);
    }
    fn split(self: *Builder, first: u32, second: u32, greedy: bool) Error!u32 {
        return self.emit(.{ .op = .split, .a = if (greedy) first else second, .b = if (greedy) second else first });
    }
    /// The entry of `ast` followed by `next`.
    fn build(self: *Builder, ast: *const Ast, next: u32) Error!u32 {
        switch (ast.*) {
            .empty => return next,
            .set => |k| return self.emit(.{ .op = .set, .a = next, .arg = k }),
            .look => |l| {
                self.looks = true;
                return self.emit(.{ .op = .look, .a = next, .arg = @intFromEnum(l) });
            },
            .cat => |list| {
                var cur = next;
                var k = list.len;
                while (k > 0) {
                    k -= 1;
                    cur = try self.build(list[k], cur);
                }
                return cur;
            },
            .alt => |list| {
                var cur = try self.build(list[list.len - 1], next);
                var k = list.len - 1;
                while (k > 0) {
                    k -= 1;
                    cur = try self.split(try self.build(list[k], next), cur, true);
                }
                return cur;
            },
            .group => |g| {
                const end = try self.emit(.{ .op = .save, .a = next, .arg = 2 * g.index + 1 });
                return self.emit(.{ .op = .save, .a = try self.build(g.sub, end), .arg = 2 * g.index });
            },
            .rep => |r| {
                var cur = next;
                var count = r.min;
                if (r.max == inf) {
                    const loop = try self.split(0, next, r.greedy);
                    const body = try self.build(r.sub, loop);
                    const back = &self.nodes.items[loop];
                    if (r.greedy) back.a = body else back.b = body;
                    if (r.min > 0) {
                        cur = body;
                        count -= 1;
                    } else cur = if (nullable(r.sub)) try self.split(body, next, r.greedy) else loop;
                } else for (r.min..r.max) |_| {
                    cur = try self.split(try self.build(r.sub, cur), next, r.greedy);
                }
                for (0..count) |_| cur = try self.build(r.sub, cur);
                return cur;
            },
        }
    }
};
fn nullable(ast: *const Ast) bool {
    return switch (ast.*) {
        .empty, .look => true,
        .set => false,
        .cat => |list| for (list) |a| {
            if (!nullable(a)) break false;
        } else true,
        .alt => |list| for (list) |a| {
            if (nullable(a)) break true;
        } else false,
        .rep => |r| r.min == 0 or nullable(r.sub),
        .group => |g| nullable(g.sub),
    };
}

// ------------------------------------------------------------------ input
const Sym = struct { sym: u32, len: usize };
pub inline fn decode(text: []const u8, i: usize, limit: usize) Sym {
    const c = text[i];
    return if (c < 0x80) .{ .sym = c, .len = 1 } else decodeWide(text[i..limit]);
}
fn decodeWide(text: []const u8) Sym {
    const raw = Sym{ .sym = raw_base + @as(u32, text[0]), .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return raw;
    if (len > text.len) return raw;
    const c = std.unicode.utf8Decode(text[0..len]) catch return raw;
    return .{ .sym = c, .len = len };
}
pub fn decodeBefore(text: []const u8, end: usize) u32 {
    if (text[end - 1] < 0x80) return text[end - 1];
    var k: usize = 1;
    while (k <= 4 and k <= end) : (k += 1) {
        if (text[end - k] & 0xc0 == 0x80) continue;
        const s = decodeWide(text[end - k .. end]);
        if (s.len == k) return s.sym;
        break;
    }
    return raw_base + @as(u32, text[end - 1]);
}
/// Length of the character at `i`, for stepping over it.
pub fn charLen(text: []const u8, i: usize) usize {
    return if (i < text.len) decode(text, i, text.len).len else 1;
}

/// What an assertion can ask about the character before a position.
const Before = packed struct(u8) { text: bool = false, line: bool = false, word: bool = false, raw: bool = false, pad: u4 = 0 };

// ------------------------------------------------------------------ DFA
const todo: u32 = 0x8000_0000;
const hit: u32 = 0x4000_0000; // a match ends before the character of this transition
const max_states = 2500;

const Dfa = struct {
    re: *Regex,
    unanchored: bool, // only tells that there is a match, not which one
    table: u.Vec(u32), // 256 entries a state; a state is named by the offset of its entries
    kernels: u.Vec([]u32),
    before: u.Vec(Before),
    at_end: u.Vec(u8), // 0 unknown, 1 no match when the input ends here, 2 match
    chain: u.Vec(u32),
    heads: [1024]u32 = @splat(0),
    initial: [16]u32 = @splat(todo),
    wide: []Wide = &.{}, // transitions of characters outside ASCII
    mark: []u32,
    gen: u32 = 0,
    stack: u.Vec(u32),
    out: u.Vec(u32),
    fresh: u.Vec(u32),

    const Wide = struct { state: u32, sym: u32, to: u32 };

    fn init(re: *Regex, unanchored: bool) *Dfa {
        const d = u.alloc.create(Dfa) catch @panic("oom");
        const ints = u.Vec(u32).init(u.alloc);
        d.* = .{
            .re = re,
            .unanchored = unanchored,
            .table = ints,
            .kernels = u.Vec([]u32).init(u.alloc),
            .before = u.Vec(Before).init(u.alloc),
            .at_end = u.Vec(u8).init(u.alloc),
            .chain = ints,
            .mark = u.alloc.alloc(u32, re.nodes.len) catch @panic("oom"),
            .stack = ints,
            .out = ints,
            .fresh = ints,
        };
        @memset(d.mark, 0);
        d.reset();
        return d;
    }
    fn reset(self: *Dfa) void {
        for (self.kernels.items) |k| u.alloc.free(k);
        self.table.items.len = 0;
        self.kernels.items.len = 0;
        self.before.items.len = 0;
        self.at_end.items.len = 0;
        self.chain.items.len = 0;
        self.heads = @splat(0);
        self.initial = @splat(todo);
        for (self.wide) |*w| w.state = todo;
        self.fresh.items.len = 0;
        _ = self.intern(.{}); // state 0: nothing can match any more
        @memset(self.table.items[0..128], 0);
    }
    /// The state for the nodes in self.fresh.
    fn intern(self: *Dfa, before: Before) u32 {
        const kernel = self.fresh.items;
        var hash: u32 = @as(u8, @bitCast(before));
        for (kernel) |n| hash = (hash ^ n) *% 0x9e3779b1;
        const head = &self.heads[hash >> 22];
        var k = head.*;
        while (k != 0) : (k = self.chain.items[k - 1]) {
            if (self.before.items[k - 1] == before and std.mem.eql(u32, self.kernels.items[k - 1], kernel)) return (k - 1) << 8;
        }
        const id: u32 = @intCast(self.kernels.items.len);
        self.kernels.push(u.alloc.dupe(u32, kernel) catch @panic("oom"));
        self.before.push(before);
        self.at_end.push(0);
        self.chain.push(head.*);
        head.* = id + 1;
        self.table.pushN(todo, 256);
        return id << 8;
    }
    fn nextMark(self: *Dfa) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            @memset(self.mark, 0);
            self.gen = 1;
        }
    }
    /// Follow everything that needs no input. Leaves the character sets in self.out, best first;
    /// what comes after a match is dropped.
    fn closure(self: *Dfa, kernel: []const u32, before: Before, sym: u32) bool {
        self.nextMark();
        self.out.items.len = 0;
        for (kernel) |seed| {
            self.stack.items.len = 0;
            self.stack.push(seed);
            while (self.stack.items.len > 0) {
                const n = self.stack.items[self.stack.items.len - 1];
                self.stack.pop();
                if (self.mark[n] == self.gen) continue;
                self.mark[n] = self.gen;
                const node = self.re.nodes[n];
                switch (node.op) {
                    .set => self.out.push(n),
                    .match => return true,
                    .save => self.stack.push(node.a),
                    .split => {
                        self.stack.push(node.b);
                        self.stack.push(node.a);
                    },
                    .look => if (self.re.passes(@enumFromInt(node.arg), before, sym)) self.stack.push(node.a),
                }
            }
        }
        return false;
    }
    fn step(self: *Dfa, state: u32, sym: u32) u32 {
        const id = state >> 8;
        const matched = self.closure(self.kernels.items[id], self.before.items[id], sym);
        self.fresh.items.len = 0;
        const flag = if (matched) hit else 0;
        if (matched and self.unanchored) return self.keep(state, sym, hit);
        self.nextMark();
        for (self.out.items) |n| {
            const node = self.re.nodes[n];
            if (self.mark[node.a] != self.gen and self.re.has(node.arg, sym)) {
                self.mark[node.a] = self.gen;
                self.fresh.push(node.a);
            }
        }
        if (self.unanchored) {
            if (self.mark[self.re.start] != self.gen) self.fresh.push(self.re.start);
            u.sort(u32, self.fresh.items, {}, std.sort.asc(u32));
        } else if (self.fresh.items.len == 0) return self.keep(state, sym, flag);
        const before = self.re.after(sym);
        if (self.kernels.items.len >= max_states) {
            // start over with an empty cache; `state` is gone
            var saved = self.fresh;
            self.fresh = u.Vec(u32).init(u.alloc);
            self.reset();
            self.fresh.deinit();
            self.fresh = saved;
            saved = undefined;
            return self.intern(before) | flag;
        }
        return self.keep(state, sym, self.intern(before) | flag);
    }
    fn keep(self: *Dfa, state: u32, sym: u32, to: u32) u32 {
        if (sym < 0x80) {
            self.table.items[state + sym] = to;
        } else {
            if (self.wide.len == 0) {
                self.wide = u.alloc.alloc(Wide, 4096) catch @panic("oom");
                for (self.wide) |*w| w.state = todo;
            }
            self.wide[slot(state, sym)] = .{ .state = state, .sym = sym, .to = to };
        }
        return to;
    }
    inline fn slot(state: u32, sym: u32) usize {
        return (sym ^ (state >> 8) *% 0x9e5) & 4095;
    }
    fn follow(self: *Dfa, state: u32, sym: u32) u32 {
        if (sym >= 0x80 and self.wide.len > 0) {
            const w = self.wide[slot(state, sym)];
            if (w.state == state and w.sym == sym) return w.to;
        }
        return self.step(state, sym);
    }
    fn begin(self: *Dfa, before: Before) u32 {
        const k: u8 = @bitCast(before);
        if (self.initial[k] == todo) {
            self.fresh.items.len = 0;
            self.fresh.push(self.re.start);
            self.initial[k] = self.intern(before);
        }
        return self.initial[k];
    }
    fn endsHere(self: *Dfa, state: u32) bool {
        const id = state >> 8;
        if (self.at_end.items[id] == 0)
            self.at_end.items[id] = if (self.closure(self.kernels.items[id], self.before.items[id], eof_sym)) 2 else 1;
        return self.at_end.items[id] == 2;
    }

    /// Is there a match in text[from..limit]? Returns a position in its last line. `end`: the input ends at limit.
    fn exists(self: *Dfa, text: []const u8, from: usize, limit: usize, end: bool) ?usize {
        var s = self.begin(self.re.beforeAt(text, from));
        var tab = self.table.items.ptr;
        var i = from;
        while (i < limit) {
            var to = tab[s + text[i]];
            if (to < hit) {
                s = to;
                i += 1;
                continue;
            }
            var len: usize = 1;
            if (to & todo != 0) {
                const c = decode(text, i, limit);
                len = c.len;
                to = self.follow(s, c.sym);
                tab = self.table.items.ptr;
            }
            if (to & hit != 0) return i;
            s = to;
            i += len;
        }
        return if (end and self.endsHere(s)) limit else null;
    }
    /// The end of the match that starts at `from`, looking at no more than `budget` bytes.
    fn matchAt(self: *Dfa, text: []const u8, from: usize, budget: *usize) ?usize {
        var s = self.begin(self.re.beforeAt(text, from));
        var i = from;
        var last: ?usize = null;
        while (i < text.len) {
            var to = self.table.items[s + text[i]];
            var len: usize = 1;
            if (to & todo != 0) {
                const c = decode(text, i, text.len);
                len = c.len;
                to = self.follow(s, c.sym);
            }
            if (to & hit != 0) last = i;
            s = to & ~hit;
            if (s == 0) break;
            i += len;
        } else if (self.endsHere(s)) last = i;
        budget.* -|= i - from;
        return last;
    }
};

// ------------------------------------------------------------------ the regex
pub const Regex = struct {
    nodes: []const Node,
    sets: []const Set,
    names: []const ?[]const u8,
    start: u32,
    opts: Options,
    looks: bool,
    ascii_word: bool,
    word_set: []const Range = &.{},
    /// Text that is part of every match (in lower case when lit_fold); empty: none known.
    lit: []const u8 = "",
    lit_fold: bool = false,
    /// Every match contains one of these; used when `lit` says little.
    needles: []const mem.Needle = &.{},
    /// `lit` is all there is to the pattern.
    exact: bool = false,
    first: [256]bool = @splat(true), // bytes a match can start with
    any: *Dfa = undefined,
    one: *Dfa = undefined,
    vm: ?*Vm = null,
    perl: ?*pcre.Regex = null,
    last: []usize = &.{}, // groups of the match found last

    fn has(self: *const Regex, set: u32, sym: u32) bool {
        const s = &self.sets[set];
        if (sym < 128) return s.ascii[sym >> 6] >> @intCast(sym & 63) & 1 != 0;
        return holds(s.high, sym);
    }
    fn isWord(self: *const Regex, sym: u32) bool {
        if (sym < 128) return std.ascii.isAlphanumeric(@intCast(sym)) or sym == '_';
        return !self.ascii_word and holds(self.word_set, sym);
    }
    fn endsLine(self: *const Regex, sym: u32) bool {
        return sym == '\n' or sym == self.opts.term;
    }
    fn after(self: *const Regex, sym: u32) Before {
        if (!self.looks) return .{};
        return .{ .text = !self.opts.multiline and sym == self.opts.term, .line = self.endsLine(sym), .word = self.isWord(sym), .raw = sym >= raw_base and !self.ascii_word };
    }
    fn beforeAt(self: *const Regex, text: []const u8, at: usize) Before {
        if (!self.looks) return .{};
        return if (at == 0) .{ .text = true, .line = true } else self.after(decodeBefore(text, at));
    }
    fn passes(self: *const Regex, look: Look, before: Before, next: u32) bool {
        const word = next != eof_sym and self.isWord(next);
        return switch (look) {
            .bol => before.line,
            .eol => next == eof_sym or self.endsLine(next),
            .text_start => before.text,
            .text_end => next == eof_sym or !self.opts.multiline and next == self.opts.term,
            .word => before.word != word,
            .not_word => before.word == word and !before.raw and (next == eof_sym or next < raw_base or self.ascii_word),
            .word_start => !before.word and word,
            .word_end => before.word and !word,
            .start_half => !before.word and !before.raw,
            .end_half => !word and (next == eof_sym or next < raw_base or self.ascii_word),
        };
    }

    /// Could a match contain the line terminator, or depend on where the lines end?
    pub fn canMatchTerm(self: *const Regex) bool {
        if (self.perl != null) return true;
        for (self.nodes) |n| switch (n.op) {
            .set => if (self.has(n.arg, self.opts.term)) return true,
            .look => switch (@as(Look, @enumFromInt(n.arg))) {
                .bol, .eol, .text_start, .text_end => return true,
                else => {},
            },
            else => {},
        };
        return false;
    }

    /// Finds a line with a match in text[from..limit], where `from` starts a line; returns a
    /// position in it (the last of its lines). `end`: the text ends at limit, in an unfinished line.
    pub fn anyLine(self: *Regex, text: []const u8, from: usize, limit: usize, end: bool) ?usize {
        if (self.perl) |p| return self.perlLine(p, text[0..limit], from);
        if (self.lit.len == 0 and self.needles.len == 0) return self.any.exists(text, from, limit, end);
        var pos = from;
        while (self.findLit(text[0..limit], pos)) |at| {
            if (self.exact) return at;
            if (self.opts.multiline) return self.any.exists(text, from, limit, end);
            const line = if (std.mem.lastIndexOfScalar(u8, text[pos..at], self.opts.term)) |nl| pos + nl + 1 else pos;
            const stop = std.mem.indexOfScalarPos(u8, text[0..limit], at, self.opts.term);
            if (self.any.exists(text, line, if (stop) |s| s + 1 else limit, stop == null)) |found| return found;
            pos = (stop orelse return null) + 1;
        }
        return null;
    }
    fn findLit(self: *const Regex, text: []const u8, from: usize) ?usize {
        if (self.needles.len > 0) return mem.findAny(text, from, self.needles);
        return if (self.lit_fold) mem.findNoCase(text, from, self.lit) else mem.find(text, from, self.lit);
    }
    /// The leftmost match at or after `from`; `text` ends where the line (or the file) does.
    pub fn find(self: *Regex, text: []const u8, from: usize) ?Match {
        if (self.perl) |p| return self.perlFind(p, text, from);
        if (self.exact) {
            const at = self.findLit(text, from) orelse return null;
            return .{ .start = at, .end = at + self.lit.len };
        }
        if ((self.lit.len > 0 or self.needles.len > 0) and self.findLit(text, from) == null) return null;
        var budget = 16 * (text.len - from) + 4096;
        var at = from;
        while (true) {
            while (at < text.len and !self.first[text[at]]) at += 1;
            if (self.one.matchAt(text, at, &budget)) |end| return .{ .start = at, .end = end };
            if (at >= text.len) return null;
            if (budget == 0) break;
            at += 1; // inside of a character only an empty match is possible
        }
        var slots: [2]usize = undefined;
        if (!self.pike().run(text, at, false, &slots)) return null;
        return .{ .start = slots[0], .end = slots[1] };
    }
    /// The groups of a match that find() returned: slots[2n] and slots[2n + 1], or `unset`.
    pub fn captures(self: *Regex, text: []const u8, m: Match, slots: []usize) void {
        @memset(slots, unset);
        if (self.perl) |p| {
            // the groups are known only for the last match: find it again
            var from: usize = m.start;
            for (0..2) |_| {
                while (self.perlFind(p, text, from)) |x| {
                    if (x.start == m.start and x.end == m.end) {
                        @memcpy(slots, self.last[0..slots.len]);
                        return;
                    }
                    from = @max(x.end, from + 1);
                    if (x.start > m.start) break;
                }
                from = 0;
            }
            slots[0] = m.start;
            slots[1] = m.end;
            return;
        }
        if (slots.len <= 2 or !self.pike().run(text, m.start, true, slots)) {
            slots[0] = m.start;
            slots[1] = m.end;
        }
    }
    fn perlFind(self: *Regex, p: *pcre.Regex, text_in: []const u8, from: usize) ?Match {
        var text = text_in;
        if (!self.opts.multiline and text.len > 0 and text[text.len - 1] == self.opts.term) text.len -= 1;
        if (from > text.len) return null;
        const g = p.exec(text, from) orelse {
            gave_up = gave_up or p.limited;
            return null;
        };
        if (self.last.len == 0) self.last = u.alloc.alloc(usize, g.len) catch @panic("oom");
        @memcpy(self.last, g);
        return .{ .start = @min(g[0], g[1]), .end = g[1] };
    }
    fn perlLine(self: *Regex, p: *pcre.Regex, text: []const u8, from: usize) ?usize {
        if (self.opts.multiline) return if (self.perlFind(p, text, from)) |m| m.start else null;
        var pos = from;
        while (pos < text.len) {
            if (p.lit.len > 0) { // only lines with the text that is part of every match
                const at = mem.find(text, pos, p.lit) orelse return null;
                if (std.mem.lastIndexOfScalar(u8, text[pos..at], self.opts.term)) |nl| pos += nl + 1;
            }
            const stop = std.mem.indexOfScalarPos(u8, text, pos, self.opts.term) orelse text.len;
            if (p.exec(text[pos..stop], 0) != null) return pos;
            gave_up = gave_up or p.limited;
            pos = stop + 1;
        }
        return null;
    }
    fn pike(self: *Regex) *Vm {
        if (self.vm == null) self.vm = Vm.init(self);
        return self.vm.?;
    }
};
pub const unset = std.math.maxInt(usize);
/// A Perl-compatible expression needed too many steps somewhere.
pub var gave_up = false;

fn compilePerl(patterns: []const []const u8, opts_in: Options) ?*Regex {
    var opts = opts_in;
    var all = u.Vec(u8).init(u.alloc);
    if (opts.whole) all.pushSlice("(?m:^)(?:");
    if (opts.word) all.pushSlice("(?<!\\w)(?:");
    var upper = false;
    for (patterns, 0..) |p, k| {
        if (k > 0) all.push('|');
        all.pushSlice("(?:");
        var i: usize = 0;
        while (i < p.len) {
            const s = decode(p, i, p.len);
            if (opts.fixed and s.sym < 128 and !std.ascii.isAlphanumeric(@intCast(s.sym))) all.push('\\');
            all.pushSlice(p[i..][0..s.len]);
            i += s.len;
            if (!opts.fixed and s.sym == '\\' and i < p.len) {
                all.push(p[i]);
                i += 1;
                continue;
            }
            var set = Ranges.init(u.alloc);
            defer set.deinit();
            set.push(.{ .lo = s.sym, .hi = s.sym });
            if (s.sym < 128) upper = upper or std.ascii.isUpper(@intCast(s.sym)) else if (s.sym <= max_char) {
                upper = upper or wctype.iswupper(@intCast(s.sym)) != 0;
            }
        }
        all.push(')');
    }
    if (opts.whole) all.pushSlice(")(?m:$)");
    if (opts.word) all.pushSlice(")(?!\\w)");
    if (opts.smart and !opts.insensitive) opts.insensitive = !upper;
    const p = pcre.compile(all.items, .{
        .insensitive = opts.insensitive,
        .multiline = true,
        .dotall = opts.dotall,
        .utf = opts.unicode,
        .unicode = opts.unicode,
        .crlf = opts.crlf,
    }) orelse {
        problem = .{ .at = pcre.problem.at, .text = pcre.problem.text };
        return null;
    };
    const re = u.alloc.create(Regex) catch @panic("oom");
    re.* = .{ .nodes = &.{}, .sets = &.{}, .names = p.names, .start = 0, .opts = opts, .looks = false, .ascii_word = false, .perl = p };
    return re;
}

/// All matches in a text, one after the other.
pub const Iterator = struct {
    re: *Regex,
    text: []const u8,
    at: usize = 0,
    last: ?usize = null,

    pub fn next(self: *Iterator) ?Match {
        while (self.at <= self.text.len) {
            const m = self.re.find(self.text, self.at) orelse break;
            if (m.end > m.start) self.at = m.end else {
                self.at = m.end + 1;
                if (self.last == m.end) continue; // an empty match right after another one
            }
            self.last = m.end;
            return m;
        }
        self.at = self.text.len + 1;
        return null;
    }
};

// ------------------------------------------------------------------ Pike VM
const Vm = struct {
    re: *Regex,
    nslots: usize,
    lists: [2]List,
    mark: []u32,
    gen: u32 = 0,
    stack: u.Vec(Todo),
    slots: []usize, // of the thread that is being added

    const List = struct { nodes: []u32, slots: []usize, len: usize = 0 };
    const Todo = struct { node: u32, slot: u32 = none, old: usize = 0 };
    const none = std.math.maxInt(u32);

    fn init(re: *Regex) *Vm {
        const n = re.nodes.len;
        const k = 2 * re.names.len;
        const vm = u.alloc.create(Vm) catch @panic("oom");
        vm.* = .{ .re = re, .nslots = k, .lists = undefined, .mark = ints(u32, n), .stack = u.Vec(Todo).init(u.alloc), .slots = ints(usize, k) };
        for (&vm.lists) |*l| l.* = .{ .nodes = ints(u32, n), .slots = ints(usize, std.math.mul(usize, n, k) catch @panic("oom")) };
        @memset(vm.mark, 0);
        return vm;
    }
    fn ints(comptime T: type, n: usize) []T {
        return u.alloc.alloc(T, n) catch @panic("oom");
    }
    fn add(self: *Vm, list: *List, start: u32, pos: usize, before: Before, next: u32) void {
        self.stack.items.len = 0;
        self.stack.push(.{ .node = start });
        while (self.stack.items.len > 0) {
            const t = self.stack.items[self.stack.items.len - 1];
            self.stack.pop();
            if (t.slot != none) {
                self.slots[t.slot] = t.old;
                continue;
            }
            if (self.mark[t.node] == self.gen) continue;
            self.mark[t.node] = self.gen;
            const node = self.re.nodes[t.node];
            switch (node.op) {
                .set, .match => {
                    @memcpy(list.slots[list.len * self.nslots ..][0..self.nslots], self.slots);
                    list.nodes[list.len] = t.node;
                    list.len += 1;
                },
                .split => {
                    self.stack.push(.{ .node = node.b });
                    self.stack.push(.{ .node = node.a });
                },
                .save => {
                    self.stack.push(.{ .node = 0, .slot = node.arg, .old = self.slots[node.arg] });
                    self.slots[node.arg] = pos;
                    self.stack.push(.{ .node = node.a });
                },
                .look => if (self.re.passes(@enumFromInt(node.arg), before, next)) self.stack.push(.{ .node = node.a }),
            }
        }
    }
    fn run(self: *Vm, text: []const u8, from: usize, anchored: bool, result: []usize) bool {
        var cur = &self.lists[0];
        var nxt = &self.lists[1];
        cur.len = 0;
        self.bump();
        var pos = from;
        var before = self.re.beforeAt(text, from);
        var matched = false;
        while (true) {
            const c: Sym = if (pos < text.len) decode(text, pos, text.len) else .{ .sym = eof_sym, .len = 1 };
            if (!matched and (!anchored or pos == from)) {
                @memset(self.slots, unset);
                self.slots[0] = pos;
                self.add(cur, self.re.start, pos, before, c.sym);
            }
            if (cur.len == 0 and (matched or anchored)) break;
            const following: u32 = if (pos + c.len < text.len) decode(text, pos + c.len, text.len).sym else eof_sym;
            const then = self.re.after(c.sym);
            nxt.len = 0;
            self.bump();
            for (cur.nodes[0..cur.len], 0..) |n, k| {
                const node = self.re.nodes[n];
                const slots = cur.slots[k * self.nslots ..][0..self.nslots];
                if (node.op == .match) {
                    matched = true;
                    const m = @min(result.len, slots.len);
                    @memcpy(result[0..m], slots[0..m]);
                    result[1] = pos;
                    break;
                }
                if (c.sym == eof_sym or !self.re.has(node.arg, c.sym)) continue;
                @memcpy(self.slots, slots);
                self.add(nxt, node.a, pos + c.len, then, following);
            }
            if (c.sym == eof_sym) break;
            std.mem.swap(*List, &cur, &nxt);
            before = then;
            pos += c.len;
        }
        return matched;
    }
    fn bump(self: *Vm) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            @memset(self.mark, 0);
            self.gen = 1;
        }
    }
};

// ------------------------------------------------------------------ literals
/// Collects the longest run of plain characters that every match contains.
const Finder = struct {
    sets: []const []const Range,
    run: u.Vec(u8),
    run_fold: bool = false,
    best: []const u8 = "",
    best_fold: bool = false,
    pure: bool = true, // nothing but one run

    fn flush(self: *Finder) void {
        if (self.run.items.len > self.best.len) {
            self.best = u.alloc.dupe(u8, self.run.items) catch @panic("oom");
            self.best_fold = self.run_fold;
        }
        self.run.items.len = 0;
        self.run_fold = false;
    }
    fn stop(self: *Finder) void {
        self.flush();
        self.pure = false;
    }
    fn visit(self: *Finder, ast: *const Ast) void {
        switch (ast.*) {
            .empty => {},
            .look, .alt => self.stop(),
            .cat => |list| for (list) |a| self.visit(a),
            .group => |g| self.visit(g.sub),
            .rep => |r| {
                self.stop();
                if (r.min > 0) self.visit(r.sub);
                self.stop();
            },
            .set => |k| {
                const s = self.sets[k];
                if (s.len == 1 and s[0].lo == s[0].hi) {
                    const c = s[0].lo;
                    // a run is either compared exactly or without regard to ASCII case
                    if (c < 0x80 and std.ascii.isAlphabetic(@intCast(c)) and self.run_fold) self.stop();
                    if (c > max_char) self.run.push(@intCast(c - raw_base)) else {
                        var b: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(@intCast(c), &b) catch return self.stop();
                        self.run.pushSlice(b[0..n]);
                    }
                } else if (s.len == 2 and s[0].lo == s[0].hi and s[1].lo == s[1].hi and s[1].lo < 0x80 and
                    s[0].lo | 0x20 == s[1].lo and std.ascii.isAlphabetic(@intCast(s[0].lo)))
                {
                    if (!self.run_fold) for (self.run.items) |c| if (std.ascii.isAlphabetic(c)) {
                        self.stop();
                        break;
                    };
                    self.run_fold = true;
                    self.run.push(@intCast(s[1].lo));
                } else self.stop();
            },
        }
    }
};

/// A few texts of which every match contains one.
fn oneOf(sets: []const []const Range, ast: *const Ast) ?[]const mem.Needle {
    switch (ast.*) {
        .group => |g| return oneOf(sets, g.sub),
        .rep => |r| return if (r.min > 0) oneOf(sets, r.sub) else null,
        .alt => |list| {
            var res = u.Vec(mem.Needle).init(u.alloc);
            for (list) |a| {
                const more = oneOf(sets, a) orelse return null;
                if (res.items.len + more.len > mem.max_needles) return null;
                res.pushSlice(more);
            }
            return if (res.items.len > 0) res.items else null;
        },
        else => {},
    }
    var f = Finder{ .sets = sets, .run = u.Vec(u8).init(u.alloc) };
    f.visit(ast);
    f.flush();
    var best: ?[]const mem.Needle = null;
    if (f.best.len > 0) {
        const one = u.alloc.alloc(mem.Needle, 1) catch @panic("oom");
        one[0] = .init(f.best, f.best_fold);
        best = one;
    }
    if (ast.* == .cat) for (ast.cat) |a| switch (a.*) {
        .group, .rep, .alt => if (oneOf(sets, a)) |x| if (best == null or shortest(x) > shortest(best.?)) {
            best = x;
        },
        else => {},
    };
    return best;
}
fn shortest(list: []const mem.Needle) usize {
    var n: usize = std.math.maxInt(usize);
    for (list) |x| n = @min(n, x.text.len);
    return n;
}

// ------------------------------------------------------------------ compile
/// One expression that matches what any of the patterns does. null: see `problem`.
pub fn compile(patterns: []const []const u8, given: Options) ?*Regex {
    if (given.pcre) return compilePerl(patterns, given);
    var opts = given;
    if (opts.smart and !opts.insensitive) {
        var look = newParser(opts);
        opts.insensitive = true;
        for (patterns) |p| {
            if (opts.fixed) {
                look.has_literal = true;
                look.pat = p;
                look.i = 0;
                while (look.more()) look.noteLiteral(look.char());
            } else _ = parse(&look, p) catch return null;
        }
        if (look.has_upper or !look.has_literal) opts.insensitive = false;
    }
    var p = newParser(opts);
    var list = u.Vec(*Ast).init(u.alloc);
    for (patterns) |pattern| list.push(parse(&p, pattern) catch return null);
    var ast = if (list.items.len == 1) list.items[0] else p.node(.{ .alt = list.items });
    if (opts.whole or opts.word) {
        const parts = u.alloc.alloc(*Ast, 3) catch @panic("oom");
        parts[0] = p.node(.{ .look = if (opts.whole) .bol else .start_half });
        parts[1] = ast;
        parts[2] = p.node(.{ .look = if (opts.whole) .eol else .end_half });
        if (!opts.unicode) p.ascii_word = true;
        ast = p.node(.{ .cat = parts });
    }

    var b = Builder{ .nodes = u.Vec(Node).init(u.alloc) };
    const end = b.emit(.{ .op = .match }) catch unreachable;
    const start = b.build(ast, end) catch {
        problem = .{ .text = "compiled regex exceeds size limit" };
        return null;
    };
    const re = u.alloc.create(Regex) catch @panic("oom");
    re.* = .{
        .nodes = b.nodes.items,
        .sets = p.sets.items,
        .names = p.names.items,
        .start = start,
        .opts = opts,
        .looks = b.looks,
        .ascii_word = p.ascii_word,
    };
    if (b.looks and !re.ascii_word) {
        var words = Ranges.init(u.alloc);
        _ = addTable(&words, "word");
        re.word_set = words.items;
    }
    var f = Finder{ .sets = p.set_ranges.items, .run = u.Vec(u8).init(u.alloc) };
    f.visit(ast);
    f.flush();
    if (std.mem.indexOfScalar(u8, f.best, opts.term) == null) {
        re.lit = f.best;
        re.lit_fold = f.best_fold;
        re.exact = f.pure and f.best.len > 0 and validPart(f.best);
    }
    if (re.lit.len < 2) if (oneOf(p.set_ranges.items, ast)) |found| if (found.len > 1 and shortest(found) > 1) {
        for (found) |n| {
            if (std.mem.indexOfScalar(u8, n.text, opts.term) != null) break;
        } else re.needles = found;
    };
    re.any = Dfa.init(re, true);
    re.one = Dfa.init(re, false);
    firstBytes(re);
    return re;
}
/// Can the bytes be searched for without looking at character boundaries?
fn validPart(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text);
}
fn newParser(opts: Options) Parser {
    var p = Parser{
        .opts = opts,
        .sets = u.Vec(Set).init(u.alloc),
        .set_ranges = u.Vec([]const Range).init(u.alloc),
        .names = u.Vec(?[]const u8).init(u.alloc),
    };
    p.names.push(null); // group 0: the match itself
    return p;
}
fn parse(p: *Parser, pattern: []const u8) Parser.Error!*Ast {
    p.pat = pattern;
    p.i = 0;
    p.nest = 0;
    p.flags = .{ .i = p.opts.insensitive, .s = p.opts.dotall, .u = p.opts.unicode };
    if (p.opts.fixed) {
        var list = u.Vec(*Ast).init(u.alloc);
        while (p.more()) {
            const at = p.i;
            list.push(try p.literal(p.char(), at));
        }
        return if (list.items.len == 0) p.node(.empty) else p.node(.{ .cat = list.items });
    }
    const ast = try p.parseAlt();
    if (p.more()) return p.fail(p.i, 1, "unopened group");
    return ast;
}

fn firstBytes(self: *Regex) void {
    // every assertion might hold
    const d = self.one;
    d.nextMark();
    var first: [256]bool = @splat(false);
    d.stack.items.len = 0;
    d.stack.push(self.start);
    while (d.stack.items.len > 0) {
        const n = d.stack.items[d.stack.items.len - 1];
        d.stack.pop();
        if (d.mark[n] == d.gen) continue;
        d.mark[n] = d.gen;
        const node = self.nodes[n];
        switch (node.op) {
            .match => return, // can be empty
            .split => {
                d.stack.push(node.a);
                d.stack.push(node.b);
            },
            .save, .look => d.stack.push(node.a),
            .set => {
                for (0..128) |c| if (self.has(node.arg, @intCast(c))) {
                    first[c] = true;
                };
                if (self.sets[node.arg].high.len > 0) @memset(first[128..], true);
            },
        }
    }
    self.first = first;
}
