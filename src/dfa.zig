// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Lazy DFA for POSIX BRE/ERE *existence* tests ("does this line match anywhere?").
//
// It deliberately covers only a safe subset: literals, '.', bracket expressions,
// '^' '$', groups, alternation, * + ? {m,n}. Anything else (back-references, \w \b \< \>,
// collating elements, non-ASCII patterns, ...) makes compile() return null and the caller
// keeps using regexec. At run time any byte >= 0x80 or NUL yields .unknown so the caller
// falls back to regexec, which keeps multibyte-locale semantics out of this engine.
const std = @import("std");
const u = @import("util.zig");

pub const Result = enum { no, yes, unknown };

const Kind = enum(u8) { set, split, eps, bol, eol, match };
const Node = struct { kind: Kind, a: u16 = 0, b: u16 = 0, set: u16 = 0 };
const Set = [2]u64; // 128 ASCII code points

const inf: u16 = 0xffff;
const max_nodes = 6000;
const max_states = 700;
// special values in the transition table
const t_todo = -1; // not computed yet
const t_hit = -2; // unanchored search: the match is certain
const t_foreign = -3; // byte >= 0x80
const t_dead = -4; // anchored search: no match can follow

const Tag = enum { empty, set, cat, alt, star, plus, quest, rep, bol, eol };
const Ast = struct {
    tag: Tag,
    l: ?*Ast = null,
    r: ?*Ast = null,
    set: u16 = 0,
    min: u16 = 0,
    max: u16 = 0,
};

fn mk(tag: Tag, l: ?*Ast, r: ?*Ast) ?*Ast {
    const n = u.alloc.create(Ast) catch return null;
    n.* = .{ .tag = tag, .l = l, .r = r };
    return n;
}

fn setHas(s: Set, b: u8) bool {
    return (s[b >> 6] >> @as(u6, @intCast(b & 63))) & 1 != 0;
}
fn setAdd(s: *Set, b: u8) void {
    s[b >> 6] |= @as(u64, 1) << @as(u6, @intCast(b & 63));
}

