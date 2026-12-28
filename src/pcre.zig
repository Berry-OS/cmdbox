// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Perl-compatible regular expressions, by backtracking: what the linear engines cannot do
// (back references, look-around, atomic groups, recursion, conditions, \K, control verbs).
// Used by rg -P, grep -P and jq.
const std = @import("std");
const u = @import("util.zig");
const mem = @import("memops.zig");
const rx = @import("rgregex.zig");
const Range = rx.Range;
const Ranges = rx.Ranges;
const Set = rx.Set;

pub const Options = struct {
    insensitive: bool = false,
    multiline: bool = false, // ^ and $ at every line
    dotall: bool = false,
    extended: bool = false,
    dollar_end: bool = false, // $ only at the very end
    utf: bool = true,
    unicode: bool = true, // \w \d \s \b beyond ASCII
    ascii_digits: bool = false,
    crlf: bool = false,
    dupnames: bool = false,
    longest: bool = false, // the longest match of all
};
pub const unset = std.math.maxInt(usize);
/// Why compile() returned null.
pub var problem: struct { at: usize = 0, text: []const u8 = "" } = .{};

const inf = std.math.maxInt(u32);
const max_code = 1 << 20;
const max_nest = 250;

// ---------------------------------------------------------------- syntax tree
const Look = enum(u32) { line_start, line_end, start, end, end_newline, word, not_word, here };
const Mode = enum { greedy, lazy, possessive };
const Ast = union(enum) {
    empty,
    char: struct { c: u32, fold: bool },
    set: u32,
    cat: []*Ast,
    alt: []*Ast,
    rep: struct { sub: *Ast, min: u32, max: u32, mode: Mode },
    group: struct { sub: *Ast, index: u32 },
    atomic: *Ast,
    around: struct { sub: *Ast, behind: bool, not: bool },
    look: Look,
    back: struct { groups: []const u32, fold: bool },
    call: struct { group: u32, at: usize },
    cond: struct { test_: Cond, yes: *Ast, no: *Ast },
    keep,
    fail,
    accept,
    verb: Verb,
};
const Verb = enum(u32) { commit, prune, skip, then };
const Cond = union(enum) { group: []const u32, recursion: ?u32, around: *Ast, define };
const Flags = packed struct { i: bool = false, m: bool = false, s: bool = false, x: bool = false, xx: bool = false, n: bool = false, swap: bool = false, j: bool = false };

const Parser = struct {
    pat: []const u8,
    i: usize = 0,
    opts: Options,
    flags: Flags,
    sets: u.Vec(Set),
    names: u.Vec(?[]const u8),
    nest: usize = 0,
    // groups may be referred to before they are defined
    total: u32 = 0,
    all_names: u.Vec(?[]const u8),
    has_calls: bool = false,

    const Error = error{Syntax};
    fn fail(_: *Parser, at: usize, text: []const u8) Error {
        problem = .{ .at = at, .text = text };
        return error.Syntax;
    }
    fn node(_: *Parser, v: Ast) *Ast {
        const n = u.alloc.create(Ast) catch @panic("oom");
        n.* = v;
        return n;
    }
    fn more(self: *const Parser) bool {
        return self.i < self.pat.len;
    }
    fn sees(self: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, self.pat[self.i..], s);
    }
    fn eat(self: *Parser, s: []const u8) bool {
        if (!self.sees(s)) return false;
        self.i += s.len;
        return true;
    }
    fn char(self: *Parser) u32 {
        if (!self.opts.utf) {
            self.i += 1;
            return self.pat[self.i - 1];
        }
        const s = rx.decode(self.pat, self.i, self.pat.len);
        self.i += s.len;
        return s.sym;
    }
    fn top(self: *const Parser) u32 {
        return if (self.opts.utf) rx.max_char else 255;
    }
    fn addSet(self: *Parser, ranges: *Ranges) u32 {
        rx.normalize(ranges);
        var s = Set{ .ascii = .{ 0, 0 }, .high = &.{} };
        var high = Ranges.init(u.alloc);
        for (ranges.items) |r| {
            var c = r.lo;
            while (c <= @min(r.hi, 127)) : (c += 1) s.ascii[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            if (r.hi >= 128) high.push(.{ .lo = @max(128, r.lo), .hi = r.hi });
        }
        s.high = high.items;
        for (self.sets.items, 0..) |have, k| if (have.ascii[0] == s.ascii[0] and have.ascii[1] == s.ascii[1] and have.high.len == s.high.len) {
            if (for (have.high, s.high) |a, b| {
                if (a.lo != b.lo or a.hi != b.hi) break false;
            } else true) return @intCast(k);
        };
        self.sets.push(s);
        return @intCast(self.sets.items.len - 1);
    }
    fn setNode(self: *Parser, ranges: *Ranges) *Ast {
        return self.node(.{ .set = self.addSet(ranges) });
    }
    fn literal(self: *Parser, c: u32) *Ast {
        if (self.flags.i) {
            var set = Ranges.init(u.alloc);
            set.push(.{ .lo = c, .hi = c });
            self.fold(&set);
            if (set.items.len > 1) return self.setNode(&set);
        }
        return self.node(.{ .char = .{ .c = c, .fold = false } });
    }
    fn fold(self: *Parser, set: *Ranges) void {
        rx.foldCase(set, self.opts.utf);
    }
    fn space(self: *Parser) Error!void {
        while (self.more()) {
            if (self.sees("(?#")) {
                self.i = (std.mem.indexOfScalarPos(u8, self.pat, self.i, ')') orelse return self.fail(self.pat.len, "missing ) after (?# comment")) + 1;
                continue;
            }
            if (!self.flags.x) return;
            const c = self.pat[self.i];
            if (c == '#') {
                self.i = std.mem.indexOfScalarPos(u8, self.pat, self.i, '\n') orelse self.pat.len;
            } else if (c == ' ' or c >= 9 and c <= 13) self.i += 1 else return;
        }
    }
    /// Count the groups and collect their names beforehand.
    fn scan(self: *Parser) void {
        var i: usize = 0;
        var in_class = false;
        const p = self.pat;
        self.all_names.push(null);
        while (i < p.len) : (i += 1) switch (p[i]) {
            '\\' => {
                if (i + 1 < p.len and p[i + 1] == 'Q') i = (std.mem.indexOfPos(u8, p, i, "\\E") orelse p.len) + 1 else i += 1;
            },
            '[' => if (!in_class) {
                in_class = true;
                if (i + 1 < p.len and p[i + 1] == '^') i += 1;
                if (i + 1 < p.len and p[i + 1] == ']') i += 1;
            },
            ']' => in_class = false,
            '#' => if (self.flags.x and !in_class) {
                i = std.mem.indexOfScalarPos(u8, p, i, '\n') orelse p.len;
            },
            '(' => if (!in_class) {
                const r = p[i + 1 ..];
                if (std.mem.startsWith(u8, r, "?#")) {
                    i = std.mem.indexOfScalarPos(u8, p, i, ')') orelse p.len;
                    continue;
                }
                if (r.len > 0 and r[0] == '*') continue;
                if (std.mem.startsWith(u8, r, "?(") and r.len > 2 and r[2] != '?' and r[2] != '*') { // the parentheses of a condition
                    i = std.mem.indexOfScalarPos(u8, p, i, ')') orelse p.len;
                    continue;
                }
                if (r.len > 0 and r[0] == '?') {
                    var k: usize = 1;
                    if (k < r.len and r[k] == 'P') k += 1;
                    if (k + 1 >= r.len or r[k] != '<' and r[k] != '\'' or r[k + 1] == '=' or r[k + 1] == '!') continue;
                    const end = std.mem.indexOfAnyPos(u8, r, k + 1, ">'") orelse continue;
                    self.all_names.push(r[k + 1 .. end]);
                } else self.all_names.push(null);
                self.total += 1;
            },
            else => {},
        };
    }
    fn alternatives(self: *Parser) Error!*Ast {
        self.nest += 1;
        defer self.nest -= 1;
        if (self.nest > max_nest) return self.fail(self.i, "parentheses are too deeply nested");
        const saved = self.flags;
        defer self.flags = saved;
        var list = u.Vec(*Ast).init(u.alloc);
        while (true) {
            list.push(try self.sequence());
            if (!self.eat("|")) break;
        }
        return if (list.items.len == 1) list.items[0] else self.node(.{ .alt = list.items });
    }
    fn sequence(self: *Parser) Error!*Ast {
        var list = u.Vec(*Ast).init(u.alloc);
        while (true) {
            try self.space();
            if (!self.more() or self.pat[self.i] == '|' or self.pat[self.i] == ')') break;
            if (self.eat("\\Q")) {
                const end = std.mem.indexOfPos(u8, self.pat, self.i, "\\E") orelse self.pat.len;
                while (self.i < end) {
                    const one = self.literal(self.char());
                    list.push(if (self.i < end) one else blk: {
                        self.i = @min(self.pat.len, end + 2);
                        break :blk try self.repeat(one);
                    });
                }
                if (self.i == end) self.i = @min(self.pat.len, end + 2);
                continue;
            }
            if (self.eat("\\E")) continue;
            const a = try self.atom() orelse continue; // only options
            list.push(try self.repeat(a));
        }
        return if (list.items.len == 0) self.node(.empty) else if (list.items.len == 1) list.items[0] else self.node(.{ .cat = list.items });
    }
    fn braces(self: *Parser) Error!?[2]u32 {
        const p = self.pat;
        var i = self.i + 1;
        var v = [2]?u32{ null, null };
        var comma = false;
        for (0..2) |k| {
            while (i < p.len and p[i] == ' ') i += 1;
            const from = i;
            while (i < p.len and std.ascii.isDigit(p[i])) i += 1;
            if (i > from) {
                const n = std.fmt.parseInt(u32, p[from..i], 10) catch 99999;
                if (n > 65535) return self.fail(i, "number too big in {} quantifier");
                v[k] = n;
            }
            while (i < p.len and p[i] == ' ') i += 1;
            if (k == 0) {
                if (i < p.len and p[i] == ',') {
                    comma = true;
                    i += 1;
                } else break;
            }
        }
        if (i >= p.len or p[i] != '}' or v[0] == null and v[1] == null) return null;
        self.i = i + 1;
        const min = v[0] orelse 0;
        const max = if (!comma) min else v[1] orelse inf;
        if (min > max) return self.fail(self.i - 1, "numbers out of order in {} quantifier");
        return .{ min, max };
    }
    fn repeat(self: *Parser, first: *Ast) Error!*Ast {
        var a = first;
        while (true) {
            try self.space();
            if (!self.more()) return a;
            var r: [2]u32 = undefined;
            switch (self.pat[self.i]) {
                '*', '+', '?' => |c| {
                    r = .{ @intFromBool(c == '+'), if (c == '?') 1 else inf };
                    self.i += 1;
                },
                '{' => r = try self.braces() orelse return a,
                else => return a,
            }
            const mode: Mode = if (self.eat("+")) .possessive else if (self.eat("?") != self.flags.swap) .lazy else .greedy;
            switch (a.*) {
                .look, .keep, .verb => if (a.* != .look) return self.fail(self.i, "quantifier does not follow a repeatable item"),
                else => {},
            }
            a = self.node(.{ .rep = .{ .sub = a, .min = r[0], .max = r[1], .mode = mode } });
            const at = self.i;
            if (self.more() and (std.mem.indexOfScalar(u8, "*+?", self.pat[at]) != null or self.pat[at] == '{' and try self.braces() != null)) return self.fail(if (self.i > at) self.i else at + 1, "quantifier does not follow a repeatable item");
        }
    }
    fn any(self: *Parser) *Ast {
        var set = Ranges.init(u.alloc);
        if (self.flags.s) set.push(.{ .lo = 0, .hi = self.top() }) else {
            set.push(.{ .lo = 0, .hi = 9 });
            if (self.opts.crlf) {
                set.push(.{ .lo = 11, .hi = 12 });
                set.push(.{ .lo = 14, .hi = self.top() });
            } else set.push(.{ .lo = 11, .hi = self.top() });
        }
        return self.setNode(&set);
    }
    fn atom(self: *Parser) Error!?*Ast {
        const at = self.i;
        const c = self.char();
        switch (c) {
            '.' => return self.any(),
            '^' => return self.node(.{ .look = if (self.flags.m) .line_start else .start }),
            '$' => return self.node(.{ .look = if (self.flags.m) .line_end else if (self.opts.dollar_end) .end else .end_newline }),
            '[' => return try self.class(at),
            '(' => return try self.group(),
            '\\' => return try self.escape(),
            '*', '+', '?' => return self.fail(self.i, "quantifier does not follow a repeatable item"),
            '{' => {
                self.i = at;
                if (try self.braces() != null) return self.fail(self.i, "quantifier does not follow a repeatable item");
                self.i = at + 1;
                return self.literal(c);
            },
            else => return self.literal(c),
        }
    }
    fn name(self: *Parser, end: u8) Error![]const u8 {
        const from = self.i;
        while (self.more() and (std.ascii.isAlphanumeric(self.pat[self.i]) or self.pat[self.i] == '_' or self.pat[self.i] >= 128)) self.i += 1;
        if (self.i == from) return self.fail(self.i, "subpattern name expected");
        if (std.ascii.isDigit(self.pat[from])) return self.fail(from, "subpattern name must start with a non-digit");
        if (!self.more() or self.pat[self.i] != end) return self.fail(self.i, "syntax error in subpattern name (missing terminator?)");
        self.i += 1;
        return self.pat[from .. self.i - 1];
    }
    fn numbered(self: *Parser) Error!?i32 {
        var i = self.i;
        if (i < self.pat.len and (self.pat[i] == '+' or self.pat[i] == '-')) i += 1;
        const from = i;
        while (i < self.pat.len and std.ascii.isDigit(self.pat[i])) i += 1;
        if (i == from) return null;
        const v = std.fmt.parseInt(i32, self.pat[self.i..i], 10) catch return self.fail(i, "number is too big");
        const relative = !std.ascii.isDigit(self.pat[self.i]);
        self.i = i;
        if (!relative) return v;
        const here: i32 = @intCast(self.names.items.len);
        if (v == 0) return self.fail(i, "a relative value of zero is not allowed");
        return if (v < 0) here + v else here + v - 1;
    }
    fn known(self: *Parser, n: i32) Error!u32 {
        if (n < 0 or n > self.total) return self.fail(self.i, "reference to non-existent subpattern");
        return @intCast(n);
    }
    fn byName(self: *Parser, want: []const u8) Error![]const u32 {
        var list = u.Vec(u32).init(u.alloc);
        for (self.all_names.items, 0..) |n, k| if (n) |x| if (u.same(x, want)) list.push(@intCast(k));
        if (list.items.len == 0) return self.fail(self.i, "reference to non-existent subpattern");
        return list.items;
    }
    fn oneOf(self: *Parser, n: u32) []const u32 {
        _ = self;
        const l = u.alloc.alloc(u32, 1) catch @panic("oom");
        l[0] = n;
        return l;
    }
    fn close(self: *Parser) Error!void {
        if (!self.eat(")")) return self.fail(self.i, "missing closing parenthesis");
    }
    fn capture(self: *Parser, label: ?[]const u8) Error!*Ast {
        if (label) |l| if (!self.flags.j) for (self.names.items) |n| if (n) |x| if (u.same(x, l)) return self.fail(self.i - 1, "two named subpatterns have the same name (PCRE2_DUPNAMES not set)");
        const index: u32 = @intCast(self.names.items.len);
        self.names.push(label);
        const sub = try self.alternatives();
        try self.close();
        return self.node(.{ .group = .{ .sub = sub, .index = index } });
    }
    fn around(self: *Parser, behind: bool, not: bool) Error!*Ast {
        const at = self.i;
        const sub = try self.alternatives();
        try self.close();
        if (behind and width(sub).max == inf) return self.fail(at - 4 + 0, "length of lookbehind assertion is not limited");
        return self.node(.{ .around = .{ .sub = sub, .behind = behind, .not = not } });
    }
    fn callNode(self: *Parser, group_: u32) *Ast {
        self.has_calls = true;
        return self.node(.{ .call = .{ .group = group_, .at = self.i } });
    }
    fn group(self: *Parser) Error!?*Ast {
        if (self.sees("*")) return self.verb();
        if (!self.eat("?")) {
            if (self.flags.n) {
                const sub = try self.alternatives();
                try self.close();
                return sub;
            }
            return try self.capture(null);
        }
        if (!self.more()) return self.fail(self.i, "unrecognized character after (? or (?-");
        if (self.eat(":")) {
            const sub = try self.alternatives();
            try self.close();
            // a group of its own, so that a quantifier takes all of it
            return self.node(.{ .cat = blk: {
                const l = u.alloc.alloc(*Ast, 1) catch @panic("oom");
                l[0] = sub;
                break :blk l;
            } });
        }
        if (self.eat("|")) { // every alternative numbers its groups from the same start
            const first = self.names.items.len;
            var most = first;
            var list = u.Vec(*Ast).init(u.alloc);
            const saved = self.flags;
            var names = u.Vec(?[]const u8).init(u.alloc);
            names.pushSlice(self.names.items);
            while (true) {
                self.names.items.len = first;
                list.push(try self.sequence());
                if (self.names.items.len > most) {
                    names.pushSlice(self.names.items[most..]);
                    most = self.names.items.len;
                }
                if (!self.eat("|")) break;
            }
            self.flags = saved;
            self.names = names;
            try self.close();
            return self.node(.{ .alt = list.items });
        }
        if (self.eat(">")) {
            const sub = try self.alternatives();
            try self.close();
            return self.node(.{ .atomic = sub });
        }
        if (self.eat("=")) return try self.around(false, false);
        if (self.eat("!")) return try self.around(false, true);
        if (self.eat("<=")) return try self.around(true, false);
        if (self.eat("<!")) return try self.around(true, true);
        if (self.eat("<") or self.eat("P<")) return try self.capture(try self.name('>'));
        if (self.eat("'")) return try self.capture(try self.name('\''));
        if (self.eat("P=")) return self.node(.{ .back = .{ .groups = try self.byName(try self.name(')')), .fold = self.flags.i } });
        if (self.eat("P>") or self.eat("&")) {
            const n = try self.name(')');
            return self.callNode((try self.byName(n))[0]);
        }
        if (self.eat("R")) {
            try self.close();
            return self.callNode(0);
        }
        if (self.eat("(")) return try self.condition();
        const ch = self.pat[self.i];
        if (std.ascii.isDigit(ch) or (ch == '+' or ch == '-') and self.i + 1 < self.pat.len and std.ascii.isDigit(self.pat[self.i + 1])) {
            const n = try self.known((try self.numbered()).?);
            try self.close();
            return self.callNode(n);
        }
        // options
        var f = self.flags;
        var on = true;
        if (self.eat("^")) f = .{};
        while (true) {
            if (!self.more()) return self.fail(self.i, "missing closing parenthesis");
            const o = self.pat[self.i];
            self.i += 1;
            switch (o) {
                '-' => on = false,
                'i' => f.i = on,
                'm' => f.m = on,
                's' => f.s = on,
                'n' => f.n = on,
                'x' => {
                    f.x = on;
                    if (on and f.x and self.sees("x")) f.xx = true;
                    if (!on) f.xx = false;
                },
                'U' => f.swap = on,
                'J' => f.j = on,
                'a', 'r' => {},
                ')' => {
                    self.flags = f;
                    return null;
                },
                ':' => {
                    const saved = self.flags;
                    self.flags = f;
                    const sub = try self.alternatives();
                    self.flags = saved;
                    try self.close();
                    const l = u.alloc.alloc(*Ast, 1) catch @panic("oom");
                    l[0] = sub;
                    return self.node(.{ .cat = l });
                },
                else => return self.fail(self.i - 1, "unrecognized character after (? or (?-"),
            }
        }
    }
    fn condition(self: *Parser) Error!*Ast {
        var t: Cond = undefined;
        if (self.sees("?")) {
            self.i -= 1;
            const at = self.i;
            self.i += 1;
            const a = try self.group() orelse return self.fail(at, "assertion expected after (?( or (?(?C)");
            if (a.* != .around) return self.fail(at + 2, "assertion expected after (?( or (?(?C)");
            t = .{ .around = a };
        } else if (self.eat("DEFINE)")) t = .define else if (self.eat("R)")) t = .{ .recursion = null } else if (self.eat("R&")) {
            t = .{ .recursion = (try self.byName(try self.name(')')))[0] };
        } else if (self.sees("R") and self.i + 1 < self.pat.len and std.ascii.isDigit(self.pat[self.i + 1])) {
            self.i += 1;
            t = .{ .recursion = try self.known((try self.numbered()).?) };
            try self.close();
        } else if (self.eat("<")) {
            t = .{ .group = try self.byName(try self.name('>')) };
            try self.close();
        } else if (self.eat("'")) {
            t = .{ .group = try self.byName(try self.name('\'')) };
            try self.close();
        } else if (try self.numbered()) |n| {
            t = .{ .group = self.oneOf(try self.known(n)) };
            try self.close();
        } else t = .{ .group = try self.byName(try self.name(')')) };
        const at = self.i;
        const sub = try self.alternatives();
        try self.close();
        var yes = sub;
        var no = self.node(.empty);
        if (sub.* == .alt) {
            if (sub.alt.len > 2) return self.fail(at, "conditional subpattern contains more than two branches");
            yes = sub.alt[0];
            no = sub.alt[1];
        }
        if (t == .define) {
            if (sub.* == .alt) return self.fail(at, "DEFINE subpattern contains more than one branch");
        }
        return self.node(.{ .cond = .{ .test_ = t, .yes = yes, .no = no } });
    }
    fn verb(self: *Parser) Error!*Ast {
        const end = std.mem.indexOfScalarPos(u8, self.pat, self.i, ')') orelse return self.fail(self.pat.len, "missing closing parenthesis");
        const all = self.pat[self.i + 1 .. end];
        const colon = std.mem.indexOfScalar(u8, all, ':');
        const v = all[0 .. colon orelse all.len];
        if (colon != null) {
            const kinds = [_]struct { []const u8, []const u8, bool, bool }{
                .{ "pla", "positive_lookahead", false, false }, .{ "nla", "negative_lookahead", false, true },
                .{ "plb", "positive_lookbehind", true, false }, .{ "nlb", "negative_lookbehind", true, true },
            };
            for (kinds) |k| if (u.same(v, k[0]) or u.same(v, k[1])) {
                self.i += v.len + 2;
                return self.around(k[2], k[3]);
            };
            if (u.same(v, "atomic")) {
                self.i += v.len + 2;
                const sub = try self.alternatives();
                try self.close();
                return self.node(.{ .atomic = sub });
            }
        }
        self.i = end + 1;
        if (u.same(v, "FAIL") or u.same(v, "F")) return self.node(.fail);
        if (u.same(v, "ACCEPT")) return self.node(.accept);
        if (u.same(v, "COMMIT")) return self.node(.{ .verb = .commit });
        if (u.same(v, "PRUNE")) return self.node(.{ .verb = .prune });
        if (u.same(v, "SKIP") and colon == null) return self.node(.{ .verb = .skip });
        if (u.same(v, "THEN")) return self.node(.{ .verb = .then });
        if (u.same(v, "MARK") or v.len == 0) return self.node(.empty);
        return self.fail(end, "(*VERB) not recognized or malformed");
    }
    /// \d \w \s \h \v \N \p{..} and their opposites: added to `set`. False: something else.
    fn classEscape(self: *Parser, c: u32, set: *Ranges) Error!bool {
        var one = Ranges.init(u.alloc);
        const uni = self.opts.unicode and self.opts.utf;
        switch (c) {
            'd', 'D' => if (uni and !self.opts.ascii_digits) {
                _ = rx.addTable(&one, "digit");
            } else one.push(.{ .lo = '0', .hi = '9' }),
            'w', 'W' => _ = if (uni) rx.addTable(&one, "word") else rx.asciiClass(&one, "word"),
            's', 'S' => if (uni) {
                _ = rx.addTable(&one, "space");
            } else {
                one.push(.{ .lo = 9, .hi = 13 });
                one.push(.{ .lo = ' ', .hi = ' ' });
            },
            'h', 'H' => {
                for ([_]u32{ 9, 32, 160 }) |x| one.push(.{ .lo = x, .hi = x });
                if (self.opts.utf) {
                    for ([_]u32{ 0x1680, 0x180e, 0x202f, 0x205f, 0x3000 }) |x| one.push(.{ .lo = x, .hi = x });
                    one.push(.{ .lo = 0x2000, .hi = 0x200a });
                }
            },
            'v', 'V' => {
                one.push(.{ .lo = 10, .hi = 13 });
                one.push(.{ .lo = 0x85, .hi = 0x85 });
                if (self.opts.utf) one.push(.{ .lo = 0x2028, .hi = 0x2029 });
            },
            'N' => {
                if (self.sees("{")) return self.fail(self.i, "PCRE2 does not support \\F, \\L, \\l, \\N{name}, \\U, or \\u");
                one.push(.{ .lo = 0, .hi = 9 });
                one.push(.{ .lo = 11, .hi = self.top() });
            },
            'p', 'P' => {
                var not = c == 'P';
                var what: []const u8 = undefined;
                if (self.eat("{")) {
                    const end = std.mem.indexOfScalarPos(u8, self.pat, self.i, '}') orelse return self.fail(self.i, "malformed \\P or \\p sequence");
                    what = std.mem.trim(u8, self.pat[self.i..end], " ");
                    self.i = end + 1;
                    if (what.len > 0 and what[0] == '^') {
                        not = !not;
                        what = what[1..];
                    }
                } else {
                    if (!self.more()) return self.fail(self.i, "malformed \\P or \\p sequence");
                    what = self.pat[self.i..][0..1];
                    self.i += 1;
                }
                if (u.same(what, "L&") or u.same(what, "Lc")) {
                    for ([_][]const u8{ "lu", "ll", "lt" }) |t| _ = rx.addTable(&one, t);
                } else if (u.same(what, "Xan") or u.same(what, "Xwd")) {
                    _ = rx.addTable(&one, "l");
                    _ = rx.addTable(&one, "n");
                    if (what[1] == 'w') one.push(.{ .lo = '_', .hi = '_' });
                } else if (u.same(what, "Xsp") or u.same(what, "Xps")) _ = rx.addTable(&one, "space") else if (!rx.property(&one, what)) return self.fail(self.i, "unknown property after \\P or \\p");
                if (self.flags.i and what.len == 2 and (what[0] == 'L' or what[0] == 'l') and (what[1] == 'u' or what[1] == 'l' or what[1] == 't')) {
                    for ([_][]const u8{ "lu", "ll", "lt" }) |t| _ = rx.addTable(&one, t);
                }
                if (not) rx.negate(&one, self.top());
                set.pushSlice(one.items);
                return true;
            },
            else => return false,
        }
        if (c < 'a' and c != 'N') rx.negate(&one, self.top());
        set.pushSlice(one.items);
        return true;
    }
    /// The character behind a backslash, or null if it is not one.
    fn charEscape(self: *Parser, c: u32, in_class: bool) Error!?u32 {
        const p = self.pat;
        switch (c) {
            'a' => return 7,
            'e' => return 27,
            'f' => return 12,
            'n' => return 10,
            'r' => return 13,
            't' => return 9,
            'c' => {
                if (!self.more()) return self.fail(self.i, "\\c at end of pattern");
                const x = p[self.i];
                self.i += 1;
                if (x < 32 or x > 126) return self.fail(self.i, "\\c must be followed by a printable ASCII character");
                return std.ascii.toUpper(x) ^ 64;
            },
            'x', 'o' => {
                const base: u8 = if (c == 'x') 16 else 8;
                if (self.eat("{")) {
                    const end = std.mem.indexOfScalarPos(u8, p, self.i, '}') orelse return self.fail(self.i, "missing terminating } or other error in \\x{} or \\o{}");
                    const v = std.fmt.parseInt(u32, std.mem.trim(u8, p[self.i..end], " "), base) catch return self.fail(self.i, "non-hex character in \\x{} (closing brace missing?)");
                    self.i = end + 1;
                    if (v > self.top()) return self.fail(end, "character code point value in \\x{} or \\o{} is too large");
                    return v;
                }
                if (c == 'o') return self.fail(self.i, "missing opening brace after \\o");
                var v: u32 = 0;
                for (0..2) |_| {
                    const d = std.fmt.charToDigit(if (self.more()) p[self.i] else 0, 16) catch break;
                    v = v * 16 + d;
                    self.i += 1;
                }
                return v;
            },
            '0'...'9' => {
                // \0oo; \1-\9 refer to groups, others only if there are so many
                if (c != '0' and !in_class) {
                    const from = self.i - 1;
                    var end = self.i;
                    while (end < p.len and std.ascii.isDigit(p[end])) end += 1;
                    const n = std.fmt.parseInt(u32, p[from..end], 10) catch 99999;
                    if (n < 10 or n <= self.total or c >= '8') return null;
                }
                var v: u32 = if (c < '8') c - '0' else return if (in_class) c else null;
                var k: usize = 1;
                while (k < 3 and self.more() and p[self.i] >= '0' and p[self.i] <= '7') : (k += 1) {
                    v = v * 8 + p[self.i] - '0';
                    self.i += 1;
                }
                return v;
            },
            else => {
                if (c < 128 and std.ascii.isAlphanumeric(@intCast(c))) return null;
                return c;
            },
        }
    }
    fn reference(self: *Parser, n: i32) Error!*Ast {
        return self.node(.{ .back = .{ .groups = self.oneOf(try self.known(n)), .fold = self.flags.i } });
    }
    fn escape(self: *Parser) Error!*Ast {
        if (!self.more()) return self.fail(self.i, "\\ at end of pattern");
        const c = self.char();
        switch (c) {
            'b' => return self.node(.{ .look = .word }),
            'B' => return self.node(.{ .look = .not_word }),
            'A' => return self.node(.{ .look = .start }),
            'z' => return self.node(.{ .look = .end }),
            'Z' => return self.node(.{ .look = .end_newline }),
            'G' => return self.node(.{ .look = .here }),
            'K' => return self.node(.keep),
            'R' => {
                var nl = Ranges.init(u.alloc);
                _ = try self.classEscape('v', &nl);
                var crlf = u.alloc.alloc(*Ast, 2) catch @panic("oom");
                crlf[0] = self.node(.{ .char = .{ .c = 13, .fold = false } });
                crlf[1] = self.node(.{ .char = .{ .c = 10, .fold = false } });
                var alt = u.alloc.alloc(*Ast, 2) catch @panic("oom");
                alt[0] = self.node(.{ .cat = crlf });
                alt[1] = self.setNode(&nl);
                return self.node(.{ .atomic = self.node(.{ .alt = alt }) });
            },
            'X' => { // a character with its marks
                var base = Ranges.init(u.alloc);
                base.push(.{ .lo = 0, .hi = self.top() });
                var marks = Ranges.init(u.alloc);
                _ = rx.addTable(&marks, "m");
                marks.push(.{ .lo = 0x200d, .hi = 0x200d });
                marks.push(.{ .lo = 0x1f3fb, .hi = 0x1f3ff });
                var l = u.alloc.alloc(*Ast, 2) catch @panic("oom");
                l[0] = self.setNode(&base);
                l[1] = self.node(.{ .rep = .{ .sub = self.setNode(&marks), .min = 0, .max = inf, .mode = .possessive } });
                return self.node(.{ .cat = l });
            },
            'k' => {
                const end: u8 = if (self.eat("<")) '>' else if (self.eat("'")) '\'' else if (self.eat("{")) '}' else return self.fail(self.i, "\\k is not followed by a braced, angle-bracketed, or quoted name");
                return self.node(.{ .back = .{ .groups = try self.byName(try self.name(end)), .fold = self.flags.i } });
            },
            'g' => {
                if (self.sees("<") or self.sees("'")) { // a call
                    const end: u8 = if (self.pat[self.i] == '<') '>' else '\'';
                    self.i += 1;
                    if (try self.numbered()) |n| {
                        const k = try self.known(n);
                        if (!self.more() or self.pat[self.i] != end) return self.fail(self.i, "\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number");
                        self.i += 1;
                        return self.callNode(k);
                    }
                    return self.callNode((try self.byName(try self.name(end)))[0]);
                }
                const braced = self.eat("{");
                if (try self.numbered()) |n| {
                    if (braced and !self.eat("}")) return self.fail(self.i, "\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number");
                    return self.reference(n);
                }
                if (!braced) return self.fail(self.i, "\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number");
                return self.node(.{ .back = .{ .groups = try self.byName(try self.name('}')), .fold = self.flags.i } });
            },
            else => {},
        }
        var set = Ranges.init(u.alloc);
        if (try self.classEscape(c, &set)) return self.setNode(&set);
        if (try self.charEscape(c, false)) |x| return self.literal(x);
        if (c >= '1' and c <= '9') {
            self.i -= 1;
            return self.reference((try self.numbered()).?);
        }
        return self.fail(self.i, "unrecognized character follows \\");
    }
    fn class(self: *Parser, start: usize) Error!*Ast {
        const p = self.pat;
        _ = start;
        const not = self.eat("^");
        var set = Ranges.init(u.alloc);
        var first = true;
        while (true) : (first = false) {
            if (!self.more()) return self.fail(self.i, "missing terminating ] for character class");
            if (!first and self.eat("]")) break;
            if (self.eat("\\E")) continue;
            if (self.eat("\\Q")) {
                while (self.more() and !self.eat("\\E")) {
                    const x = self.char();
                    set.push(.{ .lo = x, .hi = x });
                }
                continue;
            }
            if (self.flags.xx and (p[self.i] == ' ' or p[self.i] == '\t')) {
                self.i += 1;
                continue;
            }
            if (self.sees("[:") or self.sees("[.") or self.sees("[=")) {
                const mark = p[self.i + 1];
                const end = std.mem.indexOfPos(u8, p, self.i + 2, &.{ mark, ']' });
                const inner = if (end) |e| p[self.i + 2 .. e] else "";
                const plain = for (inner) |x| {
                    if (!std.ascii.isAlphabetic(x) and x != '^') break false;
                } else inner.len > 0;
                if (plain) {
                    if (mark != ':') return self.fail(self.i, "POSIX collating elements are not supported");
                    try self.posix(&set, inner);
                    self.i = end.? + 2;
                    continue;
                }
            }
            const lo = try self.member(&set) orelse {
                // a class cannot begin a range
                if (self.sees("-") and self.i + 1 < p.len and p[self.i + 1] != ']') {
                    self.i += 1;
                    set.push(.{ .lo = '-', .hi = '-' });
                }
                continue;
            };
            if (self.sees("-") and self.i + 1 < p.len and p[self.i + 1] != ']') {
                self.i += 1;
                const at = self.i;
                const hi = try self.member(&set) orelse {
                    set.push(.{ .lo = lo, .hi = lo });
                    set.push(.{ .lo = '-', .hi = '-' });
                    continue;
                };
                if (hi < lo) return self.fail(at, "range out of order in character class");
                set.push(.{ .lo = lo, .hi = hi });
            } else set.push(.{ .lo = lo, .hi = lo });
        }
        if (self.flags.i) self.fold(&set);
        if (not) rx.negate(&set, self.top());
        return self.setNode(&set);
    }
    /// One character of a class; null if it was a set, which has been added.
    fn member(self: *Parser, set: *Ranges) Error!?u32 {
        const c = self.char();
        if (c != '\\') return c;
        if (!self.more()) return self.fail(self.i, "\\ at end of pattern");
        const e = self.char();
        if (e == 'b') return 8;
        if (e == 'N' or e == 'B' or e == 'R' or e == 'X') return self.fail(self.i, "escape sequence is invalid in character class");
        if (try self.classEscape(e, set)) return null;
        return try self.charEscape(e, true) orelse self.fail(self.i, "unrecognized character follows \\");
    }
    fn posix(self: *Parser, set: *Ranges, inner: []const u8) Error!void {
        const not = inner[0] == '^';
        const what = if (not) inner[1..] else inner;
        var one = Ranges.init(u.alloc);
        const uni = self.opts.unicode and self.opts.utf;
        const pairs = [_][2][]const u8{ .{ "alpha", "alphabetic" }, .{ "lower", "lowercase" }, .{ "upper", "uppercase" }, .{ "space", "space" }, .{ "word", "word" } };
        var found = false;
        if (uni) {
            for (pairs) |x| if (u.same(what, x[0])) {
                found = rx.addTable(&one, x[1]);
            };
            if (u.same(what, "alnum")) {
                _ = rx.addTable(&one, "alphabetic");
                found = rx.addTable(&one, "digit");
            }
            if (u.same(what, "digit") and !self.opts.ascii_digits) found = rx.addTable(&one, "digit");
        }
        if (!found and !rx.asciiClass(&one, what)) return self.fail(self.i, "unknown POSIX class name");
        if (self.flags.i and (u.same(what, "lower") or u.same(what, "upper"))) self.fold(&one);
        if (not) rx.negate(&one, self.top());
        set.pushSlice(one.items);
    }
};