const Parser = struct {
    pat: []const u8,
    i: usize = 0,
    ere: bool,
    icase: bool,
    sets: u.Vec(Set),

    fn newSet(self: *Parser, s: Set) ?*Ast {
        var idx: usize = 0;
        while (idx < self.sets.items.len) : (idx += 1) {
            if (self.sets.items[idx][0] == s[0] and self.sets.items[idx][1] == s[1]) break;
        }
        if (idx == self.sets.items.len) self.sets.push(s);
        const n = mk(.set, null, null) orelse return null;
        n.set = @intCast(idx);
        return n;
    }

    fn literal(self: *Parser, c: u8) ?*Ast {
        if (c >= 128 or c == 0) return null;
        var s: Set = .{ 0, 0 };
        setAdd(&s, c);
        if (self.icase and std.ascii.isAlphabetic(c)) {
            setAdd(&s, std.ascii.toLower(c));
            setAdd(&s, std.ascii.toUpper(c));
        }
        return self.newSet(s);
    }

    fn atAlt(self: *Parser) bool {
        if (self.i >= self.pat.len) return false;
        if (self.ere) return self.pat[self.i] == '|';
        return self.pat[self.i] == '\\' and self.i + 1 < self.pat.len and self.pat[self.i + 1] == '|';
    }
    fn atClose(self: *Parser, depth: usize) bool {
        if (depth == 0 or self.i >= self.pat.len) return false;
        if (self.ere) return self.pat[self.i] == ')';
        return self.pat[self.i] == '\\' and self.i + 1 < self.pat.len and self.pat[self.i + 1] == ')';
    }

    fn parseAlt(self: *Parser, depth: usize) ?*Ast {
        var left = self.parseCat(depth) orelse return null;
        while (self.atAlt()) {
            self.i += if (self.ere) 1 else 2;
            const right = self.parseCat(depth) orelse return null;
            left = mk(.alt, left, right) orelse return null;
        }
        return left;
    }

    fn parseCat(self: *Parser, depth: usize) ?*Ast {
        var seq: ?*Ast = null;
        var at_start = true;
        while (self.i < self.pat.len) {
            if (self.atAlt() or self.atClose(depth)) break;
            const atom = self.parseAtom(depth, at_start) orelse return null;
            at_start = at_start and atom.tag == .bol and !self.ere;
            seq = if (seq) |s| (mk(.cat, s, atom) orelse return null) else atom;
        }
        return seq orelse mk(.empty, null, null);
    }

    fn parseInterval(self: *Parser, node: *Ast) ?*Ast {
        // self.i is just past the opening brace
        var lo: u32 = 0;
        var hi: u32 = 0;
        var have_lo = false;
        while (self.i < self.pat.len and std.ascii.isDigit(self.pat[self.i])) : (self.i += 1) {
            lo = lo * 10 + (self.pat[self.i] - '0');
            have_lo = true;
            if (lo > 100) return null;
        }
        if (!have_lo) return null;
        hi = lo;
        if (self.i < self.pat.len and self.pat[self.i] == ',') {
            self.i += 1;
            if (self.i < self.pat.len and std.ascii.isDigit(self.pat[self.i])) {
                hi = 0;
                while (self.i < self.pat.len and std.ascii.isDigit(self.pat[self.i])) : (self.i += 1) {
                    hi = hi * 10 + (self.pat[self.i] - '0');
                    if (hi > 100) return null;
                }
            } else hi = inf;
        }
        if (self.ere) {
            if (self.i >= self.pat.len or self.pat[self.i] != '}') return null;
            self.i += 1;
        } else {
            if (self.i + 1 >= self.pat.len or self.pat[self.i] != '\\' or self.pat[self.i + 1] != '}') return null;
            self.i += 2;
        }
        if (hi != inf and hi < lo) return null;
        const n = mk(.rep, node, null) orelse return null;
        n.min = @intCast(lo);
        n.max = @intCast(hi);
        return n;
    }

    fn parseAtom(self: *Parser, depth: usize, at_start: bool) ?*Ast {
        const c = self.pat[self.i];
        var atom: *Ast = undefined;
        if (c == '\\') {
            if (self.i + 1 >= self.pat.len) return null;
            const e = self.pat[self.i + 1];
            if (!self.ere and e == '(') {
                self.i += 2;
                atom = self.parseAlt(depth + 1) orelse return null;
                if (!(self.i + 1 < self.pat.len and self.pat[self.i] == '\\' and self.pat[self.i + 1] == ')')) return null;
                self.i += 2;
            } else {
                if (std.ascii.isAlphanumeric(e) or e == '<' or e == '>' or e == '`' or e == '\'') return null;
                if (!self.ere and (e == '{' or e == '}' or e == '+' or e == '?' or e == '|' or e == ')')) return null;
                atom = self.literal(e) orelse return null;
                self.i += 2;
            }
        } else switch (c) {
            '(' => if (self.ere) {
                self.i += 1;
                atom = self.parseAlt(depth + 1) orelse return null;
                if (self.i >= self.pat.len or self.pat[self.i] != ')') return null;
                self.i += 1;
            } else {
                atom = self.literal(c) orelse return null;
                self.i += 1;
            },
            '.' => {
                const s: Set = .{ ~@as(u64, 0), ~@as(u64, 0) };
                atom = self.newSet(s) orelse return null;
                self.i += 1;
            },
            '[' => atom = self.bracket() orelse return null,
            '^' => if (self.ere or at_start) {
                atom = mk(.bol, null, null) orelse return null;
                self.i += 1;
            } else {
                atom = self.literal(c) orelse return null;
                self.i += 1;
            },
            '$' => {
                const end = self.i + 1;
                const is_anchor = self.ere or end == self.pat.len or (end + 1 < self.pat.len + 0 and self.pat[end] == '\\' and (self.pat[end + 1] == ')' or self.pat[end + 1] == '|'));
                if (is_anchor) {
                    atom = mk(.eol, null, null) orelse return null;
                } else atom = self.literal(c) orelse return null;
                self.i += 1;
            },
            '*' => {
                if (self.ere or !at_start) return null;
                atom = self.literal(c) orelse return null; // BRE: leading '*' is literal
                self.i += 1;
            },
            '+', '?', '{', ')', '|' => if (self.ere) return null else {
                atom = self.literal(c) orelse return null;
                self.i += 1;
            },
            else => {
                atom = self.literal(c) orelse return null;
                self.i += 1;
            },
        }
        // quantifiers
        const anchor = atom.tag == .bol or atom.tag == .eol;
        while (self.i < self.pat.len) {
            const q = self.pat[self.i];
            var kind: u8 = 0;
            if (self.ere) {
                if (q == '*' or q == '+' or q == '?') {
                    kind = q;
                    self.i += 1;
                } else if (q == '{') {
                    kind = '{';
                    self.i += 1;
                }
            } else if (q == '*') {
                kind = '*';
                self.i += 1;
            } else if (q == '\\' and self.i + 1 < self.pat.len) {
                const e = self.pat[self.i + 1];
                if (e == '+' or e == '?' or e == '{') {
                    kind = e;
                    self.i += 2;
                }
            }
            if (kind == 0) break;
            if (anchor) {
                if (self.ere) return null;
                // BRE: '*' after '^' is literal; undo and let the next atom take it
                self.i -= 1;
                break;
            }
            atom = switch (kind) {
                '*' => mk(.star, atom, null) orelse return null,
                '+' => mk(.plus, atom, null) orelse return null,
                '?' => mk(.quest, atom, null) orelse return null,
                else => self.parseInterval(atom) orelse return null,
            };
        }
        return atom;
    }

    fn bracket(self: *Parser) ?*Ast {
        var j = self.i + 1;
        var neg = false;
        if (j < self.pat.len and self.pat[j] == '^') {
            neg = true;
            j += 1;
        }
        var s: Set = .{ 0, 0 };
        var first = true;
        while (true) {
            if (j >= self.pat.len) return null;
            const ch = self.pat[j];
            if (ch == ']' and !first) break;
            first = false;
            if (ch == '[' and j + 1 < self.pat.len and self.pat[j + 1] == ':') {
                const close = std.mem.indexOfPos(u8, self.pat, j + 2, ":]") orelse return null;
                if (!addClass(&s, self.pat[j + 2 .. close], self.icase)) return null;
                j = close + 2;
                continue;
            }
            if (ch == '[' and j + 1 < self.pat.len and (self.pat[j + 1] == '.' or self.pat[j + 1] == '=')) return null;
            if (ch >= 128 or ch == 0) return null;
            j += 1;
            if (j + 1 < self.pat.len and self.pat[j] == '-' and self.pat[j + 1] != ']') {
                const hi = self.pat[j + 1];
                if (hi == '[' or hi >= 128 or hi < ch) return null;
                var x: usize = ch;
                while (x <= hi) : (x += 1) setAdd(&s, @intCast(x));
                j += 2;
            } else setAdd(&s, ch);
        }
        if (self.icase) {
            var x: u8 = 'a';
            while (x <= 'z') : (x += 1) {
                if (setHas(s, x) or setHas(s, x - 32)) {
                    setAdd(&s, x);
                    setAdd(&s, x - 32);
                }
            }
        }
        if (neg) {
            s[0] = ~s[0];
            s[1] = ~s[1];
        }
        self.i = j + 1;
        return self.newSet(s);
    }
};

fn addClass(s: *Set, name: []const u8, icase: bool) bool {
    const eq = std.mem.eql;
    var x: usize = 0;
    while (x < 128) : (x += 1) {
        const b: u8 = @intCast(x);
        const hit = if (eq(u8, name, "alpha")) std.ascii.isAlphabetic(b) else if (eq(u8, name, "digit")) std.ascii.isDigit(b) else if (eq(u8, name, "alnum")) std.ascii.isAlphanumeric(b) else if (eq(u8, name, "upper")) (std.ascii.isUpper(b) or icase and std.ascii.isLower(b)) else if (eq(u8, name, "lower")) (std.ascii.isLower(b) or icase and std.ascii.isUpper(b)) else if (eq(u8, name, "space")) std.ascii.isWhitespace(b) else if (eq(u8, name, "blank")) (b == ' ' or b == '\t') else if (eq(u8, name, "punct")) (b > 32 and b < 127 and !std.ascii.isAlphanumeric(b)) else if (eq(u8, name, "print")) (b >= 32 and b < 127) else if (eq(u8, name, "graph")) (b > 32 and b < 127) else if (eq(u8, name, "cntrl")) (b < 32 or b == 127) else if (eq(u8, name, "xdigit")) std.ascii.isHex(b) else return false;
        if (hit) setAdd(s, b);
    }
    return true;
}