const Width = struct { min: u32, max: u32 };
fn width(a: *const Ast) Width {
    switch (a.*) {
        .char, .set => return .{ .min = 1, .max = 1 },
        .cat => |l| {
            var w = Width{ .min = 0, .max = 0 };
            for (l) |x| {
                const y = width(x);
                w.min +|= y.min;
                w.max +|= y.max;
            }
            return w;
        },
        .alt => |l| {
            var w = Width{ .min = inf, .max = 0 };
            for (l) |x| {
                const y = width(x);
                w.min = @min(w.min, y.min);
                w.max = @max(w.max, y.max);
            }
            return w;
        },
        .rep => |r| {
            const w = width(r.sub);
            return .{ .min = w.min *| r.min, .max = if (w.max == 0) 0 else w.max *| r.max };
        },
        .group => |g| return width(g.sub),
        .atomic => |s| return width(s),
        .back, .call => return .{ .min = 0, .max = inf },
        .cond => |c| {
            const x = width(c.yes);
            const y = width(c.no);
            return if (c.test_ == .define) .{ .min = 0, .max = 0 } else .{ .min = @min(x.min, y.min), .max = @max(x.max, y.max) };
        },
        else => return .{ .min = 0, .max = 0 },
    }
}

// ---------------------------------------------------------------- program
const Op = enum(u8) {
    char, // a: character
    set, // a: set
    split, // first a, then b
    jump, // a
    save, // a: slot
    look, // a: Look
    around, // a: end; b: min length of a look-behind, c: max; flags: 1 behind, 2 not
    atomic, // a: end
    stop, // the end of a nested part
    run, // a: set or character, b: min, c: max; flags: Mode, 4 character
    mark, // a: slot: remember where an iteration begins
    loop, // a: slot, b: back to
    back, // a: index into refs
    call, // a: group
    ret, // a: group
    cond_group, // a: index into refs, b: else
    cond_rec, // a: group + 1 or 0, b: else
    keep,
    fail,
    accept,
    verb,
    match,
};
const Inst = struct { op: Op, flags: u8 = 0, a: u32 = 0, b: u32 = 0, c: u32 = 0 };
const Builder = struct {
    code: u.Vec(Inst),
    refs: u.Vec([]const u32),
    slots: u32, // captures, then where loops began
    entry: []u32,
    calls: bool,

    const Error = error{TooBig};
    fn emit(self: *Builder, i: Inst) Error!u32 {
        if (self.code.items.len >= max_code) return error.TooBig;
        self.code.push(i);
        return @intCast(self.code.items.len - 1);
    }
    fn here(self: *const Builder) u32 {
        return @intCast(self.code.items.len);
    }
    fn build(self: *Builder, a: *const Ast) Error!void {
        switch (a.*) {
            .empty => {},
            .char => |c| _ = try self.emit(.{ .op = .char, .a = c.c }),
            .set => |s| _ = try self.emit(.{ .op = .set, .a = s }),
            .cat => |l| for (l) |x| try self.build(x),
            .alt => |l| {
                var ends = u.Vec(u32).init(u.alloc);
                defer ends.deinit();
                for (l, 0..) |x, k| {
                    if (k + 1 == l.len) {
                        try self.build(x);
                        break;
                    }
                    const s = try self.emit(.{ .op = .split, .flags = 1 });
                    self.code.items[s].a = self.here();
                    try self.build(x);
                    ends.push(try self.emit(.{ .op = .jump }));
                    self.code.items[s].b = self.here();
                }
                for (ends.items) |e| self.code.items[e].a = self.here();
            },
            .rep => |r| {
                if (r.max == 0 and !self.calls) return;
                const one: ?Inst = switch (r.sub.*) {
                    .char => |c| .{ .op = .run, .flags = 4, .a = c.c },
                    .set => |s| .{ .op = .run, .a = s },
                    else => null,
                };
                if (one) |x| {
                    var i = x;
                    i.flags |= @intFromEnum(r.mode);
                    i.b = r.min;
                    i.c = r.max;
                    _ = try self.emit(i);
                    return;
                }
                if (r.mode == .possessive) {
                    const s = try self.emit(.{ .op = .atomic });
                    var g = Ast{ .rep = .{ .sub = r.sub, .min = r.min, .max = r.max, .mode = .greedy } };
                    try self.build(&g);
                    _ = try self.emit(.{ .op = .stop });
                    self.code.items[s].a = self.here();
                    return;
                }
                if (r.max == 0) { // only there to be called
                    const j = try self.emit(.{ .op = .jump });
                    try self.build(r.sub);
                    self.code.items[j].a = self.here();
                    return;
                }
                const greedy = r.mode == .greedy;
                const can_be_empty = width(r.sub).min == 0;
                for (0..r.min) |_| try self.build(r.sub);
                if (r.max == inf) {
                    // L: split(body, out); body; back to L
                    const s = try self.emit(.{ .op = .split });
                    const body = self.here();
                    var slot: u32 = 0;
                    if (can_be_empty) {
                        slot = self.slots;
                        self.slots += 1;
                        _ = try self.emit(.{ .op = .mark, .a = slot });
                    }
                    try self.build(r.sub);
                    _ = try self.emit(if (can_be_empty) .{ .op = .loop, .a = slot, .b = s } else .{ .op = .jump, .a = s });
                    const out = self.here();
                    self.code.items[s].a = if (greedy) body else out;
                    self.code.items[s].b = if (greedy) out else body;
                } else {
                    var outs = u.Vec(u32).init(u.alloc);
                    defer outs.deinit();
                    for (r.min..r.max) |_| {
                        outs.push(try self.emit(.{ .op = .split }));
                        try self.build(r.sub);
                    }
                    for (outs.items) |s| {
                        self.code.items[s].a = if (greedy) s + 1 else self.here();
                        self.code.items[s].b = if (greedy) self.here() else s + 1;
                    }
                }
            },
            .group => |g| {
                if (self.entry[g.index] == inf) self.entry[g.index] = self.here();
                _ = try self.emit(.{ .op = .save, .a = 2 * g.index });
                try self.build(g.sub);
                _ = try self.emit(.{ .op = .save, .a = 2 * g.index + 1 });
                if (self.calls) _ = try self.emit(.{ .op = .ret, .a = g.index });
            },
            .atomic => |sub| {
                const s = try self.emit(.{ .op = .atomic });
                try self.build(sub);
                _ = try self.emit(.{ .op = .stop });
                self.code.items[s].a = self.here();
            },
            .around => |x| {
                const w = width(x.sub);
                const s = try self.emit(.{ .op = .around, .flags = @as(u8, @intFromBool(x.behind)) | @as(u8, @intFromBool(x.not)) << 1, .b = w.min, .c = w.max });
                try self.build(x.sub);
                _ = try self.emit(.{ .op = .stop });
                self.code.items[s].a = self.here();
            },
            .look => |l| _ = try self.emit(.{ .op = .look, .a = @intFromEnum(l) }),
            .back => |b| {
                self.refs.push(b.groups);
                _ = try self.emit(.{ .op = .back, .a = @intCast(self.refs.items.len - 1), .flags = @intFromBool(b.fold) });
            },
            .call => |c| _ = try self.emit(.{ .op = .call, .a = c.group }),
            .cond => |c| {
                var s: u32 = undefined;
                switch (c.test_) {
                    .group => |l| {
                        self.refs.push(l);
                        s = try self.emit(.{ .op = .cond_group, .a = @intCast(self.refs.items.len - 1) });
                    },
                    .recursion => |n| s = try self.emit(.{ .op = .cond_rec, .a = if (n) |x| x + 1 else 0 }),
                    .define => {
                        s = try self.emit(.{ .op = .jump });
                        try self.build(c.yes);
                        self.code.items[s].a = self.here();
                        return;
                    },
                    .around => |x| {
                        // flags 4: go to b if the assertion does not hold
                        const w = width(x.around.sub);
                        s = try self.emit(.{ .op = .around, .flags = @as(u8, @intFromBool(x.around.behind)) | @as(u8, @intFromBool(x.around.not)) << 1 | 4, .b = w.min, .c = w.max });
                        try self.build(x.around.sub);
                        _ = try self.emit(.{ .op = .stop });
                        self.code.items[s].a = self.here() + 1;
                        // the jump right behind the assertion leads to the other branch
                        s = try self.emit(.{ .op = .jump });
                        try self.build(c.yes);
                        const j = try self.emit(.{ .op = .jump });
                        self.code.items[s].a = self.here();
                        try self.build(c.no);
                        self.code.items[j].a = self.here();
                        return;
                    },
                }
                try self.build(c.yes);
                const j = try self.emit(.{ .op = .jump });
                self.code.items[s].b = self.here();
                try self.build(c.no);
                self.code.items[j].a = self.here();
            },
            .keep => _ = try self.emit(.{ .op = .keep }),
            .fail => _ = try self.emit(.{ .op = .fail }),
            .accept => _ = try self.emit(.{ .op = .accept }),
            .verb => |v| _ = try self.emit(.{ .op = .verb, .a = @intFromEnum(v) }),
        }
    }
};