/// un_* = unanchored search (start re-injected at every byte); an_* = anchored at a fixed start.
/// *_init0 states sit at offset 0 of the line, where '^' may match.
const SKind = enum(u8) { un_init0, un, an_init0, an_init, an };

const State = struct {
    nfa: []u16,
    has_match: bool,
    accept_end: bool,
    kind: SKind,
};
/// The transitions of a state, apart from the rest: 512 bytes apart, so that the next table
/// is found with a shift instead of a multiplication in the loop over the bytes.
const Next = [256]i16;

pub const Dfa = struct {
    nodes: u.Vec(Node),
    sets: []Set,
    start: u16 = 0,
    states: u.Vec(State),
    next: u.Vec(Next),
    init_cache: [5]i32 = .{ -1, -1, -1, -1, -1 },
    broken: bool = false,
    mark: []u32 = &.{},
    gen: u32 = 0,
    stack: u.Vec(u16),
    seeds: u.Vec(u16),
    out: u.Vec(u16),

    fn emit(self: *Dfa, n: Node) ?u16 {
        if (self.nodes.items.len >= max_nodes) return null;
        self.nodes.push(n);
        return @intCast(self.nodes.items.len - 1);
    }

    /// Thompson construction in continuation-passing style: returns the entry node for `ast`
    /// followed by `next`.
    fn build(self: *Dfa, ast: *const Ast, next: u16) ?u16 {
        switch (ast.tag) {
            .empty => return next,
            .set => return self.emit(.{ .kind = .set, .a = next, .set = ast.set }),
            .bol => return self.emit(.{ .kind = .bol, .a = next }),
            .eol => return self.emit(.{ .kind = .eol, .a = next }),
            .cat => {
                const r = self.build(ast.r.?, next) orelse return null;
                return self.build(ast.l.?, r);
            },
            .alt => {
                const l = self.build(ast.l.?, next) orelse return null;
                const r = self.build(ast.r.?, next) orelse return null;
                return self.emit(.{ .kind = .split, .a = l, .b = r });
            },
            .quest => {
                const e = self.build(ast.l.?, next) orelse return null;
                return self.emit(.{ .kind = .split, .a = e, .b = next });
            },
            .star => {
                const sp = self.emit(.{ .kind = .split, .a = 0, .b = next }) orelse return null;
                const body = self.build(ast.l.?, sp) orelse return null;
                self.nodes.items[sp].a = body;
                return sp;
            },
            .plus => {
                const sp = self.emit(.{ .kind = .split, .a = 0, .b = next }) orelse return null;
                const body = self.build(ast.l.?, sp) orelse return null;
                self.nodes.items[sp].a = body;
                return body;
            },
            .rep => {
                var cur = next;
                if (ast.max == inf) {
                    const sp = self.emit(.{ .kind = .split, .a = 0, .b = next }) orelse return null;
                    const body = self.build(ast.l.?, sp) orelse return null;
                    self.nodes.items[sp].a = body;
                    cur = sp;
                } else {
                    var k: usize = 0;
                    while (k < ast.max - ast.min) : (k += 1) {
                        const e = self.build(ast.l.?, cur) orelse return null;
                        cur = self.emit(.{ .kind = .split, .a = e, .b = next }) orelse return null;
                    }
                }
                var k: usize = 0;
                while (k < ast.min) : (k += 1) cur = self.build(ast.l.?, cur) orelse return null;
                return cur;
            },
        }
    }

    /// epsilon closure of `seeds`; leaves set/eol/match nodes (sorted) in self.out
    fn closure(self: *Dfa, bol_ok: bool, eol_pass: bool) bool {
        self.gen +%= 1;
        self.out.items.len = 0;
        self.stack.items.len = 0;
        self.stack.pushSlice(self.seeds.items);
        var matched = false;
        while (self.stack.items.len > 0) {
            const n = self.stack.items[self.stack.items.len - 1];
            self.stack.items.len -= 1;
            if (self.mark[n] == self.gen) continue;
            self.mark[n] = self.gen;
            const node = self.nodes.items[n];
            switch (node.kind) {
                .set => self.out.push(n),
                .match => {
                    self.out.push(n);
                    matched = true;
                },
                .eol => if (eol_pass) self.stack.push(node.a) else self.out.push(n),
                .eps => self.stack.push(node.a),
                .split => {
                    self.stack.push(node.b);
                    self.stack.push(node.a);
                },
                .bol => if (bol_ok) self.stack.push(node.a),
            }
        }
        u.sort(u16, self.out.items, {}, std.sort.asc(u16));
        return matched;
    }

    fn acceptsAtEnd(self: *Dfa, nfa: []const u16, bol_ok: bool) bool {
        self.seeds.items.len = 0;
        for (nfa) |n| if (self.nodes.items[n].kind == .eol) self.seeds.push(self.nodes.items[n].a);
        if (self.seeds.items.len == 0) return false;
        return self.closure(bol_ok, true);
    }

    /// intern the set currently in self.out
    fn intern(self: *Dfa, matched: bool, kind: SKind) i32 {
        for (self.states.items, 0..) |st, idx| {
            if (st.kind == kind and std.mem.eql(u16, st.nfa, self.out.items)) return @intCast(idx);
        }
        if (self.states.items.len >= max_states) {
            self.broken = true;
            return -1;
        }
        const copy = u.alloc.dupe(u16, self.out.items) catch {
            self.broken = true;
            return -1;
        };
        const acc = matched or self.acceptsAtEnd(copy, kind == .un_init0 or kind == .an_init0);
        self.states.push(.{ .nfa = copy, .has_match = matched, .accept_end = acc, .kind = kind });
        self.next.push(@as([128]i16, @splat(t_todo)) ++ @as([128]i16, @splat(t_foreign)));
        return @intCast(self.states.items.len - 1);
    }

    fn step(self: *Dfa, s: usize, b: u8) i32 {
        self.seeds.items.len = 0;
        const nfa = self.states.items[s].nfa;
        for (nfa) |n| {
            const node = self.nodes.items[n];
            if (node.kind == .set and setHas(self.sets[node.set], b)) self.seeds.push(node.a);
        }
        const anchored = switch (self.states.items[s].kind) {
            .an_init0, .an_init, .an => true,
            else => false,
        };
        if (!anchored) self.seeds.push(self.start);
        const matched = self.closure(false, false);
        const t = if (matched and !anchored) t_hit else if (anchored and self.out.items.len == 0) t_dead else self.intern(matched, if (anchored) .an else .un);
        if (t != -1) self.next.items[s][b] = @intCast(t);
        return t;
    }

    fn initialState(self: *Dfa, kind: SKind) i32 {
        const slot: usize = @intFromEnum(kind);
        if (self.init_cache[slot] >= 0) return self.init_cache[slot];
        self.seeds.items.len = 0;
        self.seeds.push(self.start);
        const matched = self.closure(kind == .un_init0 or kind == .an_init0, false);
        const id = self.intern(matched, kind);
        self.init_cache[slot] = id;
        return id;
    }

    /// Longest match that starts exactly at `start` and ends at or before `limit`
    /// ('$' only matches when limit == line.len). .unknown = non-ASCII byte reached first.
    pub fn longestAt(self: *Dfa, line: []const u8, start: usize, limit: usize, end_out: *usize) Result {
        var budget: usize = std.math.maxInt(usize);
        return self.walk(line, start, limit, end_out, &budget);
    }
    fn walk(self: *Dfa, line: []const u8, start: usize, limit: usize, end_out: *usize, budget: *usize) Result {
        if (self.broken) return .unknown;
        const id = self.initialState(if (start == 0) .an_init0 else .an_init);
        if (id < 0) return .unknown;
        var s: usize = @intCast(id);
        var pos = start;
        var last: ?usize = null;
        while (true) {
            const st = &self.states.items[s];
            if (st.has_match) last = pos;
            if (pos >= limit) {
                if (limit == line.len and st.accept_end) last = pos;
                break;
            }
            var t: i32 = self.next.items[s][line[pos]];
            if (t < 0) {
                if (t == t_todo) t = self.step(s, line[pos]);
                if (t == t_dead) break;
                if (t < 0) return .unknown;
            }
            s = @intCast(t);
            pos += 1;
        }
        budget.* -|= pos - start;
        end_out.* = last orelse return .no;
        return .yes;
    }

    /// POSIX leftmost-longest match at or after `from`. Trying one start after the other can
    /// take quadratic time (`a*b` on a long run of a's): then the answer is .unknown.
    pub fn leftmostLongest(self: *Dfa, line: []const u8, from: usize, start_out: *usize, end_out: *usize) Result {
        var budget = 8 * (line.len - from) + 1000;
        var st = from;
        while (st <= line.len) : (st += 1) {
            if (st > 0 and st < line.len and self.init_cache[@intFromEnum(SKind.an_init)] >= 0) {
                // skip bytes that cannot start a match
                const id: usize = @intCast(self.init_cache[@intFromEnum(SKind.an_init)]);
                const first = &self.next.items[id];
                if (!self.states.items[id].has_match) while (st < line.len and first[line[st]] == t_dead) {
                    st += 1;
                };
            }
            switch (self.walk(line, st, line.len, end_out, &budget)) {
                .yes => {
                    start_out.* = st;
                    return .yes;
                },
                .no => if (budget == 0) return .unknown,
                .unknown => return .unknown,
            }
        }
        return .no;
    }

    pub fn run(self: *Dfa, line: []const u8) Result {
        if (self.broken) return .unknown;
        const id0 = self.initialState(.un_init0);
        if (id0 < 0) return .unknown;
        var s: usize = @intCast(id0);
        if (self.states.items[s].has_match) return .yes;
        var next = self.next.items;
        for (line) |b| {
            var t: i32 = next[s][b];
            if (t < 0) {
                if (t == t_todo) {
                    t = self.step(s, b);
                    next = self.next.items; // may have moved
                }
                if (t == t_hit) return .yes;
                if (t < 0) return .unknown;
            }
            s = @intCast(t);
        }
        return if (self.states.items[s].accept_end) .yes else .no;
    }
};

/// Answers "does this subject match anywhere?" in front of a slow regexec. The automaton is
/// only built for a pattern that is used repeatedly.
pub const Filter = struct {
    pattern: ?[]const u8 = null, // null: nothing to try (any more)
    ere: bool = false,
    icase: bool = false,
    uses: u8 = 0,
    dfa: ?*Dfa = null,

    pub fn run(self: *Filter, subject: []const u8) Result {
        if (self.dfa) |d| return d.run(subject);
        const pattern = self.pattern orelse return .unknown;
        self.uses += 1;
        if (self.uses < 8) return .unknown;
        self.pattern = null;
        self.dfa = compile(pattern, self.ere, self.icase);
        return if (self.dfa) |d| d.run(subject) else .unknown;
    }

    /// The match a search from `from` finds (`from` > 0: not at the beginning of the line).
    pub fn find(self: *Filter, subject: []const u8, from: usize, start: *usize, end: *usize) Result {
        if (from == 0) {
            const any = self.run(subject);
            if (any != .yes) return any;
        }
        const d = self.dfa orelse return .unknown;
        return d.leftmostLongest(subject, from, start, end);
    }
};

pub fn compile(pattern: []const u8, ere: bool, icase: bool) ?*Dfa {
    return compileAny(&.{pattern}, ere, icase);
}
/// An automaton for "one of these matches".
pub fn compileAny(patterns: []const []const u8, ere: bool, icase: bool) ?*Dfa {
    var p = Parser{ .pat = "", .ere = ere, .icase = icase, .sets = u.Vec(Set).init(u.alloc) };
    var any: ?*Ast = null;
    for (patterns) |pattern| {
        p.pat = pattern;
        p.i = 0;
        const one = p.parseAlt(0) orelse return null;
        if (p.i != pattern.len) return null; // stray close paren etc.
        any = if (any) |rest| mk(.alt, rest, one) orelse return null else one;
    }
    const ast = any orelse return null;
    const d = u.alloc.create(Dfa) catch return null;
    d.* = .{
        .nodes = u.Vec(Node).init(u.alloc),
        .sets = p.sets.items,
        .states = u.Vec(State).init(u.alloc),
        .next = u.Vec(Next).init(u.alloc),
        .stack = u.Vec(u16).init(u.alloc),
        .seeds = u.Vec(u16).init(u.alloc),
        .out = u.Vec(u16).init(u.alloc),
    };
    const m = d.emit(.{ .kind = .match }) orelse return null;
    d.start = d.build(ast, m) orelse return null;
    d.mark = u.alloc.alloc(u32, d.nodes.items.len) catch return null;
    @memset(d.mark, 0);
    return d;
}