// ---------------------------------------------------------------- matching
const Frame = struct { group: u32, ret: u32, pos: usize, depth: u32, up: ?*Frame, saved: []usize };
const Kind = enum(u8) {
    choice, // go on at pc, pos
    branch, // the same, for the next alternative of a group
    restore, // slots[pc] = pos
    run, // give back a character: pc, pos, lowest position in extra
    lazy, // take one more: pc of the instruction, pos, how many are left in extra
    verb,
};
const Entry = struct { kind: Kind, pc: u32, pos: usize, extra: usize = 0, frame: ?*Frame = null };
const Result = enum { no, yes, prune, skip, commit, limit };

pub const Regex = struct {
    code: []const Inst,
    sets: []const Set,
    refs: []const []const u32,
    entry: []const u32,
    names: []const ?[]const u8,
    opts: Options,
    slots: []usize,
    stack: u.Vec(Entry),
    arena: std.heap.ArenaAllocator,
    start_only: bool = false, // begins with \A
    lit: []const u8 = "", // part of every match
    first: ?[256]bool = null,
    word_set: []const Range = &.{},
    text: []const u8 = "",
    begin: usize = 0,
    frame: ?*Frame = null,
    skip_to: usize = 0,
    end: usize = 0,
    began: usize = 0,
    best: []usize = &.{}, // the longest match so far
    steps: usize = 0,
    /// The search gave up (too much backtracking).
    limited: bool = false,

    inline fn at(self: *const Regex, i: usize) struct { sym: u32, len: usize } {
        if (!self.opts.utf) return .{ .sym = self.text[i], .len = 1 };
        const s = rx.decode(self.text, i, self.text.len);
        return .{ .sym = s.sym, .len = s.len };
    }
    fn previous(self: *const Regex, i: usize) usize {
        if (!self.opts.utf or self.text[i - 1] < 0x80) return i - 1;
        var k: usize = 1;
        while (k <= 4 and k <= i) : (k += 1) {
            if (self.text[i - k] & 0xc0 == 0x80) continue;
            if (rx.charLen(self.text[0..i], i - k) == k) return i - k;
            break;
        }
        return i - 1;
    }
    inline fn has(self: *const Regex, index: u32, sym: u32) bool {
        const s = &self.sets[index];
        if (sym < 128) return s.ascii[sym >> 6] >> @intCast(sym & 63) & 1 != 0;
        return rx.holds(s.high, sym);
    }
    fn isWord(self: *const Regex, sym: u32) bool {
        if (sym < 128) return std.ascii.isAlphanumeric(@intCast(sym)) or sym == '_';
        return rx.holds(self.word_set, sym);
    }
    fn holds(self: *const Regex, look: Look, i: usize) bool {
        const t = self.text;
        switch (look) {
            .start => return i == 0,
            .end => return i == t.len,
            .end_newline => return i == t.len or i + 1 == t.len and t[i] == '\n' or self.opts.crlf and std.mem.eql(u8, t[i..], "\r\n"),
            .line_start => return i == 0 or t[i - 1] == '\n' and i < t.len,
            .line_end => return i == t.len or t[i] == '\n' or self.opts.crlf and t[i] == '\r' and i + 1 < t.len and t[i + 1] == '\n',
            .here => return i == self.begin,
            .word, .not_word => {
                const before = i > 0 and self.isWord(self.at(self.previous(i)).sym);
                const after = i < t.len and self.isWord(self.at(i).sym);
                return (before != after) == (look == .word);
            },
        }
    }
    fn set(self: *Regex, slot: u32, value: usize) void {
        self.stack.push(.{ .kind = .restore, .pc = slot, .pos = self.slots[slot] });
        self.slots[slot] = value;
    }
    /// Forget the choices made since `base`, but not what has to be restored.
    fn commit(self: *Regex, base: usize) void {
        var n = base;
        for (self.stack.items[base..]) |e| if (e.kind == .restore) {
            self.stack.items[n] = e;
            n += 1;
        };
        self.stack.items.len = n;
    }
    fn undo(self: *Regex, base: usize) void {
        while (self.stack.items.len > base) {
            const e = self.stack.items[self.stack.items.len - 1];
            self.stack.items.len -= 1;
            if (e.kind == .restore) self.slots[e.pc] = e.pos;
        }
    }
    fn group(self: *const Regex, list: []const u32) ?[2]usize {
        for (list) |g| if (self.slots[2 * g] != unset and self.slots[2 * g + 1] != unset) return .{ self.slots[2 * g], self.slots[2 * g + 1] };
        return null;
    }
    fn sameFold(self: *const Regex, a: usize, a_end: usize, b_in: usize) ?usize {
        var i = a;
        var b = b_in;
        while (i < a_end) {
            if (b >= self.text.len) return null;
            const x = self.at(i);
            const y = self.at(b);
            if (x.sym != y.sym) {
                var one = Ranges.init(u.alloc);
                defer one.deinit();
                if (x.sym <= rx.max_char) rx.addCases(&one, x.sym);
                for (one.items) |r| {
                    if (r.lo == y.sym) break;
                } else return null;
            }
            i += x.len;
            b += y.len;
        }
        return b;
    }
    inline fn fits(self: *const Regex, i: *const Inst, sym: u32) bool {
        return if (i.flags & 4 != 0) i.a == sym else self.has(i.a, sym);
    }
    /// Runs from pc at pos until `stop`, `match` or failure; the position is in self.end.
    fn run(self: *Regex, pc_in: u32, pos_in: usize, depth: u32) Result {
        if (depth > 3000) return .limit;
        const base = self.stack.items.len;
        const text = self.text;
        const code = self.code;
        var pc = pc_in;
        var pos = pos_in;
        while (true) {
            self.steps += 1;
            if (self.steps > 30_000_000 or self.stack.items.len > 20_000_000) return .limit;
            const in = &code[pc];
            const ok = switch (in.op) {
                .char => blk: {
                    if (pos >= text.len) break :blk false;
                    if (in.a < 128) {
                        if (text[pos] != in.a) break :blk false;
                        pos += 1;
                    } else {
                        const s = self.at(pos);
                        if (s.sym != in.a) break :blk false;
                        pos += s.len;
                    }
                    pc += 1;
                    break :blk true;
                },
                .set => blk: {
                    if (pos >= text.len) break :blk false;
                    const s = self.at(pos);
                    if (!self.has(in.a, s.sym)) break :blk false;
                    pos += s.len;
                    pc += 1;
                    break :blk true;
                },
                .split => blk: {
                    self.stack.push(.{ .kind = if (in.flags != 0) .branch else .choice, .pc = in.b, .pos = pos, .frame = self.frame });
                    pc = in.a;
                    break :blk true;
                },
                .jump => blk: {
                    pc = in.a;
                    break :blk true;
                },
                .save, .mark => blk: {
                    self.set(in.a, pos);
                    pc += 1;
                    break :blk true;
                },
                .loop => blk: {
                    // an iteration that took nothing is the last one
                    pc = if (self.slots[in.a] == pos) pc + 1 else in.b;
                    break :blk true;
                },
                .look => blk: {
                    pc += 1;
                    break :blk self.holds(@enumFromInt(in.a), pos);
                },
                .run => blk: {
                    var n: u32 = 0;
                    var i = pos;
                    const mode: Mode = @enumFromInt(in.flags & 3);
                    const most = if (mode == .lazy) in.b else in.c;
                    var least = pos;
                    while (n < most and i < text.len) : (n += 1) {
                        if (n == in.b) least = i;
                        const s = self.at(i);
                        if (!self.fits(in, s.sym)) break;
                        i += s.len;
                    }
                    if (n < in.b) break :blk false;
                    if (n == in.b) least = i;
                    pos = i;
                    pc += 1;
                    if (mode == .greedy and i > least) self.stack.push(.{ .kind = .run, .pc = pc, .pos = i, .extra = least, .frame = self.frame });
                    if (mode == .lazy and in.c > n) self.stack.push(.{ .kind = .lazy, .pc = pc - 1, .pos = i, .extra = in.c - n, .frame = self.frame });
                    break :blk true;
                },
                .atomic => blk: {
                    const mark = self.stack.items.len;
                    const r = self.run(pc + 1, pos, depth + 1);
                    if (r != .yes) {
                        if (r != .no) {
                            self.undo(base);
                            return r;
                        }
                        break :blk false;
                    }
                    self.commit(mark);
                    pos = self.end;
                    pc = in.a;
                    break :blk true;
                },
                .around => blk: {
                    const mark = self.stack.items.len;
                    const frame = self.frame;
                    var r: Result = .no;
                    if (in.flags & 1 == 0) r = self.run(pc + 1, pos, depth + 1) else {
                        var i = pos;
                        var n: u32 = 0;
                        while (n < in.b and i > 0) : (n += 1) i = self.previous(i);
                        if (n == in.b) while (true) {
                            r = self.behind(pc + 1, i, pos, depth + 1);
                            if (r != .no or n >= in.c or i == 0) break;
                            i = self.previous(i);
                            n += 1;
                        };
                    }
                    if (r == .limit) return .limit;
                    const yes = r == .yes;
                    if (in.flags & 2 != 0 or !yes) {
                        self.undo(mark);
                    } else self.commit(mark);
                    self.frame = frame;
                    if (yes == (in.flags & 2 != 0)) {
                        if (in.flags & 4 == 0) break :blk false;
                        pc = in.a - 1;
                    } else pc = in.a;
                    break :blk true;
                },
                .back => blk: {
                    const g = self.group(self.refs[in.a]) orelse break :blk false;
                    if (g[1] < g[0]) break :blk false;
                    if (in.flags != 0) {
                        pos = self.sameFold(g[0], g[1], pos) orelse break :blk false;
                    } else {
                        const len = g[1] - g[0];
                        if (pos + len > text.len or !std.mem.eql(u8, text[g[0]..g[1]], text[pos..][0..len])) break :blk false;
                        pos += len;
                    }
                    pc += 1;
                    break :blk true;
                },
                .call => blk: {
                    // the same call at the same place would never end
                    var f = self.frame;
                    while (f) |x| : (f = x.up) {
                        if (x.pos != pos) break;
                        if (x.group == in.a and x.ret == pc + 1) return .limit;
                    }
                    const d = if (self.frame) |x| x.depth + 1 else 1;
                    if (d > 5000) return .limit;
                    const a = self.arena.allocator();
                    const n = a.create(Frame) catch return .limit;
                    n.* = .{ .group = in.a, .ret = pc + 1, .pos = pos, .depth = d, .up = self.frame, .saved = a.dupe(usize, self.slots) catch return .limit };
                    self.frame = n;
                    pc = self.entry[in.a];
                    break :blk true;
                },
                .ret, .match => blk: {
                    if (self.frame) |f| if (f.group == (if (in.op == .ret) in.a else 0)) {
                        self.leave(f);
                        pc = f.ret;
                        break :blk true;
                    };
                    if (in.op == .match and self.opts.longest) {
                        const n = pos - self.began;
                        if (self.best.len == 0 or n > self.best[1] - self.best[0]) {
                            if (self.best.len == 0) self.best = u.alloc.alloc(usize, 2 * self.names.len) catch @panic("oom");
                            @memcpy(self.best, self.slots[0..self.best.len]);
                            self.best[0] = self.began;
                            self.best[1] = pos;
                        }
                        break :blk false;
                    }
                    if (in.op == .match) {
                        self.end = pos;
                        return .yes;
                    }
                    pc += 1;
                    break :blk true;
                },
                .stop => {
                    self.end = pos;
                    return .yes;
                },
                .accept => blk: {
                    if (self.frame) |f| {
                        self.leave(f);
                        pc = f.ret;
                        break :blk true;
                    }
                    self.end = pos;
                    // groups that are still open end here
                    for (0..self.names.len) |g| if (g > 0 and self.slots[2 * g] != unset and (self.slots[2 * g + 1] == unset or self.slots[2 * g + 1] < self.slots[2 * g])) self.set(@intCast(2 * g + 1), pos);
                    return .yes;
                },
                .cond_group => blk: {
                    pc = if (self.group(self.refs[in.a]) != null) pc + 1 else in.b;
                    break :blk true;
                },
                .cond_rec => blk: {
                    const yes = if (self.frame) |f| in.a == 0 or f.group == in.a - 1 else false;
                    pc = if (yes) pc + 1 else in.b;
                    break :blk true;
                },
                .keep => blk: {
                    self.stack.push(.{ .kind = .restore, .pc = @intCast(self.slots.len - 1), .pos = self.slots[self.slots.len - 1] });
                    self.slots[self.slots.len - 1] = pos;
                    pc += 1;
                    break :blk true;
                },
                .fail => false,
                .verb => blk: {
                    self.stack.push(.{ .kind = .verb, .pc = in.a, .pos = pos });
                    pc += 1;
                    break :blk true;
                },
            };
            if (ok) continue;
            // back to the last choice
            while (true) {
                if (self.stack.items.len == base) return .no;
                const e = &self.stack.items[self.stack.items.len - 1];
                switch (e.kind) {
                    .restore => {
                        self.slots[e.pc] = e.pos;
                        self.stack.items.len -= 1;
                        continue;
                    },
                    .choice, .branch => {
                        pc = e.pc;
                        pos = e.pos;
                        self.frame = e.frame;
                        self.stack.items.len -= 1;
                    },
                    .run => {
                        e.pos = self.previous(e.pos);
                        pc = e.pc;
                        pos = e.pos;
                        self.frame = e.frame;
                        // skip places where the next character cannot match
                        const next = &code[pc];
                        if (next.op == .char and next.a < 128) {
                            while (pos > e.extra and (pos >= text.len or text[pos] != next.a)) pos = self.previous(pos);
                            e.pos = pos;
                        }
                        if (pos <= e.extra) self.stack.items.len -= 1;
                    },
                    .lazy => {
                        const in2 = &code[e.pc];
                        self.frame = e.frame;
                        if (e.pos >= text.len) {
                            self.stack.items.len -= 1;
                            continue;
                        }
                        const s = self.at(e.pos);
                        if (!self.fits(in2, s.sym)) {
                            self.stack.items.len -= 1;
                            continue;
                        }
                        e.pos += s.len;
                        pos = e.pos;
                        pc = e.pc + 1;
                        e.extra -= 1;
                        if (e.extra == 0) self.stack.items.len -= 1;
                    },
                    .verb => {
                        const v: Verb = @enumFromInt(e.pc);
                        const where = e.pos;
                        self.stack.items.len -= 1;
                        if (v == .then) {
                            // on to the next alternative of the group around it
                            while (self.stack.items.len > base) {
                                const x = self.stack.items[self.stack.items.len - 1];
                                if (x.kind == .branch) break;
                                if (x.kind == .restore) self.slots[x.pc] = x.pos;
                                self.stack.items.len -= 1;
                            }
                            if (self.stack.items.len > base) continue;
                            return .prune;
                        }
                        self.undo(base);
                        self.skip_to = where;
                        return switch (v) {
                            .commit => .commit,
                            .skip => .skip,
                            else => .prune,
                        };
                    },
                }
                break;
            }
        }
    }
    /// The end of a call: its groups go back to what they were.
    fn leave(self: *Regex, f: *Frame) void {
        for (f.saved[0 .. 2 * self.names.len], 0..) |v, k| if (self.slots[k] != v) self.set(@intCast(k), v);
        self.frame = f.up;
    }
    /// A look-behind that has to end at `want`.
    fn behind(self: *Regex, pc: u32, from: usize, want: usize, depth: u32) Result {
        // the text seems to end there: every way to match is tried until one ends right
        const mark = self.stack.items.len;
        var r = self.run(pc, from, depth);
        while (r == .yes and self.end != want) {
            // pretend it failed: resume from the last choice
            r = self.again(mark, depth);
        }
        return r;
    }
    fn again(self: *Regex, base: usize, depth: u32) Result {
        // a failing instruction in front of the stack of choices
        while (self.stack.items.len > base) {
            const e = &self.stack.items[self.stack.items.len - 1];
            switch (e.kind) {
                .restore => {
                    self.slots[e.pc] = e.pos;
                    self.stack.items.len -= 1;
                },
                .verb => return .no,
                .choice, .branch => {
                    const x = e.*;
                    self.stack.items.len -= 1;
                    self.frame = x.frame;
                    if (self.run(x.pc, x.pos, depth) == .yes) return .yes;
                },
                .run => {
                    e.pos = self.previous(e.pos);
                    const x = e.*;
                    self.frame = x.frame;
                    if (x.pos <= x.extra) self.stack.items.len -= 1;
                    if (self.run(x.pc, x.pos, depth) == .yes) return .yes;
                },
                .lazy => {
                    const in = &self.code[e.pc];
                    const s = if (e.pos < self.text.len) self.at(e.pos) else null;
                    if (s == null or !self.fits(in, s.?.sym)) {
                        self.stack.items.len -= 1;
                        continue;
                    }
                    e.pos += s.?.len;
                    e.extra -= 1;
                    const x = e.*;
                    self.frame = x.frame;
                    if (x.extra == 0) self.stack.items.len -= 1;
                    if (self.run(x.pc + 1, x.pos, depth) == .yes) return .yes;
                },
            }
        }
        return .no;
    }
    /// The leftmost match at or after `from`: its groups, two positions each (or `unset`).
    pub fn exec(self: *Regex, text: []const u8, from: usize) ?[]const usize {
        self.text = text;
        self.begin = from;
        self.limited = false;
        self.steps = 0;
        self.best.len = 0;
        if (self.lit.len > 0 and mem.find(text, from, self.lit) == null) return null;
        var i = from;
        while (i <= text.len) {
            if (self.first) |*f| {
                while (i < text.len and !f[text[i]]) i += 1;
                if (i == text.len) break;
            }
            if (self.start_only and i > 0) return null;
            @memset(self.slots, unset);
            self.stack.items.len = 0;
            self.frame = null;
            self.began = i;
            const r = self.run(0, i, 0);
            if (self.arena.state.used_list != null) _ = self.arena.reset(.retain_capacity);
            switch (r) {
                .yes => {
                    const k = self.slots[self.slots.len - 1];
                    self.slots[0] = if (k == unset) i else k;
                    self.slots[1] = self.end;
                    return self.slots[0 .. 2 * self.names.len];
                },
                .commit => return null,
                .limit => {
                    self.limited = true;
                    return null;
                },
                .skip => {
                    if (self.skip_to > i) {
                        i = self.skip_to;
                        continue;
                    }
                },
                else => {},
            }
            i += if (i < text.len) self.at(i).len else 1;
        }
        if (self.best.len > 0) {
            @memcpy(self.slots[0..self.best.len], self.best);
            return self.slots[0..self.best.len];
        }
        return null;
    }
};

/// The bytes that a match can begin with; null: it may be empty, or it is hard to say.
fn firstBytes(a: *const Ast, p: *const Parser, out: *[256]bool) bool {
    switch (a.*) {
        .char => |c| {
            if (c.c < 128 or !p.opts.utf) out[c.c & 255] = true else {
                var b: [4]u8 = undefined;
                _ = std.unicode.utf8Encode(@intCast(c.c), &b) catch {
                    @memset(out[128..], true);
                    return true;
                };
                out[b[0]] = true;
            }
            return true;
        },
        .set => |k| {
            const s = &p.sets.items[k];
            for (0..128) |c| if (s.ascii[c >> 6] >> @intCast(c & 63) & 1 != 0) {
                out[c] = true;
            };
            if (s.high.len > 0) @memset(out[128..], true);
            return true;
        },
        .cat => |l| {
            for (l) |x| {
                switch (x.*) {
                    .look, .around, .keep, .empty, .verb => continue,
                    else => {},
                }
                if (firstBytes(x, p, out)) return true;
                if (width(x).min == 0 and (x.* == .rep or x.* == .group or x.* == .alt or x.* == .cat) and simple(x)) continue;
                return false;
            }
            return false;
        },
        .alt => |l| {
            var all = true;
            for (l) |x| all = firstBytes(x, p, out) and all;
            return all;
        },
        .rep => |r| return firstBytes(r.sub, p, out) and r.min > 0,
        .group => |g| return firstBytes(g.sub, p, out),
        .atomic => |s| return firstBytes(s, p, out),
        else => return false,
    }
}
/// Nothing in it whose first byte is unknown.
fn simple(a: *const Ast) bool {
    return switch (a.*) {
        .char, .set, .empty, .look => true,
        .cat, .alt => |l| for (l) |x| {
            if (!simple(x)) break false;
        } else true,
        .rep => |r| simple(r.sub),
        .group => |g| simple(g.sub),
        .atomic => |s| simple(s),
        else => false,
    };
}
/// The longest text that every match contains.
fn literalOf(a: *const Ast, best: *[]const u8) void {
    switch (a.*) {
        .cat => |l| {
            var s = u.Vec(u8).init(u.alloc);
            for (l) |x| {
                if (x.* == .char and x.char.c <= rx.max_char) {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(@intCast(x.char.c), &b) catch 0;
                    s.pushSlice(b[0..n]);
                    if (n > 0) {
                        if (s.items.len > best.len) best.* = u.alloc.dupe(u8, s.items) catch return;
                        continue;
                    }
                }
                s.items.len = 0;
                literalOf(x, best);
            }
        },
        .char => |c| if (best.len == 0 and c.c < 128) {
            best.* = u.alloc.dupe(u8, &.{@intCast(c.c)}) catch return;
        },
        .rep => |r| if (r.min > 0) literalOf(r.sub, best),
        .group => |g| literalOf(g.sub, best),
        .atomic => |s| literalOf(s, best),
        else => {},
    }
}
fn hasAccept(a: *const Ast) bool {
    return switch (a.*) {
        .accept => true,
        .cat, .alt => |l| for (l) |x| {
            if (hasAccept(x)) break true;
        } else false,
        .rep => |r| hasAccept(r.sub),
        .group => |g| hasAccept(g.sub),
        .atomic => |s| hasAccept(s),
        .around => |x| hasAccept(x.sub),
        .cond => |c| hasAccept(c.yes) or hasAccept(c.no),
        else => false,
    };
}

/// null: see `problem`.
pub fn compile(pattern: []const u8, given: Options) ?*Regex {
    var opts = given;
    var p = Parser{
        .pat = pattern,
        .opts = opts,
        .flags = .{ .i = opts.insensitive, .m = opts.multiline, .s = opts.dotall, .x = opts.extended, .j = opts.dupnames },
        .sets = .init(u.alloc),
        .names = .init(u.alloc),
        .all_names = .init(u.alloc),
    };
    // (*UTF) and others at the very beginning
    while (p.sees("(*")) {
        const end = std.mem.indexOfScalarPos(u8, pattern, p.i, ')') orelse break;
        const v = pattern[p.i + 2 .. end];
        const known = [_][]const u8{ "UTF", "UTF8", "UCP", "CRLF", "ANYCRLF", "ANY", "LF", "CR", "NUL", "BSR_ANYCRLF", "BSR_UNICODE", "NO_JIT", "NO_START_OPT", "NO_AUTO_POSSESS", "NOTEMPTY", "NOTEMPTY_ATSTART", "NO_DOTSTAR_ANCHOR" };
        const ok = std.mem.startsWith(u8, v, "LIMIT_") or for (known) |k| {
            if (u.same(v, k)) break true;
        } else false;
        if (!ok) break;
        if (u.same(v, "UTF") or u.same(v, "UTF8")) opts.utf = true;
        if (u.same(v, "UCP")) opts.unicode = true;
        if (std.mem.endsWith(u8, v, "CRLF") and v[0] != 'B') opts.crlf = true;
        p.opts = opts;
        p.i = end + 1;
    }
    p.scan();
    p.names.push(null);
    const ast = p.alternatives() catch return null;
    if (p.more()) {
        problem = .{ .at = p.i, .text = "unmatched closing parenthesis" };
        return null;
    }
    const groups = p.names.items.len;
    var b = Builder{ .code = .init(u.alloc), .refs = .init(u.alloc), .slots = @intCast(2 * groups), .entry = u.alloc.alloc(u32, groups) catch @panic("oom"), .calls = p.has_calls };
    @memset(b.entry, inf);
    b.entry[0] = 0;
    b.build(ast) catch {
        problem = .{ .at = pattern.len, .text = "regular expression is too large" };
        return null;
    };
    _ = b.emit(.{ .op = .match }) catch return null;
    const re = u.alloc.create(Regex) catch @panic("oom");
    re.* = .{
        .code = b.code.items,
        .sets = p.sets.items,
        .refs = b.refs.items,
        .entry = b.entry,
        .names = p.names.items,
        .opts = opts,
        .slots = u.alloc.alloc(usize, b.slots + 1) catch @panic("oom"), // the last one is for \K
        .stack = .init(u.alloc),
        .arena = .init(u.alloc),
    };
    if (opts.utf and opts.unicode) {
        var words = Ranges.init(u.alloc);
        _ = rx.addTable(&words, "word");
        re.word_set = words.items;
    }
    if (!hasAccept(ast)) {
        var f: [256]bool = @splat(false);
        if (firstBytes(ast, &p, &f)) re.first = f;
        if (opts.utf) literalOf(ast, &re.lit);
        re.start_only = re.code[0].op == .look and re.code[0].a == @intFromEnum(Look.start);
    }
    return re;
}
