// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
//
// The rules are those of compcore.c and complete.c of zsh 5.9: Copyright (c) 1999 Sven Wischnowsky, all rights
// reserved; used under the licence of zsh, see packaging/zsh/LICENCE.

// sh_zcomp.zig - the completion of zsh: what is on the line, the matches that `compadd` collects,
// and what becomes of them. It runs the completion functions of zsh as they are.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const term = @import("term.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const B = @import("sh_bash.zig");
const C = @import("sh_zcmd.zig");
const G = @import("sh_glob.zig");
const L = @import("sh_zle.zig");
const M = @import("sh_zmatch.zig");
const T = @import("sh_zlist.zig");
const V = @import("sh_zutil.zig");
const Allocator = std.mem.Allocator;
const same = u.same;
const starts = std.mem.startsWith;
const Args = []const []const u8;

var arenas = [2]u.Arena{ u.Arena.init(u.alloc), u.Arena.init(u.alloc) };
var arena_now: usize = 0;
/// For what lives as long as the matches.
pub fn al() Allocator {
    return arenas[arena_now].allocator();
}
fn dup(s: []const u8) []const u8 {
    return al().dupe(u8, s) catch @panic("oom");
}
fn cat(list: Args) []const u8 {
    return std.mem.concat(al(), u8, list) catch @panic("oom");
}
fn fmt(comptime f: []const u8, args: anytype) []const u8 {
    return u.allocPrint(al(), f, args) catch "";
}
fn has(s: []const u8, what: []const u8) bool {
    return std.mem.indexOf(u8, s, what) != null;
}

// ===================== quoting =====================
pub const Quote = enum { back, single, double, dollars };
pub var quotes: []const Quote = &.{.back}; // the innermost first
pub var instring: ?Quote = null;
pub var auto_quote: ?[]const u8 = null;

/// Text of the command line without its quotes; `on` tells which characters are not quoted.
const Text = struct {
    s: []const u8,
    on: []const bool,

    fn part(t: Text, from: usize, to: usize) Text {
        return .{ .s = t.s[from..to], .on = t.on[from..to] };
    }
    fn at(t: Text, i: usize, ch: u8) bool {
        return i < t.s.len and t.s[i] == ch and t.on[i];
    }
    fn without(t: Text, from: usize, to: usize) Text {
        return .{ .s = cat(&.{ t.s[0..from], t.s[to..] }), .on = std.mem.concat(al(), bool, &.{ t.on[0..from], t.on[to..] }) catch @panic("oom") };
    }
};
fn special(s: []const u8, i: usize) bool {
    const ch = s[i];
    if (std.mem.indexOfScalar(u8, "#$^*()=|{}[]`<>?~;&\n\t \\'\"", ch) == null) return ch == '!' and S.interactive and Z.opt(.banghist);
    if (ch != '=' and ch != '~' or i == 0) return true;
    return Z.opt(.magicequalsubst) and (s[i - 1] == '=' or s[i - 1] == ':') or ch == '~' and Z.opt(.extendedglob);
}
fn quote(t: Text, how: Quote) []const u8 {
    var o = u.Vec(u8).init(al());
    for (t.s, 0..) |ch, i| {
        if (t.on.len > 0 and t.on[i]) {
            o.push(ch);
            continue;
        }
        switch (how) {
            .back => if (ch == '\n' or ch == '\t' or ch < ' ' or ch == 127) {
                if (ch == '\t') o.pushSlice("$'\\t'") else if (ch == '\n') o.pushSlice("$'\\n'") else o.pushSlice(Z.quoted(al(), &.{ch}, 1, 0));
            } else {
                if (special(t.s, i)) o.push('\\');
                o.push(ch);
            },
            .single => if (ch == '\'') o.pushSlice(if (Z.opt(.rcquotes)) "''" else "'\\''") else o.push(ch),
            .double => {
                if (std.mem.indexOfScalar(u8, "$`\"\\", ch) != null) o.push('\\');
                o.push(ch);
            },
            .dollars => {
                if (ch == '\'' or ch == '\\') o.push('\\');
                if (ch == '\n') o.pushSlice("\\n") else if (ch == '\t') o.pushSlice("\\t") else o.push(ch);
            },
        }
    }
    return o.items;
}
/// Quote for all levels; `inner`: but the innermost.
pub fn multiQuote(s: []const u8, inner: bool) []const u8 {
    var r = if (quotes.len > @intFromBool(inner)) s else dup(s);
    for (quotes[@intFromBool(inner)..]) |q| r = quote(.{ .s = r, .on = &.{} }, q);
    return r;
}
fn tildeQuote(s: []const u8, inner: bool) []const u8 {
    if (s.len == 0 or s[0] != '~') return multiQuote(s, inner);
    return cat(&.{ "~", multiQuote(s[1..], inner) });
}
pub fn innerQuote(s: []const u8) []const u8 {
    return quote(.{ .s = s, .on = &.{} }, quotes[0]);
}
pub fn backQuote(s: []const u8) []const u8 {
    return quote(.{ .s = s, .on = &.{} }, .back);
}
/// Take the backslashes away.
fn unslash(s: []const u8) []const u8 {
    var o = u.Vec(u8).init(al());
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') i += 1;
        if (i < s.len) o.push(s[i]);
    }
    return o.items;
}

// ===================== where the cursor is =====================
const What = enum { nothing, cond, math, value, name };
const Place = struct {
    what: What = .nothing,
    command: bool = false,
    redirect: ?[]const u8 = null,
    redirects: Args = &.{},
    words: Args = &.{},
    pos: usize = 0,
    array: bool = false,
    has_command: bool = false,
    param: []const u8 = "",
    subscript: bool = false,
    wb: usize = 0,
    we: usize = 0,
    backtick: bool = false,
};

const Scanner = struct {
    t: []const u8,
    cur: usize,
    backtick: bool = false,

    fn blank(s: *Scanner, i: usize) bool {
        return s.t[i] == ' ' or s.t[i] == '\t' or s.t[i] == '\\' and i + 1 < s.t.len and s.t[i + 1] == '\n';
    }
    fn wordEnd(s: *Scanner, from: usize, end: usize) usize {
        var i = from;
        while (i < end and std.mem.indexOfScalar(u8, " \t\n;&|<>()", s.t[i]) == null) {
            if (s.t[i] == '\\' and i + 1 < end and s.t[i + 1] == '\n') break;
            i = if (s.t[i] == '$' and i + 1 < end and s.t[i + 1] == '\'') S.skipDollarQuote(s.t[0..end], i) else S.skipQuotedRaw(s.t[0..end], i);
        }
        // glob qualifiers and the like: foo(a|b)
        if (i < end and s.t[i] == '(' and i > from and !(i + 1 < end and s.t[i + 1] == ')')) {
            if (nameEnd(s.t[from..i])) |n| if (same(s.t[from + n .. i], "=") or same(s.t[from + n .. i], "+=")) return i; // an array
            const e = std.mem.indexOfScalarPos(u8, s.t[0..end], i, ')') orelse return std.mem.indexOfAnyPos(u8, s.t[0..end], i, " \t\n;&") orelse end;
            return s.wordEnd(e + 1, end);
        }
        return @min(i, end);
    }
    /// A substitution in a word that the cursor is in.
    fn nested(s: *Scanner, from: usize, to: usize) ?Place {
        var i = from;
        var dq = false;
        while (i < to) {
            const ch = s.t[i];
            if (ch == '\\') {
                i += 2;
                continue;
            }
            if (ch == '"') dq = !dq;
            if (ch == '\'' and !dq) {
                i = (std.mem.indexOfScalarPos(u8, s.t, i + 1, '\'') orelse return null) + 1;
                continue;
            }
            const open = i + 1 < to and s.t[i + 1] == '(';
            if (ch == '$' and i + 1 < to and (open or s.t[i + 1] == '[') or !dq and open and i == from and (ch == '<' or ch == '>' or ch == '=')) {
                const e = if (ch == '$') @min(to, S.skipQuotedRaw(s.t[0..to], i)) else @min(to, S.skipQuotedRaw(s.t[0..to], i + 1));
                const close: u8 = if (open) ')' else ']';
                const closed = e > i + 2 and s.t[e - 1] == close and e <= to;
                const math = !open or i + 2 < to and s.t[i + 2] == '(' and (!closed or s.t[e - 2] == ')');
                const inner_end = if (closed) e - 1 else to;
                const b = i + 2 + @intFromBool(math and open);
                if (s.cur >= b and s.cur <= inner_end) {
                    if (math) {
                        const me = if (open and closed) inner_end - 1 else inner_end;
                        if (s.cur <= me) return .{ .what = .math, .wb = b, .we = me };
                    }
                    return s.scan(b, inner_end);
                }
                i = @max(e, i + 1);
                continue;
            }
            if (ch == '`') {
                const e = std.mem.indexOfScalarPos(u8, s.t[0..to], i + 1, '`') orelse to;
                if (s.cur > i and s.cur <= e) {
                    s.backtick = true;
                    return s.scan(i + 1, e);
                }
                i = e;
            }
            i += 1;
        }
        return null;
    }
    fn scan(s: *Scanner, from: usize, end: usize) ?Place {
        const a = al();
        var words = u.Vec([]const u8).init(a);
        var redirects = u.Vec([]const u8).init(a);
        var p = Place{ .backtick = s.backtick };
        var found = false;
        var command = true; // the next word is a command
        var have = false;
        var cond = false;
        var assigns = false; // the command takes assignments
        var in_op: ?[]const u8 = null;
        var again = false;
        var i = from;
        while (true) {
            while (i < end and s.blank(i)) i += if (s.t[i] == '\\') 2 else 1;
            if (i >= end) break;
            const ch = s.t[i];
            const rest = s.t[i..end];
            if (cond and !starts(u8, rest, "]]")) {
                const b = i;
                if (starts(u8, rest, "&&") or starts(u8, rest, "||")) i += 2 else if (std.mem.indexOfScalar(u8, "()<>\n;&|", ch) != null) i += 1 else i = @max(i + 1, s.wordEnd(i, end));
                if (s.cur >= b and s.cur <= i and !found) {
                    if (s.nested(b, i)) |x| return x;
                    found = true;
                    p.what = .cond;
                    p.wb = b;
                    p.we = i;
                    p.pos = words.items.len;
                }
                words.push(s.t[b..i]);
                continue;
            }
            if (command and starts(u8, rest, "((")) {
                const e = std.mem.indexOfPos(u8, s.t[0..end], i + 2, "))") orelse end;
                if (s.cur >= i + 2 and s.cur <= e) return .{ .what = .math, .wb = i + 2, .we = e, .backtick = s.backtick };
                i = @min(end, e + 2);
                command = false;
                continue;
            }
            // redirections, with a number or {name} before them
            var r = i;
            while (r < end and std.ascii.isDigit(s.t[r])) r += 1;
            if (r == i and ch == '{') if (std.mem.indexOfScalarPos(u8, s.t[0..end], i, '}')) |e| {
                if (e + 1 < end and (s.t[e + 1] == '<' or s.t[e + 1] == '>') and std.mem.indexOfAny(u8, s.t[i..e], " \t,") == null) r = e + 1;
            };
            if (r < end and (s.t[r] == '<' or s.t[r] == '>') and !(r + 1 < end and s.t[r + 1] == '(') or starts(u8, rest, "&>")) {
                const b = i;
                i = if (ch == '&') i + 1 else r;
                while (i < end and std.mem.indexOfScalar(u8, "<>&|!", s.t[i]) != null) i += 1;
                if (i < end and s.t[i] == '-' and s.t[i - 1] == '<' and i >= b + 2) i += 1;
                in_op = s.t[b..i];
                continue;
            }
            if (ch == '\n' or ch == ';' or ch == '&' or ch == '|' or ch == '(' or ch == ')') {
                if (ch == '(' and words.items.len == 1 and i + 1 < end and s.t[i + 1] == ')') {
                    i += 1; // name()
                } else if (ch == '(' and !command) {
                    // something with a pattern
                    const e = std.mem.indexOfScalarPos(u8, s.t[0..end], i, ')') orelse end;
                    if (s.cur > i and s.cur <= e) return s.scan(i + 1, e);
                    i = e;
                }
                if (found) break;
                i = @min(end, i + 1);
                if (i < end and i > 0 and s.t[i - 1] == '&' and (s.t[i] == '!' or s.t[i] == '|')) i += 1;
                words.items.len = 0;
                redirects.items.len = 0;
                command = true;
                have = false;
                assigns = false;
                in_op = null;
                continue;
            }
            const b = i;
            i = @max(i + 1, s.wordEnd(i, end));
            if ((ch == '<' or ch == '>') and i < end and s.t[i] == '(') i = @min(end, S.skipQuotedRaw(s.t[0..end], i));
            const w = s.t[b..i];
            const here = s.cur >= b and s.cur <= i and !found;
            if (here) if (s.nested(b, i)) |x| return x;
            if (in_op) |op| {
                in_op = null;
                if (here) {
                    found = true;
                    p.redirect = op;
                    p.wb = b;
                    p.we = i;
                    p.pos = words.items.len;
                } else redirects.push(cat(&.{ op, ":", w }));
                continue;
            }
            // assignments
            if (command or assigns) if (nameEnd(w)) |n| {
                const eq = n + @intFromBool(n < w.len and w[n] == '+');
                if (eq < w.len and w[eq] == '=') {
                    if (eq + 1 == w.len and i < end and s.t[i] == '(') {
                        const got = s.list(i + 1, end);
                        if (got.place) |x| return x;
                        if (got.at) |at| return .{ .what = .value, .array = true, .command = false, .param = bare(w[0..n]), .words = got.words, .pos = at, .wb = got.wb, .we = got.we, .backtick = s.backtick };
                        i = got.end;
                        continue;
                    }
                    if (here) {
                        found = true;
                        if (s.cur > b + eq) {
                            p.what = .value;
                            p.wb = b + eq + 1;
                            p.param = bare(w[0..n]);
                        } else {
                            p.what = .name;
                            p.wb = b;
                            i = @max(i, b);
                        }
                        p.we = if (p.what == .name) b + n else i;
                        if (command) words.items.len = 0;
                        p.pos = words.items.len;
                        p.array = false;
                        if (command) {
                            words.push(s.t[p.wb..i]);
                            command = false;
                            if (p.what == .value) p.pos = 0;
                            continue;
                        }
                    }
                    if (command) continue;
                }
            };
            if (here) {
                found = true;
                p.command = command;
                p.wb = b;
                p.we = i;
            }
            if (command) {
                if (!here) {
                    if (same(w, "[[")) {
                        cond = true;
                        words.push(w);
                        continue;
                    }
                    const again_words = [_][]const u8{ "if", "then", "elif", "else", "fi", "while", "until", "do", "done", "esac", "{", "}", "!", "time", "nocorrect", "noglob", "always", "coproc" };
                    const keeps = for (again_words) |x| {
                        if (same(x, w)) break true;
                    } else false;
                    if (keeps and !same(w, "noglob")) continue;
                    if (!again and !Z.opt(.completealiases)) if (S.aliases.get(w)) |alias| {
                        // the command that it stands for
                        var it: usize = 0;
                        const list0 = Z.lexWords(a, alias);
                        for (list0, 0..) |x, k| if (std.mem.indexOfScalar(u8, ";&|(){}\n", x[0]) != null and x.len <= 2) {
                            it = k + 1;
                        };
                        while (it < list0.len and nameEnd(list0[it]) != null and nameEnd(list0[it]).? < list0[it].len and list0[it][nameEnd(list0[it]).?] == '=') it += 1;
                        if (it < list0.len) {
                            words.pushSlice(list0[it..]);
                            command = false;
                            have = true;
                            assigns = false;
                            again = false;
                            continue;
                        }
                    };
                }
                words.items.len = 0;
                command = false;
                have = true;
                for ([_][]const u8{ "typeset", "declare", "local", "export", "readonly", "integer", "float" }) |x| if (same(x, w)) {
                    assigns = true;
                };
            }
            if (here) p.pos = words.items.len;
            words.push(w);
            if (cond) cond = false;
        }
        if (!found) return null;
        p.words = words.items;
        p.redirects = redirects.items;
        p.has_command = have;
        if (p.redirect != null and p.pos > words.items.len) p.pos = words.items.len;
        if (p.redirect != null) {
            // the word itself does not belong to the command
            words.items.len = @min(words.items.len, p.words.len);
        }
        return p;
    }
    const List = struct { words: Args = &.{}, at: ?usize = null, wb: usize = 0, we: usize = 0, end: usize = 0, place: ?Place = null };
    fn list(s: *Scanner, from: usize, end: usize) List {
        var o = u.Vec([]const u8).init(al());
        var r = List{ .end = end };
        var i = from;
        while (true) {
            while (i < end and (s.blank(i) or s.t[i] == '\n')) i += if (s.t[i] == '\\') 2 else 1;
            if (i >= end) break;
            if (s.t[i] == ')') {
                r.end = i + 1;
                break;
            }
            const b = i;
            i = @max(i + 1, s.wordEnd(i, end));
            if (s.cur >= b and s.cur <= i) {
                if (s.nested(b, i)) |x| {
                    r.place = x;
                    return r;
                }
                r.at = o.items.len;
                r.wb = b;
                r.we = i;
            }
            o.push(s.t[b..i]);
        }
        r.words = o.items;
        return r;
    }
};
fn bare(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len];
}
/// The end of the name (with a subscript) that a word begins with.
fn nameEnd(w: []const u8) ?usize {
    if (w.len == 0 or !(std.ascii.isAlphabetic(w[0]) or w[0] == '_')) return null;
    var i: usize = 1;
    while (i < w.len and S.isNameChar(w[i])) i += 1;
    if (i < w.len and w[i] == '[') i = (std.mem.indexOfScalarPos(u8, w, i, ']') orelse return null) + 1;
    return i;
}

/// A word of the line without its quotes.
const Clean = struct {
    text: Text,
    offs: usize, // of the cursor
    line: []const u8, // what stays on the line
    line_offs: usize,
    string: ?Quote = null, // all of it is a string of this kind
    closed: bool = false,
};
fn clean(raw: []const u8, cur: usize) Clean {
    const a = al();
    var o = u.Vec(u8).init(a);
    var on = u.Vec(bool).init(a);
    var l = u.Vec(u8).init(a);
    var at_: ?usize = null;
    var loffs: ?usize = null;
    var dq = false;
    var brace: usize = 0; // quotes in ${...} stay
    var tokens = false;
    var i: usize = 0;
    var closed = false;
    const first: ?Quote = if (raw.len == 0) null else if (raw[0] == '\'') .single else if (raw[0] == '"') .double else if (starts(u8, raw, "$'")) .dollars else null;
    while (i < raw.len) {
        if (at_ == null and i >= cur) {
            at_ = o.items.len;
            loffs = l.items.len;
        }
        const ch = raw[i];
        if (brace > 0) {
            if (ch == '}') brace -= 1;
            if (ch == '$' and i + 1 < raw.len and raw[i + 1] == '{') brace += 1;
            o.push(ch);
            on.push(true);
            l.push(ch);
            i += 1;
            continue;
        }
        if (ch == '\\') {
            if (i + 1 >= raw.len) { // nothing to quote
                i += 1;
                continue;
            }
            const n = raw[i + 1];
            if (n == '\n') {
                i += 2;
                continue;
            }
            if (dq and std.mem.indexOfScalar(u8, "$`\"\\!", n) == null) {
                o.push(ch);
                on.push(false);
                l.push(ch);
                i += 1;
                continue;
            }
            l.pushSlice(raw[i .. i + 2]);
            o.push(n);
            on.push(false);
            i += 2;
            if (at_ == null and cur == i - 1) {
                at_ = o.items.len;
                loffs = l.items.len;
            }
            continue;
        }
        if (ch == '"') {
            dq = !dq;
            closed = !dq;
            i += 1;
            continue;
        }
        if (ch == '\'' and !dq or ch == '$' and !dq and i + 1 < raw.len and raw[i + 1] == '\'') {
            const from = i + @as(usize, if (ch == '$') 2 else 1);
            const e = if (ch == '$') S.skipDollarQuote(raw, i) else (std.mem.indexOfScalarPos(u8, raw, from, '\'') orelse raw.len) + 1;
            closed = e <= raw.len and raw[e - 1] == '\'' and e - 1 >= from;
            const to = if (closed) e - 1 else raw.len;
            const body = if (ch == '$') S.ansiText(a, raw[from..to]) else raw[from..to];
            if (at_ == null and cur <= to) {
                const n = @min(cur -| from, body.len);
                at_ = o.items.len + n;
                loffs = l.items.len + n;
            }
            o.pushSlice(body);
            on.pushN(false, body.len);
            l.pushSlice(body);
            i = @min(e, raw.len);
            continue;
        }
        const live = !dq or ch == '$' or ch == '`';
        if (live and std.mem.indexOfScalar(u8, "$`*?[]{}()~#^=<>|", ch) != null) tokens = true;
        if (ch == '$' and i + 1 < raw.len and raw[i + 1] == '{') {
            brace = 1;
            o.pushSlice("${");
            on.pushSlice(&.{ true, true });
            l.pushSlice("${");
            if (at_ == null and cur == i + 1) {
                at_ = o.items.len - 1;
                loffs = l.items.len - 1;
            }
            i += 2;
            continue;
        }
        if (ch == '$' and i + 1 < raw.len and raw[i + 1] == '(') {
            // all of it is one thing
            const e = @min(raw.len, S.skipQuotedRaw(raw, i));
            if (at_ == null and cur < e) {
                at_ = o.items.len + (cur - i);
                loffs = l.items.len + (cur - i);
            }
            o.pushSlice(raw[i..e]);
            on.pushN(true, e - i);
            l.pushSlice(raw[i..e]);
            i = e;
            continue;
        }
        o.push(ch);
        on.push(live);
        l.push(ch);
        i += 1;
    }
    const whole = first != null and !tokens;
    return .{
        .text = .{ .s = o.items, .on = on.items },
        .offs = at_ orelse o.items.len,
        .line = l.items,
        .line_offs = loffs orelse l.items.len,
        .string = if (whole) first else null,
        .closed = whole and closed and raw.len > 1,
    };
}

// ===================== the line being worked on =====================
var line = u.Vec(u8).init(u.alloc);
var cs: usize = 0;
var wb: usize = 0;
var we: usize = 0;
var offs: usize = 0;
var orig_line = u.Vec(u8).init(u.alloc);
var orig_cs: usize = 0;

fn insert(s: []const u8, move: bool) void {
    const n = line.items.len;
    line.pushSlice(s);
    std.mem.copyBackwards(u8, line.items[cs + s.len ..], line.items[cs..n]);
    @memcpy(line.items[cs..][0..s.len], s);
    if (move) cs += s.len;
}
fn delete(n0: usize) void {
    const n = @min(n0, line.items.len - cs);
    std.mem.copyForwards(u8, line.items[cs..], line.items[cs + n ..]);
    line.items.len -= n;
}
fn setLine(s: []const u8, at: usize) void {
    line.items.len = 0;
    line.pushSlice(s);
    cs = @min(at, s.len);
}
fn toOriginal() void {
    setLine(orig_line.items, orig_cs);
}
fn publish() void {
    if (!same(L.text_(), line.items) or L.cursor_() != cs) L.change(0, L.text_().len, line.items, cs);
}

// braces that the word is in
var br_beg: ?*M.Brace = null;
var br_end: ?*M.Brace = null;
var last_pre: ?[]const u8 = null;
var last_post: ?[]const u8 = null;
var brp_cs: usize = 0;
var brs_cs: ?usize = null;

// a parameter that is completed
var param_kind: enum { none, plain, brace } = .none;
var param_pre: []const u8 = "";
var param_nested = false;
var quote_open: usize = 0; // " after ${
var quote_close: usize = 0;
var outer: ?struct { wb: usize, we: usize, offs: usize } = null;

/// Is the cursor in the name of a parameter? The name.
fn checkParam(t: Text) ?Text {
    param_kind = .none;
    quote_open = 0;
    quote_close = 0;
    param_nested = false;
    var p: usize = @min(offs, t.s.len);
    while (true) {
        if (t.at(p, '$') and p < offs) break;
        if (p == 0) return null;
        p -= 1;
    }
    while (p > 0 and t.at(p - 1, '$')) p -= 1;
    while (t.at(p + 1, '$') and t.at(p + 2, '$')) p += 2;
    if (p + 1 < t.s.len and (t.s[p + 1] == '(' or t.s[p + 1] == '[' or t.s[p + 1] == '\'')) return null;
    var b = p + 1;
    var br = false;
    if (t.at(b, '{')) {
        var depth: usize = 0;
        for (b..t.s.len) |i| {
            if (t.s[i] == '{') depth += 1;
            if (t.s[i] == '}') {
                depth -= 1;
                if (depth == 0) {
                    if (i + 1 <= offs) return null;
                    break;
                }
            }
        }
        b += 1;
        br = true;
        if (b < t.s.len and t.s[b] == '(') {
            depth = 0;
            const e = for (b..t.s.len) |i| {
                if (t.s[i] == '(') depth += 1;
                if (t.s[i] == ')') {
                    depth -= 1;
                    if (depth == 0) break i + 1;
                }
            } else null;
            if (e == null or e.? > offs) {
                param_kind = .brace;
                return null;
            }
            b = e.?;
        }
        var k = p;
        while (k > 1) {
            k -= 1;
            if (t.at(k, '}')) break;
            if (t.at(k, '{')) {
                param_nested = t.at(k - 1, '$');
                break;
            }
        }
    }
    while (b < t.s.len and std.mem.indexOfScalar(u8, "^=~", t.s[b]) != null) b += 1;
    if (b < t.s.len and (t.s[b] == '#' or t.s[b] == '+')) b += 1;
    var e = b;
    if (br) while (e < t.s.len and t.s[e] == '"') {
        e += 1;
        quote_open += 1;
        b = e;
    };
    if (e < t.s.len) {
        if (std.mem.indexOfScalar(u8, "?*$-!@", t.s[e]) != null) e += 1 else if (std.ascii.isDigit(t.s[e])) {
            while (e < t.s.len and std.ascii.isDigit(t.s[e])) e += 1;
        } else while (e < t.s.len and (S.isNameChar(t.s[e]) or t.s[e] >= 0x80)) e += 1;
    }
    if (offs <= e and offs >= b) {
        if (br) {
            var k = e;
            while (k < t.s.len and t.s[k] == '"') : (k += 1) {
                quote_open -|= 1;
                quote_close += 1;
            }
        }
        param_pre = dup(t.s[0..b]);
        offs -= b;
        wb = cs - offs;
        we = wb + (e - b);
        param_kind = if (br) .brace else .plain;
        return t.part(b, e);
    }
    if (offs > e and e < t.s.len and t.s[e] == ':') {
        param_kind = if (br) .brace else .plain;
    } else param_kind = .none;
    return null;
}

/// What the word is after foo{a, has been taken apart.
fn takeBraces(t0: Text) Text {
    br_beg = null;
    br_end = null;
    last_pre = null;
    last_post = null;
    if (Z.opt(.ignorebraces)) return t0;
    var t = t0;
    var curs = if (Z.opt(.completeinword)) offs else t.s.len;
    var last_beg: ?*M.Brace = null;
    var open: ?usize = null; // of the brace that is being looked at
    var stop: usize = 0;
    var comma = false;
    var firsts: ?usize = null;
    var after: ?usize = null;
    var lastp: ?usize = null;
    var moved = offs;
    const all = t0.s;
    var gone: usize = 0;
    var ends = u.Vec(struct { from: usize, len: usize, str: []const u8 }).init(al());
    var i: usize = 0;
    const push = struct {
        fn f(tt: *Text, from: usize, to: usize, last: *?*M.Brace) void {
            const b = al().create(M.Brace) catch @panic("oom");
            b.* = .{ .str = quote(tt.part(from, to), .back), .pos = @intCast(from), .qpos = @intCast(quote(tt.part(0, from), .back).len) };
            if (last.*) |x| x.next = b else br_beg = b;
            last.* = b;
            tt.* = tt.without(from, to);
        }
    }.f;
    while (i <= t.s.len) {
        if (i == curs) {
            if (open) |from| {
                push(&t, from, stop, &last_beg);
                const n = stop - from;
                gone += n;
                i -= n;
                curs -= n;
                moved -|= n;
                open = null;
            }
        }
        if (i == t.s.len) break;
        if (t.at(i, '$')) {
            if (i + 1 < t.s.len and std.mem.indexOfScalar(u8, "{([", t.s[i + 1]) != null) {
                const e = S.skipQuotedRaw(t.s, i);
                if (e > t.s.len or e <= i + 1 or std.mem.indexOfScalar(u8, "})]", t.s[e - 1]) == null) return t0;
                i = e;
            } else i += 1;
            continue;
        }
        if (t.at(i, '{')) {
            var depth: usize = 0;
            const e = for (i..t.s.len) |k| {
                if (t.at(k, '{')) depth += 1;
                if (t.at(k, '}')) {
                    depth -= 1;
                    if (depth == 0) break k + 1;
                }
            } else null;
            if (e) |x| if (i >= curs or x <= curs) {
                i = x;
                continue;
            };
            if (i >= curs) return giveUp(t0);
            if (open) |from| {
                push(&t, from, stop, &last_beg);
                const n = stop - from;
                gone += n;
                i -= n;
                curs -= n;
                moved -|= n;
            }
            open = i;
            lastp = i + gone;
            stop = i + 1;
        } else if (i < curs) {
            if (t.at(i, '}')) return giveUp(t0);
            if (t.at(i, ',') and open != null) {
                stop = i + 1;
                comma = true;
            }
        } else if (t.at(i, ',')) {
            if (after == null) after = i;
            comma = true;
        } else if (t.at(i, '}') and br_beg != null) {
            const from = after orelse i;
            if (firsts == null) firsts = i + 1 + gone;
            ends.push(.{ .from = from, .len = i + 1 - from, .str = quote(t.part(from, i + 1), .back) });
            after = null;
        }
        i += 1;
    }
    var k = ends.items.len;
    var prev: ?*M.Brace = null;
    while (k > 0) {
        k -= 1;
        const e = ends.items[k];
        const tail = t.part(e.from + e.len, t.s.len);
        const b = al().create(M.Brace) catch @panic("oom");
        b.* = .{ .str = e.str, .pos = @intCast(tail.s.len), .qpos = @intCast(quote(tail, .back).len) };
        if (prev) |x| x.next = b else br_end = b;
        b.prev = prev;
        prev = b;
        t = t.without(e.from, e.from + e.len);
    }
    if (comma) {
        if (lastp) |x| last_pre = dup(all[0..@min(x, all.len)]);
        if (firsts) |x| last_post = dup(all[@min(x, all.len)..]);
    }
    offs = moved;
    return t;
}
fn giveUp(t: Text) Text {
    br_beg = null;
    br_end = null;
    return t;
}
fn braceCount(first: ?*M.Brace) usize {
    var n: usize = 0;
    var b = first;
    while (b) |x| : (b = x.next) n += 1;
    return n;
}

// ===================== the parameters of completion functions =====================
pub var active = false; // a completion function runs
const names = [_][]const u8{ "words", "redirections", "CURRENT", "PREFIX", "SUFFIX", "IPREFIX", "ISUFFIX", "QIPREFIX", "QISUFFIX" };
pub fn get(name: []const u8) []const u8 {
    return S.getVar(name) orelse "";
}
pub fn put(name: []const u8, val: []const u8) void {
    _ = S.setVar(name, val);
}
pub fn wordList() Args {
    return (S.vars.get("words") orelse return &.{}).arr.?.vals.items;
}
pub fn putWords(list: Args) void {
    // (they may be parts of what is there now)
    const a = al();
    const copy = a.alloc([]const u8, list.len) catch return;
    for (list, copy) |x, *y| y.* = a.dupe(u8, x) catch return;
    S.setArrayVar("words", copy);
}
pub fn current() i64 {
    return S.parseInt(get("CURRENT")) orelse 0;
}
pub fn state(key: []const u8) []const u8 {
    return stateOpt(key) orelse "";
}
fn stateOpt(key: []const u8) ?[]const u8 {
    const ar = (S.vars.get("compstate") orelse return null).arr orelse return null;
    return ar.vals.items[S.arrFind(ar, key) orelse return null];
}
pub fn putState(key: []const u8, val: []const u8) void {
    const v = S.vars.getPtr("compstate") orelse return;
    S.arrPut(v.arr orelse return, key, val);
}
fn dropState(key: []const u8) void {
    const v = S.vars.getPtr("compstate") orelse return;
    S.arrDel(v.arr orelse return, key);
}

pub var stale = false; // $compstate does not say yet what has been found
/// Before a function looks at $compstate.
pub fn freshen() void {
    if (!stale) return;
    stale = false;
    if (S.vars.get("compstate") == null) return;
    _ = settle();
    var b: [24]u8 = undefined;
    const num = struct {
        fn f(buf: []u8, n: usize) []const u8 {
            return u.bufPrint(buf, "{d}", .{n}) catch "0";
        }
    }.f;
    putState("nmatches", num(&b, nmatches));
    putState("ignored", num(&b, ignored));
    putState("list_lines", num(&b, T.lines(groups, only_expl)));
    const c = commonText();
    putState("unambiguous", c.text);
    putState("unambiguous_cursor", num(&b, c.cursor + 1));
    putState("unambiguous_positions", c.positions);
    putState("insert_positions", c.inserted);
    if (exact_text) |x| putState("exact_string", x);
}

pub const Saved = struct { on: bool = false, vals: [names.len]?[]const u8 = @splat(null), lists: [2]?[]const []const u8 = @splat(null), quotes: []const Quote = &.{}, quote: ?[]const u8 = null, quoting: ?[]const u8 = null, restore: []const u8 = "", auto_quote: ?[]const u8 = null };
/// Functions get these parameters back as they were, unless they ask to keep them.
pub fn save() Saved {
    if (!active) return .{};
    var s = Saved{ .on = true, .quotes = quotes, .quote = if (stateOpt("quote")) |x| dup(x) else null, .quoting = if (stateOpt("quoting")) |x| dup(x) else null, .restore = dup(state("restore")), .auto_quote = auto_quote };
    for (names, 0..) |n, i| {
        const v = S.vars.get(n) orelse continue;
        if (v.arr) |ar| {
            if (i > 1) continue;
            const copy = al().alloc([]const u8, ar.vals.items.len) catch return .{};
            for (ar.vals.items, copy) |x, *y| y.* = dup(x);
            s.lists[i] = copy;
        } else s.vals[i] = dup(v.val);
    }
    putState("restore", "auto");
    return s;
}
pub fn restore(s: Saved) void {
    if (!s.on) return;
    if (same(state("restore"), "auto")) {
        for (s.lists, names[0..2]) |l, n| if (l) |x| S.setArrayVar(n, x);
        for (s.vals, names) |v, n| if (v) |x| if (!same(get(n), x) or S.vars.get(n) == null) {
            put(n, x);
        };
        quotes = s.quotes;
        auto_quote = s.auto_quote;
        if (s.quote) |x| putState("quote", x) else dropState("quote");
        if (s.quoting) |x| putState("quoting", x) else dropState("quoting");
    }
    putState("restore", s.restore);
}

// ===================== matches =====================
pub const F_FILE = 1;
pub const F_REMOVE = 2;
pub const F_NOLIST = 4;
pub const F_DISPLINE = 8;
pub const F_ISPAR = 16;
pub const F_PACKED = 32;
pub const F_ROWS = 64;
pub const F_MULT = 128;
pub const F_FMULT = 256;
pub const F_ALL = 512;
pub const F_DUMMY = 1024;
pub const F_HIDE = 2048;
pub const F_PARBR = 4096;
pub const F_PARNEST = 8192;
pub const F_NOSPACE = 16384;
pub const Match = struct {
    str: []const u8 = "",
    orig: []const u8 = "",
    ipre: ?[]const u8 = null,
    isuf: ?[]const u8 = null,
    ppre: ?[]const u8 = null,
    psuf: ?[]const u8 = null,
    prpre: ?[]const u8 = null,
    pre: ?[]const u8 = null,
    suf: ?[]const u8 = null,
    disp: ?[]const u8 = null,
    auto_quote: ?[]const u8 = null,
    rems: ?[]const u8 = null,
    remf: ?[]const u8 = null,
    flags: u32 = 0,
    brpl: []const i32 = &.{},
    brsl: []const i32 = &.{},
    qipl: usize = 0,
    qisl: usize = 0,
    num: usize = 0,
    mode: u32 = 0, // of the file itself
    kind: u8 = 0,
    fmode: u32 = 0, // of what a link points to
    fkind: u8 = 0,
    key: []const u8 = "", // to sort them
};
pub const Expl = struct { str: []const u8, count: usize = 0, always: bool = false };
pub const G_NOSORT = 1;
pub const G_UNIQALL = 2;
pub const G_UNIQCON = 4;
pub const G_MATSORT = 8;
pub const G_NUMSORT = 16;
pub const G_REVSORT = 32;
pub const Group = struct {
    name: []const u8,
    flags: u8,
    all: u.Vec(*Match),
    expls: u.Vec(*Expl),
    list: []*Match = &.{},
    fresh: bool = true,
};
pub var groups: []*Group = &.{};
var group: *Group = undefined;
var old_groups: []*Group = &.{};
pub var flat: []*Match = &.{}; // all of them, in their order

var nmatches: usize = 0;
var smatches: usize = 0;
var diffmatches = false;
var nmessages: usize = 0;
var ignored: usize = 0;
var added: usize = 0;
var line_parts: ?*M.Part = null;
var first_exact: enum { none, one, many } = .none;
var exact_match: ?*Match = null;
var exact_text: ?[]const u8 = null;
var expl: ?*Expl = null;
var has_matched = false;
var has_unmatched = false;
var len_changed = false;
var has_all = false;
var has_pattern = false;
var unquoted_match = false;
var min_len: usize = 0;
var orig_pre: usize = 0;
var orig_suf: usize = 0;

pub fn beginGroup(name: []const u8, flags: u8) void {
    for (groups) |g| if (g.flags == flags and same(g.name, name)) {
        group = g;
        return;
    };
    const g = al().create(Group) catch @panic("oom");
    g.* = .{ .name = dup(name), .flags = flags, .all = u.Vec(*Match).init(al()), .expls = u.Vec(*Expl).init(al()) };
    groups = std.mem.concat(al(), *Group, &.{ groups, &.{g} }) catch @panic("oom");
    group = g;
}
fn addExpl(e: *Expl, always: bool) void {
    stale = true;
    for (group.expls.items) |x| if (same(x.str, e.str)) {
        x.count += e.count;
        if (always) {
            x.always = true;
            nmessages += 1;
        }
        return;
    };
    group.expls.push(e);
    if (always) nmessages += 1;
}

fn opt(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return same(a.?, b.?);
}
fn equal(a: *const Match, b: *const Match) bool {
    return same(a.str, b.str) and opt(a.ipre, b.ipre) and opt(a.pre, b.pre) and opt(a.ppre, b.ppre) and opt(a.psuf, b.psuf) and opt(a.suf, b.suf);
}
fn before_(flags: u8, a: *Match, b: *Match) bool {
    return order(flags, a, b) == .lt;
}
fn order(flags: u8, a: *Match, b: *Match) std.math.Order {
    var x = a.str;
    var y = b.str;
    if (flags & G_MATSORT == 0 and (a.disp != null or b.disp != null)) {
        if (a.disp == null) return .gt;
        if (b.disp == null) return .lt;
        const la = a.flags & F_DISPLINE != 0;
        if (la != (b.flags & F_DISPLINE != 0)) return if (la) .lt else .gt;
        x = a.disp.?;
        y = b.disp.?;
    } else {
        x = a.key;
        y = b.key;
    }
    const o = G.compareNames(x, y, flags & G_NUMSORT != 0 or Z.opt(.numericglobsort));
    return if (flags & G_REVSORT != 0) o.invert() else o;
}
fn settleGroup(g: *Group) void {
    const a = al();
    const list = a.dupe(*Match, g.all.items) catch return;
    g.fresh = false;
    for (list) |m| {
        m.flags &= ~@as(u32, F_MULT | F_FMULT);
        m.key = if (std.mem.indexOfScalar(u8, m.str, '\\') == null) m.str else unslash(m.str);
    }
    const twice = struct {
        /// Take away equal ones that follow each other, mark those that look the same.
        fn f(l: []*Match) []*Match {
            var n: usize = 0;
            var i: usize = 0;
            while (i < l.len) {
                l[n] = l[i];
                n += 1;
                const m = l[i];
                i += 1;
                while (i < l.len and equal(m, l[i])) i += 1;
                var k = i;
                while (k < l.len and m.disp == null and l[k].disp == null and same(m.str, l[k].str)) : (k += 1) {
                    l[k].flags |= F_MULT;
                    m.flags |= F_FMULT;
                }
            }
            return l[0..n];
        }
    }.f;
    if (g.flags & G_NOSORT == 0) {
        std.mem.sort(*Match, list, g.flags, before_);
        g.list = if (g.flags & G_UNIQCON == 0) twice(list) else list;
        return;
    }
    if (g.flags & (G_UNIQALL | G_UNIQCON) == 0) {
        var seen: std.StringHashMapUnmanaged(*Match) = .{};
        var n: usize = 0;
        for (list) |m| {
            if (seen.get(m.str)) |x| {
                if (equal(x, m)) continue;
                if (x.disp == null and m.disp == null) {
                    m.flags |= F_MULT;
                    x.flags |= F_FMULT;
                }
            } else seen.put(a, m.str, m) catch {};
            list[n] = m;
            n += 1;
        }
        g.list = list[0..n];
    } else g.list = if (g.flags & G_UNIQCON == 0) twice(list) else list;
}
/// Sort all the groups and number the matches. Is there none?
fn settle() bool {
    nmatches = 0;
    smatches = 0;
    diffmatches = false;
    var o = u.Vec(*Match).init(al());
    for (groups) |g| {
        if (g.fresh) settleGroup(g);
        nmatches += g.list.len;
        if (g.list.len > 1) diffmatches = true;
        for (g.list) |m| {
            if (m.flags & (F_NOLIST | F_MULT) == 0) smatches += 1;
            if (o.items.len > 0 and !equal(o.items[0], m)) diffmatches = true;
            o.push(m);
            m.num = o.items.len;
        }
    }
    flat = o.items;
    return added == 0;
}

const Common = struct { text: []const u8 = "", cursor: usize = 0, positions: []const u8 = "", inserted: []const u8 = "" };
var common_cache: Common = .{};
var common_for: ?usize = null;
fn commonText() Common {
    if (common_for == added) return common_cache;
    common_for = added;
    common_cache = .{};
    if (added == 0 or line_parts == null) return common_cache;
    var at = u.Vec(usize).init(al());
    const x = partsText(line_parts.?, 0, &at);
    common_cache.text = x.text;
    common_cache.cursor = x.cursor;
    common_cache.positions = positionText(at.items);
    at.items.len = 0;
    const keep_line = dup(line.items);
    const keep_cs = cs;
    setLine(orig_line.items, orig_cs);
    cs = @min(wb, line.items.len);
    delete(we -| wb);
    _ = partsText(line_parts.?, 2, &at);
    setLine(keep_line, keep_cs);
    common_cache.inserted = positionText(at.items);
    return common_cache;
}
fn positionText(list: []const usize) []const u8 {
    var o = u.Vec(u8).init(al());
    for (list, 0..) |x, i| o.pushSlice(fmt("{s}{d}", .{ if (i > 0) ":" else "", x }));
    return o.items;
}

fn cutParts(l0: *M.Part) *M.Part {
    if (!has_matched) {
        M.setLengths(l0, false);
        return l0;
    }
    const l = M.copyParts(l0, false).?;
    var e: ?*M.Part = l;
    var q: ?*M.Part = null;
    var p: ?*M.Part = l;
    while (p) |x| : (p = x.next) {
        if (x.orig != null or x.olen != 0 or x.flags & M.F_NEW == 0) e = x.next;
        if (x.suffix == null and (x.wlen != 0 or x.llen != 0 or x.prefix != null)) q = x;
    }
    if (e == null) if (q) |x| if (x.orig == null and x.olen == 0 and x.flags & M.F_MISS != 0 and (x.flags & M.F_MATCHED == 0 or x.prefix == null and x.suffix == null) and (if (x.word != null) x.wlen else x.llen) < 3) {
        x.word = null;
        x.line = null;
        x.wlen = 0;
        x.llen = 0;
    };
    while (e) |x| {
        if (x.flags & M.F_MISS != 0) break;
        e = x.next;
    }
    var done = false;
    cutting: {
        const first = e orelse break :cutting;
        p = first.next;
        while (p) |x| : (p = x.next) if (x.flags & M.F_MISS != 0) break;
        if (p == null) break :cutting;
        var sum: i32 = 0;
        var max: i32 = 0;
        var best: ?*M.Part = null;
        p = first;
        while (p) |x| : (p = x.next) {
            if (x.flags & M.F_MISS == 0) sum += x.max else {
                const n = M.lengthOf(x);
                const mid = (x.max + x.min) >> 1;
                if (n > 2 and n > mid) sum += n - (x.max - n) else if (n < x.min) sum -= (mid - n) << @intFromBool(n < 2);
            }
            if (sum > max) {
                max = sum;
                best = x;
            }
        }
        var end = first;
        if (best) |x| end = x else {
            M.setLengths(l, false);
            done = true;
            var len: i32 = 0;
            p = first;
            while (p) |x| : (p = x.next) len += x.min;
            if (len > (min_len << 1) / 3) break :cutting;
        }
        end.line = null;
        end.word = null;
        end.llen = 0;
        end.wlen = 0;
        end.olen = 0;
        end.next = null;
    }
    // parts that were made up are of no use if nothing is missing
    var miss = false;
    var made: ?*M.Part = null;
    var in_suffix = false;
    p = l;
    while (p) |x| : (p = x.next) {
        if (x.flags & (M.F_MISS | M.F_DIFF) != 0) miss = true;
        for ([2]?*M.Part{ x.prefix, x.suffix }, 0..) |sub, k| {
            var s = sub;
            while (s) |y| : (s = y.next) if (y.flags & M.F_JOIN != 0) {
                made = x;
                in_suffix = k == 1;
                break;
            };
        }
    }
    if (made) |x| if (!miss or M.lengthOf(x) == x.min) {
        p = if (in_suffix) x.suffix else x.prefix;
        while (p) |y| : (p = y.next) {
            if (y.next == null or y.next.?.flags & M.F_JOIN != 0) {
                y.next = null;
                break;
            }
        }
    };
    if (!done) M.setLengths(l, false);
    return l;
}

/// The text that matches have in common. `how` 1: put it into the line; 2: only the positions there.
fn partsText(l0: *M.Part, how: u2, positions: ?*u.Vec(usize)) struct { text: []const u8, cursor: usize } {
    const start = cs;
    const into = how != 0;
    const base: usize = if (into) 0 else start; // positions count from here
    var brp: ?*M.Brace = null;
    var brs: ?*M.Brace = null;
    var cbr: ?usize = null;
    if (into) {
        var olen: i32 = @intCast(we - wb);
        brp = br_beg;
        var b = br_beg;
        while (b) |x| : (b = x.next) {
            x.curpos = if (unquoted_match) x.pos else x.qpos;
            olen -= @intCast(x.str.len);
        }
        b = br_end;
        while (b) |x| : (b = x.next) {
            olen -= @intCast(x.str.len);
            brs = x;
        }
        b = br_end;
        while (b) |x| : (b = x.next) x.curpos = olen - (if (unquoted_match) x.pos else x.qpos);
        while (brp) |x| {
            if (x.curpos > 0) break;
            insert(x.str, true);
            brp = x.next;
        }
        while (brs) |x| {
            if (x.curpos > 0) break;
            if (cbr == null) cbr = cs;
            insert(x.str, true);
            brs = x.prev;
        }
    }
    const note = struct {
        fn f(at: ?*u.Vec(usize), n: usize) void {
            const v = at orelse return;
            if (v.items.len == 0 or v.items[v.items.len - 1] != n) v.push(n);
        }
    }.f;
    var li: i32 = 0;
    var pcs: usize = cs;
    var scs: usize = cs;
    var pm: ?usize = null;
    var pmax: i32 = -1;
    var pmm = false;
    var pma = false;
    var sm: ?usize = null;
    var smax: i32 = -1;
    var smm = false;
    var sma = false;
    var d: ?usize = null;
    var dm = false;
    var mid: ?usize = null;
    const begins = struct {
        fn f(b: *?*M.Brace, li_: i32, p: *usize, s: *usize, base_: usize) void {
            while (b.*) |x| {
                if (li_ < x.curpos) return;
                const at = cs;
                cs = base_ - @as(usize, @intCast(@min(li_ - x.curpos, @as(i32, @intCast(base_)))));
                insert(x.str, true);
                cs = at + x.str.len;
                p.* += x.str.len;
                s.* += x.str.len;
                b.* = x.next;
            }
        }
    }.f;
    const endings = struct {
        fn f(b: *?*M.Brace, li_: i32, p: *usize, base_: usize, first: *?usize) void {
            while (b.*) |x| {
                if (li_ < x.curpos) return;
                const at = cs;
                cs = base_ - @as(usize, @intCast(@min(li_ - x.curpos, @as(i32, @intCast(base_)))));
                if (first.* == null) first.* = cs;
                insert(x.str, true);
                cs = at + x.str.len;
                p.* += x.str.len;
                b.* = x.prev;
            }
        }
    }.f;
    var next: ?*M.Part = cutParts(l0);
    while (next) |l| : (next = l.next) {
        const matched = l.flags & M.F_MATCHED != 0;
        if (l.olen != 0 and l.flags & M.F_SUF == 0 and l.prefix == null) {
            insert(M.cut(l.orig, l.olen), true);
            pcs = cs;
        } else {
            var sub = l.prefix;
            while (sub) |s| : (sub = s.next) {
                pcs = cs + @as(usize, @intCast(@max(s.llen, 0)));
                insert(if (s.flags & M.F_LINE != 0) M.cut(s.line, s.llen) else M.cut(s.word, s.wlen), true);
                scs = cs;
                if (s.flags & M.F_DIFF != 0 and (!dm or s.flags & M.F_MATCHED != 0)) {
                    d = cs;
                    dm = s.flags & M.F_MATCHED != 0;
                    note(positions, cs - base);
                }
                li += s.llen;
            }
        }
        if (into) begins(&brp, li, &pcs, &scs, @min(pcs, cs));
        if (l.flags & M.F_MISS != 0 and l.flags & M.F_SUF == 0) {
            note(positions, cs - base);
            if ((pmax <= l.max - l.min or pma and l.max != l.min) and (!pmm or matched) or matched and !pmm) {
                pm = cs;
                pmax = l.max - l.min;
                pmm = matched;
                pma = (l.prefix != null or l.suffix != null) and l.min == M.lengthOf(l);
            }
        }
        if (into) endings(&brs, li, &pcs, @min(scs, cs), &cbr);
        pcs = cs;
        insert(if (l.flags & M.F_LINE != 0) M.cut(l.line, l.llen) else M.cut(l.word, l.wlen), true);
        scs = cs;
        if (into) {
            li += l.llen;
            begins(&brp, li, &pcs, &scs, @min(cs, pcs + @as(usize, @intCast(@max(l.llen, 0)))));
        }
        if (l.flags & M.F_MISS != 0) {
            if (l.flags & M.F_MID != 0) mid = cs else if (l.flags & M.F_SUF != 0) {
                note(positions, cs - base);
                if ((smax <= l.min - l.max or sma and l.max != l.min) and (!smm or matched) or matched and !smm) {
                    sm = cs;
                    smax = l.min - l.max;
                    smm = matched;
                    sma = (l.prefix != null or l.suffix != null) and l.min == M.lengthOf(l);
                }
            }
        }
        if (into) endings(&brs, li, &pcs, @min(scs, cs), &cbr);
        if (l.olen != 0 and l.flags & M.F_SUF != 0 and l.suffix == null) {
            insert(M.cut(l.orig, l.olen), true);
            if (into) {
                li += l.olen;
                begins(&brp, li, &pcs, &scs, cs);
                endings(&brs, li, &pcs, cs, &cbr);
            }
        } else {
            var j: ?usize = null;
            var js: *M.Part = undefined;
            var i: usize = 0;
            var sub = l.suffix;
            while (sub) |s| : (sub = s.next) {
                if (j == null and s.flags & M.F_DIFF != 0) {
                    j = i;
                    js = s;
                }
                const t = if (s.flags & M.F_LINE != 0) M.cut(s.line, s.llen) else M.cut(s.word, s.wlen);
                insert(t, false);
                i += t.len;
                if (into) li += s.llen;
            }
            cs += i;
            if (into) {
                begins(&brp, li, &pcs, &scs, cs);
                endings(&brs, li, &pcs, cs, &cbr);
            }
            if (j) |x| if (!dm or js.flags & M.F_MATCHED != 0) {
                d = cs - x;
                dm = js.flags & M.F_MATCHED != 0;
                note(positions, cs - x - base);
            };
        }
    }
    note(positions, cs - base);
    if (into) {
        const at = cs;
        while (brp) |x| : (brp = x.next) insert(x.str, true);
        while (brs) |x| : (brs = x.prev) {
            if (cbr == null) cbr = cs;
            insert(x.str, true);
        }
        const more = cs - at;
        for ([_]*?usize{ &mid, &pm, &sm, &d }) |v| if (v.*) |x| if (x >= at) {
            v.* = x + more;
        };
        if (positions) |v| for (v.items) |*x| if (x.* + base >= at) {
            x.* += more;
        };
    }
    const ncs = mid orelse cbr orelse pm orelse sm orelse d orelse cs;
    if (how == 1) {
        last_end = cs;
        cs = ncs;
        return .{ .text = "", .cursor = 0 };
    }
    const text = dup(line.items[start..cs]);
    cs = start;
    delete(text.len);
    return .{ .text = text, .cursor = ncs - start };
}
var last_end: usize = 0;

// ===================== compadd =====================
pub fn warn(name: []const u8, comptime f: []const u8, args: anytype) u8 {
    return C.warn(name, f, args);
}
pub fn inFunction(name: []const u8) bool {
    if (!active) _ = warn(name, "can only be called from completion function", .{});
    return active;
}
/// The words of an array, or of (a b c).
pub fn userList(name: []const u8) ?Args {
    if (name.len > 0 and name[0] == '(') {
        var o = u.Vec([]const u8).init(al());
        var w = u.Vec(u8).init(al());
        var i: usize = 1;
        var any = false;
        while (i < name.len) : (i += 1) {
            const ch = name[i];
            if (ch == '\\' and i + 1 < name.len) {
                i += 1;
                w.push(name[i]);
                any = true;
            } else if (ch == ',' or ch == ' ' or ch == '\t' or ch == '\n' or ch == ')') {
                if (any) o.push(dup(w.items));
                w.items.len = 0;
                any = false;
                if (ch == ')') return if (o.items.len > 0) o.items else null;
            } else {
                w.push(ch);
                any = true;
            }
        }
        return null;
    }
    return dataList(name, false);
}
pub fn dataList(name: []const u8, keys: bool) ?Args {
    if (std.mem.indexOfScalar(u8, name, '[') != null) return S.expandWords(al(), &.{cat(&.{ "\"${(@)", name, "}\"" })}, false) catch null;
    const v = Z.fetch(al(), name);
    if (!v.set) return null;
    if (!v.arr) return al().dupe([]const u8, &.{v.s}) catch null;
    // a function may change it while the matches are in use
    const list = if (keys and v.keys != null) v.keys.? else v.list;
    const o = al().alloc([]const u8, list.len) catch return null;
    for (list, o) |x, *y| y.* = dup(x);
    return o;
}
pub fn putList(name: []const u8, list: Args) void {
    _ = Z.setList(al(), name, list);
}

const Add = struct {
    ipre: ?[]const u8 = null,
    isuf: ?[]const u8 = null,
    ppre: ?[]const u8 = null,
    psuf: ?[]const u8 = null,
    prpre: ?[]const u8 = null,
    pre: ?[]const u8 = null,
    suf: ?[]const u8 = null,
    group: ?[]const u8 = null,
    rems: ?[]const u8 = null,
    remf: ?[]const u8 = null,
    disp: ?[]const u8 = null,
    ign: ?[]const u8 = null,
    exp: ?[]const u8 = null,
    mesg: ?[]const u8 = null,
    apar: ?[]const u8 = null,
    opar: ?[]const u8 = null,
    dpar: u.Vec([]const u8),
    match: M.Matchers = &.{},
    flags: u32 = 0,
    gflags: u8 = 0,
    quoted: bool = false,
    all: bool = false,
    arrays: bool = false,
    keys: bool = false,
    matching: bool = true,
    dummies: ?i64 = null,
};
fn ordering(arg: []const u8, flags: ?*u8) bool {
    var it = std.mem.splitScalar(u8, arg, ',');
    var fl: u8 = 0;
    while (it.next()) |x| {
        const known = [_]struct { []const u8, usize, u8 }{ .{ "nosort", 2, G_NOSORT }, .{ "match", 3, G_MATSORT }, .{ "numeric", 3, G_NUMSORT }, .{ "reverse", 3, G_REVSORT } };
        for (known) |k| {
            if (x.len >= k[1] and starts(u8, k[0], x)) {
                fl |= k[2];
                break;
            }
        } else {
            if (flags) |f| f.* |= G_MATSORT;
            return false;
        }
    }
    if (flags) |f| f.* |= fl;
    return true;
}
pub fn compadd(_: Allocator, name: []const u8, args: Args) u8 {
    if (!inFunction(name)) return 1;
    var d = Add{ .dpar = u.Vec([]const u8).init(al()) };
    var spec = u.Vec(u8).init(al());
    var have_order = false;
    var i: usize = 0;
    words: while (i < args.len and args[i].len > 0 and args[i][0] == '-') : (i += 1) {
        const w = args[i];
        if (w.len == 1) {
            i += 1;
            break;
        }
        var k: usize = 1;
        while (k < w.len) : (k += 1) {
            var to: ?*?[]const u8 = null;
            var mspec: ?[]const u8 = null;
            var dpar: ?[]const u8 = null;
            var what: []const u8 = "string";
            switch (w[k]) {
                'q' => d.flags |= F_REMOVE,
                'Q' => d.quoted = true,
                'C' => d.all = true,
                'f' => d.flags |= F_FILE,
                'e' => d.flags |= F_ISPAR,
                'a' => d.arrays = true,
                'k' => {
                    d.arrays = true;
                    d.keys = true;
                },
                'n' => d.flags |= F_NOLIST,
                'U' => d.matching = false,
                'l' => d.flags |= F_DISPLINE,
                '1' => if (d.gflags & G_UNIQCON == 0) {
                    d.gflags |= G_UNIQALL;
                },
                '2' => if (d.gflags & G_UNIQALL == 0) {
                    d.gflags |= G_UNIQCON;
                },
                'F' => to = &d.ign,
                'P' => to = &d.pre,
                'S' => to = &d.suf,
                'J', 'V' => {
                    if (w[k] == 'V' and d.group == null) d.gflags |= G_NOSORT;
                    to = &d.group;
                    what = "group name";
                },
                'i' => to = &d.ipre,
                'I' => to = &d.isuf,
                'p' => to = &d.ppre,
                's' => to = &d.psuf,
                'W' => to = &d.prpre,
                'M' => {
                    to = &mspec;
                    what = "matching specification";
                },
                'X' => to = &d.exp,
                'x' => to = &d.mesg,
                'r' => {
                    d.flags |= F_REMOVE;
                    to = &d.rems;
                },
                'R' => {
                    d.flags |= F_REMOVE;
                    to = &d.remf;
                    what = "function name";
                },
                'A' => to = &d.apar,
                'O' => to = &d.opar,
                'D' => to = &dpar,
                'd' => to = &d.disp,
                'o' => {
                    const f = if (have_order) null else &d.gflags;
                    have_order = true;
                    if (k + 1 < w.len) {
                        if (ordering(w[k + 1 ..], f)) break;
                    } else if (i + 1 < args.len) {
                        if (ordering(args[i + 1], f)) i += 1;
                    } else if (f) |x| x.* |= G_MATSORT;
                    continue;
                },
                'E' => {
                    const t = if (k + 1 < w.len) w[k + 1 ..] else if (i + 1 < args.len) blk: {
                        i += 1;
                        break :blk args[i];
                    } else return warn(name, "number expected after -{c}", .{w[k]});
                    d.dummies = S.parseInt(t) orelse 0;
                    if (d.dummies.? < 0) return warn(name, "invalid number: {d}", .{d.dummies.?});
                    break;
                },
                '-' => {
                    i += 1;
                    break :words;
                },
                else => return warn(name, "bad option: -{c}", .{w[k]}),
            }
            const v = to orelse continue;
            if (w[k] == 'A' or w[k] == 'O' or w[k] == 'D' or w[k] == 'd') what = "parameter name";
            const opt_ch = w[k];
            const t = if (k + 1 < w.len) w[k + 1 ..] else if (i + 1 < args.len) blk: {
                i += 1;
                break :blk args[i];
            } else return warn(name, "{s} expected after -{c}", .{ what, opt_ch });
            if (v.* == null) v.* = dup(t);
            if (mspec) |m| {
                if (spec.items.len > 0) spec.push(' ');
                spec.pushSlice(m);
            }
            if (dpar) |x| d.dpar.push(x);
            break;
        }
    }
    M.al = al();
    if (spec.items.len > 0) {
        var err: []const u8 = "";
        d.match = M.parse(spec.items, &err) orelse return warn(name, "{s}", .{err});
    }
    const rest = args[@min(i, args.len)..];
    if (rest.len == 0 and d.group == null and d.mesg == null and !(d.gflags & (G_NOSORT | G_UNIQALL | G_UNIQCON) != 0 or d.all) and d.dummies == null) return 1;
    return addMatches(&d, rest);
}

fn addMatches(d: *Add, args: Args) u8 {
    const had = added;
    if (d.dummies != null) d.gflags = (d.gflags | G_NOSORT | G_UNIQCON) & ~@as(u8, G_UNIQALL);
    if (d.group) |g| beginGroup(g, d.gflags) else beginGroup("default", 0);
    expl = null;
    const plain = d.apar == null and d.opar == null and d.dpar.items.len == 0;
    if (d.mesg orelse d.exp) |t| {
        const e = al().create(Expl) catch return 1;
        e.* = .{ .str = dup(t), .always = d.mesg != null };
        expl = e;
        if (d.mesg != null and plain) addExpl(e, true);
    }
    if (args.len == 0 and d.dummies == null and !d.all) return 1;
    var b = br_beg;
    while (b) |x| : (b = x.next) x.curpos = if (d.quoted) x.pos else x.qpos;
    b = br_end;
    while (b) |x| : (b = x.next) x.curpos = if (d.quoted) x.pos else x.qpos;
    if (d.flags & F_ISPAR != 0) d.flags |= param_flags;
    const outer_string = instring;
    const outer_auto = auto_quote;
    defer {
        instring = outer_string;
        auto_quote = outer_auto;
    }
    const cq = state("quote");
    instring = null;
    auto_quote = null;
    if (cq.len > 0) {
        instring = switch (cq[0]) {
            '\'' => .single,
            '"' => .double,
            '$' => .dollars,
            else => null,
        };
        auto_quote = if (cq[0] == '`') "" else multiQuote(if (cq[0] == '$') cq[1..] else cq, true);
    }
    const qipre = dup(get("QIPREFIX"));
    const qisuf = dup(get("QISUFFIX"));
    const use_exact = same(state("exact"), "accept");
    if (plain) if (d.matching) {
        has_matched = true;
    } else {
        has_unmatched = true;
    };
    var alist = u.Vec([]const u8).init(al());
    var olist = u.Vec([]const u8).init(al());
    const DList = struct { name: []const u8, from: Args, at: usize = 0, to: u.Vec([]const u8) };
    var dlists = u.Vec(DList).init(al());
    for (d.dpar.items) |n| if (dataList(n, false)) |l| if (l.len > 0) dlists.push(.{ .name = n, .from = l, .to = u.Vec([]const u8).init(al()) });
    const depth = M.stack.items.len;
    defer M.stack.items.len = depth;
    if (d.match.len > 0) {
        M.stack.push(d.match);
        M.addCommon(d.match);
    }
    if (added > 0) M.updateCommon();
    // what is ignored: endings, and patterns
    var ends = u.Vec([]const u8).init(al());
    var pats = u.Vec(G.Pattern).init(al());
    if (d.ign) |n| if (userList(n)) |l| for (l) |x| {
        if (x.len > 2 and (starts(u8, x, "?*") or starts(u8, x, "*?")) and std.mem.indexOfAny(u8, x[2..], "*?[]()|<>^~#\\") == null) ends.push(x[2..]) else pats.push(G.Pattern.init(al(), x));
    };
    var disp: ?Args = if (d.disp) |n| userList(n) else null;
    var disp_at: usize = 0;
    var lpre: []const u8 = "";
    var lsuf: []const u8 = "";
    var ipre = d.ipre;
    var isuf = d.isuf;
    if (d.matching) {
        const lipre = dup(get("IPREFIX"));
        const lisuf = dup(get("ISUFFIX"));
        lpre = dup(get("PREFIX"));
        lsuf = dup(get("SUFFIX"));
        if (lpre.len + qipre.len + lipre.len != orig_pre or lsuf.len + qisuf.len + lisuf.len != orig_suf) len_changed = true;
        if (d.pre) |p| if (p.len > 0) {
            var n: usize = 0;
            while (n < p.len and n < lpre.len and p[n] == lpre[n]) n += 1;
            if (n == p.len or n == lpre.len) lpre = lpre[n..];
        };
        ipre = if (ipre) |x| cat(&.{ lipre, x }) else lipre;
        isuf = if (isuf) |x| cat(&.{ lisuf, x }) else lisuf;
    }
    const given_ppre = d.ppre;
    if (d.ppre) |x| d.ppre = if (d.flags & F_FILE != 0) tildeQuote(x, d.quoted) else multiQuote(x, d.quoted);
    if (d.psuf) |x| d.psuf = multiQuote(x, d.quoted);
    var pline: ?*M.Part = null;
    var sline: ?*M.Part = null;
    var bpl = br_beg;
    var bsl = br_end;
    var bcp: i32 = 0;
    var bcs: i32 = 0;
    var bpadd: i32 = 0;
    var bsadd: i32 = 0;
    var pattern: ?G.Pattern = null;
    var none = false;
    const pat_match = state("pattern_match");
    if (d.matching) {
        var globflag: []const u8 = "";
        if (pat_match.len > 0 and d.ppre != null and starts(u8, lpre, "(#")) if (std.mem.indexOfScalar(u8, lpre, ')')) |e| {
            globflag = lpre[0 .. e + 1];
            lpre = lpre[e + 1 ..];
        };
        if (d.ppre) |s| {
            if (M.matchStr(lpre, s, &bpl, 0, null, false, .top, true)) |ml| {
                if (M.subs) |x| {
                    const t = M.part(null, 0, null, 0, null, 0, 0);
                    t.prefix = x;
                    if (M.last_part) |q| q.next = t else M.parts = t;
                }
                pline = M.parts;
                lpre = lpre[@intCast(ml)..];
                bcp = ml;
                bpadd = @as(i32, @intCast(s.len)) - ml;
            } else {
                if (lpre.len <= s.len and starts(u8, s, lpre)) lpre = "" else if (lpre.len > s.len and starts(u8, lpre, s)) lpre = lpre[s.len..] else none = true;
                bcp = @intCast(s.len);
            }
        }
        if (d.psuf) |s| {
            if (M.matchStr(lsuf, s, &bsl, 0, null, true, .top, true)) |ml| {
                if (M.subs) |x| {
                    const t = M.part(null, 0, null, 0, null, 0, M.F_SUF);
                    t.suffix = x;
                    if (M.last_part) |q| q.next = t else M.parts = t;
                }
                sline = M.reversed(M.parts);
                lsuf = lsuf[0 .. lsuf.len - @as(usize, @intCast(ml))];
                bcs = ml;
                bsadd = @as(i32, @intCast(s.len)) - ml;
            } else {
                if (lsuf.len <= s.len and std.mem.endsWith(u8, s, lsuf)) lsuf = "" else if (lsuf.len > s.len and std.mem.endsWith(u8, lsuf, s)) lsuf = lsuf[0 .. lsuf.len - s.len] else none = true;
                bcs = @intCast(s.len);
            }
        }
        if (pat_match.len > 0) {
            const t = cat(&.{ globflag, lpre, if (pat_match[0] == '*') "x" else "", lsuf });
            if (wild(t)) {
                pattern = G.Pattern.init(al(), cat(&.{ globflag, lpre, if (pat_match[0] == '*') "*" else "", lsuf }));
                has_pattern = true;
            }
        }
    } else if (pat_match.len > 0 and wild(cat(&.{ get("PREFIX"), get("SUFFIX") }))) has_pattern = true;
    var prpre = d.prpre;
    if (prpre == null) if (given_ppre) |x| {
        prpre = S.expandOne(al(), x, true) catch x;
    };
    if (d.remf != null) d.rems = null;
    lpre = if (!d.quoted and d.ppre == null and d.flags & F_FILE != 0) tildeQuote(lpre, true) else multiQuote(lpre, true);
    lsuf = multiQuote(lsuf, true);
    const start_bpl = bpl;
    const start_bsl = bsl;
    var arrays: Args = if (d.arrays) args else &.{};
    var list: Args = if (d.arrays) &.{} else args;
    if (none) {
        list = &.{};
        arrays = &.{};
    }
    while (true) {
        for (list) |s0| {
            const s = dup(s0);
            var show: ?[]const u8 = null;
            if (disp) |l| {
                if (disp_at < l.len) {
                    show = l[disp_at];
                    disp_at += 1;
                } else disp = null;
            }
            const skip = skip: {
                if (ends.items.len == 0 and pats.items.len == 0) break :skip false;
                const t = if (d.ppre != null or d.psuf != null) cat(&.{ d.ppre orelse "", s, d.psuf orelse "" }) else s;
                for (ends.items) |e| if (e.len < t.len and std.mem.endsWith(u8, t, e)) break :skip true;
                for (pats.items) |*p| if (p.matches(t)) break :skip true;
                break :skip false;
            };
            var got: ?M.Word = null;
            if (skip) ignored += 1 else if (!d.matching) {
                const t = if (d.quoted) s else multiQuote(s, false);
                got = .{ .str = t, .parts = M.split(t.ptr, @intCast(t.len), -1, null, null), .exact = false };
            } else if (pattern) |*p| {
                if (p.matches(if (d.quoted) Z.unquoted(al(), s) else s)) {
                    const t = if (!d.quoted and d.ppre == null and d.flags & F_FILE != 0) tildeQuote(s, false) else multiQuote(s, d.quoted);
                    got = .{ .str = t, .parts = M.split(s.ptr, @intCast(s.len), @intCast(s.len), null, null), .exact = false };
                }
            } else {
                bpl = start_bpl;
                bsl = start_bsl;
                const file = !d.quoted and d.ppre == null and d.flags & F_FILE != 0;
                got = M.matchWord(lpre, lsuf, if (file) tildeQuote(s, false) else multiQuote(s, d.quoted), &bpl, bcp, &bsl, bcs, !d.quoted);
                if (got != null and d.quoted) unquoted_match = true;
            }
            if (got) |g| {
                if (plain) {
                    b = start_bpl;
                    while (b) |x| : (b = x.next) x.curpos += bpadd;
                    b = start_bsl;
                    while (b) |x| : (b = x.next) x.curpos += bsadd;
                    if (addMatch(d, g, s, ipre, isuf, prpre, pline, sline, qipre, qisuf, use_exact)) |m| {
                        if (show) |x| m.disp = dup(x);
                    }
                } else {
                    if (d.apar != null) alist.push(g.str);
                    if (d.opar != null) olist.push(s);
                    for (dlists.items) |*l| if (l.at < l.from.len) l.to.push(l.from[l.at]);
                }
            }
            for (dlists.items) |*l| l.at += 1;
        }
        if (arrays.len == 0) break;
        list = dataList(arrays[0], d.keys) orelse &.{};
        arrays = arrays[1..];
    }
    if (d.apar) |n| putList(n, alist.items);
    if (d.opar) |n| putList(n, olist.items);
    for (dlists.items) |l| putList(l.name, l.to.items);
    if (d.mesg == null and d.exp != null) addExpl(expl.?, false);
    if (d.all and !has_all) {
        dummy("<all>", d.flags | F_ALL, "", true);
        has_all = true;
    }
    if (d.dummies) |n0| {
        var n = n0;
        while (n > 0) : (n -= 1) {
            var show: ?[]const u8 = null;
            if (disp) |l| if (disp_at < l.len) {
                show = l[disp_at];
                disp_at += 1;
            };
            dummy("", d.flags | F_DUMMY, show, false);
        }
    }
    return @intFromBool(added == had);
}
pub fn wild(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '*', '?', '[', '<', '(', '|' => return true,
        '^', '#' => if (Z.opt(.extendedglob)) return true,
        else => {},
    };
    return false;
}
fn listFlags() u32 {
    const l = state("list");
    return (if (has(l, "packed")) @as(u32, F_PACKED) else 0) | (if (has(l, "rows")) @as(u32, F_ROWS) else 0);
}
fn dummy(str: []const u8, flags: u32, disp: ?[]const u8, displine: bool) void {
    const m = al().create(Match) catch return;
    m.* = .{ .str = str, .orig = str, .flags = flags | listFlags() | (if (displine) @as(u32, F_DISPLINE) else 0), .disp = disp };
    added += 1;
    if (expl) |e| e.count += 1;
    group.all.push(m);
    group.fresh = true;
    stale = true;
}
fn append(to: *M.Part, more: ?*M.Part) void {
    M.lastOf(to).next = more;
}
fn emptyAnchor(p: *M.Part) bool {
    return p.llen == 0 and p.wlen == 0 and p.olen == 0;
}
/// Put parts before a list whose first piece may belong to the last one of them.
fn prepend(p0: *M.Part, l: *M.Part) *M.Part {
    const lp = M.lastOf(p0);
    if (lp.prefix != null and l.flags & (M.F_SUF | M.F_MID) == 0 and emptyAnchor(lp)) {
        M.lastOf(lp.prefix.?).next = l.prefix;
        l.prefix = lp.prefix;
        if (lp == p0) return l;
        var q = p0;
        while (q.next != lp) q = q.next.?;
        q.next = l;
        return p0;
    }
    lp.next = l;
    return p0;
}
fn partsOf(s: []const u8) *M.Part {
    return M.split(s.ptr, @intCast(s.len), @intCast(s.len), null, null);
}
fn curposList(first: ?*M.Brace) []const i32 {
    const o = al().alloc(i32, braceCount(first)) catch return &.{};
    var b = first;
    for (o) |*x| {
        x.* = b.?.curpos;
        b = b.?.next;
    }
    return o;
}
var param_flags: u32 = 0;
fn addMatch(d: *Add, w: M.Word, orig: []const u8, ipre: ?[]const u8, isuf: ?[]const u8, prpre: ?[]const u8, pline: ?*M.Part, sline0: ?*M.Part, qipre: []const u8, qisuf: []const u8, use_exact: bool) ?*Match {
    var l = w.parts;
    var sline = sline0;
    M.markMatched(l);
    M.markMatched(pline);
    M.markMatched(sline);
    // what comes behind it
    const psuf = if (sline == null) d.psuf orelse "" else "";
    const isuf_ = isuf orelse "";
    if (psuf.len > 0 or isuf_.len > 0 or qisuf.len > 0) {
        if (psuf.len > 0) {
            const s = partsOf(psuf);
            const p = M.lastOf(l);
            if (p.flags & (M.F_SUF | M.F_MID) == 0 and emptyAnchor(p)) {
                if (p.prefix) |x| {
                    M.lastOf(x).next = s.prefix;
                    s.prefix = x;
                }
                s.flags |= p.flags & M.F_MATCHED | M.F_MID;
                if (p == l) l = s else {
                    var pp = l;
                    while (pp.next != p) pp = pp.next.?;
                    pp.next = s;
                }
            } else p.next = s;
        }
        if (sline) |x| {
            append(l, M.copyParts(x, true));
            sline = null;
        }
        if (isuf_.len > 0) append(l, partsOf(isuf_));
        if (qisuf.len > 0) {
            const q = partsOf(qisuf);
            q.flags |= M.F_SUF;
            q.suffix = q.prefix;
            q.prefix = null;
            append(l, q);
        }
    } else if (sline) |x| append(l, M.copyParts(x, true));
    // and before it
    const pre = d.pre orelse "";
    const ppre = if (pline == null) d.ppre orelse "" else "";
    if (pre.len > 0) {
        if (ppre.len > 0 or pline != null) l = prepend(if (pline) |x| M.copyParts(x, true).? else partsOf(ppre), l);
        for ([_][]const u8{ pre, ipre orelse "", qipre }) |x| if (x.len > 0) {
            const p = partsOf(x);
            append(p, l);
            l = p;
        };
    } else {
        const all = cat(&.{ qipre, ipre orelse "", ppre });
        if (all.len > 0 or pline != null) {
            var p: ?*M.Part = if (all.len > 0) partsOf(all) else null;
            if (pline) |x| {
                const copy = M.copyParts(x, true).?;
                if (p) |q| append(q, copy) else p = copy;
            }
            l = prepend(p.?, l);
        }
    }
    const m = al().create(Match) catch return null;
    const some = struct {
        fn f(s: ?[]const u8) ?[]const u8 {
            return if (s == null or s.?.len == 0) null else s;
        }
    }.f;
    m.* = .{
        .str = w.str,
        .orig = orig,
        .ppre = some(d.ppre),
        .psuf = some(d.psuf),
        .prpre = if (d.flags & F_FILE != 0) some(prpre) else null,
        .ipre = some(cat(&.{ qipre, ipre orelse "" })),
        .isuf = some(cat(&.{ isuf orelse "", qisuf })),
        .pre = if (d.pre) |x| dup(x) else null,
        .suf = if (d.suf) |x| dup(x) else null,
        .rems = if (d.rems) |x| dup(x) else null,
        .remf = if (d.remf) |x| dup(x) else null,
        .flags = d.flags | listFlags(),
        .qipl = qipre.len,
        .qisl = qisuf.len,
        .auto_quote = auto_quote orelse if (in_backtick) "`" else null,
        .brpl = curposList(br_beg),
        .brsl = curposList(br_end),
    };
    if (d.flags & F_FILE != 0 and orig.len > 0 and orig[orig.len - 1] != '/') {
        const path = cat(&.{ m.prpre orelse "./", orig });
        if (fileAt(path, false)) |st| {
            m.mode = st;
            m.kind = kindOf(st);
        }
        if (fileAt(path, true)) |st| {
            m.fmode = st;
            m.fkind = kindOf(st);
        }
    }
    if (quotes[0] == .back and quotes.len > 1 or auto_quote != null and quotes.len > 1 and quotes[1] == .back) m.flags |= F_NOSPACE;
    if ((last_pre != null or last_post != null) and !braceFits(m, last_pre, last_post)) return null;
    line_parts = M.join(line_parts, l);
    added += 1;
    if (expl) |e| e.count += 1;
    group.all.push(m);
    group.fresh = true;
    stale = true;
    min_len = @min(min_len, m.str.len + (if (m.ppre) |x| x.len else 0) + (if (m.psuf) |x| x.len else 0));
    if (w.exact) {
        if (first_exact == .none) {
            first_exact = if (use_exact) .one else .none;
            if (exact_text == null) exact_text = cat(&.{ m.ppre orelse "", m.str, m.psuf orelse "" });
            exact_match = m;
        } else if (use_exact and (exact_match == null or !equal(m, exact_match.?))) {
            first_exact = .many;
            exact_match = null;
        }
    }
    return m;
}
fn fileAt(path: []const u8, follow: bool) ?u32 {
    if (u.stat(path, follow)) |st| return st.mode;
    if (std.mem.indexOfScalar(u8, path, '\\') == null) return null;
    return if (u.stat(unslash(path), follow)) |st| st.mode else null;
}
fn kindOf(mode: u32) u8 {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => '/',
        linux.S.IFLNK => '@',
        linux.S.IFIFO => '|',
        linux.S.IFSOCK => '=',
        linux.S.IFCHR => '%',
        linux.S.IFBLK => '#',
        linux.S.IFREG => if (mode & 0o111 != 0) '*' else 0,
        else => '?',
    };
}

// ===================== compset =====================
fn cutPrefix(n0: usize) void {
    const p = dup(get("PREFIX"));
    const n = @min(n0, p.len);
    put("IPREFIX", cat(&.{ get("IPREFIX"), p[0..n] }));
    put("PREFIX", p[n..]);
}
fn cutSuffix(n0: usize) void {
    const p = dup(get("SUFFIX"));
    const n = p.len - @min(n0, p.len);
    put("ISUFFIX", cat(&.{ p[n..], get("ISUFFIX") }));
    put("SUFFIX", p[0..n]);
}
pub fn ignorePrefix(n: usize) void {
    if (n > 0) cutPrefix(n);
}
pub fn ignoreSuffix(n: usize) void {
    if (n > 0) cutSuffix(n);
}
pub fn restrict(b: i64, e: i64) void {
    keepWords(b, e);
}
fn keepWords(b: i64, e0: i64) void {
    const l = wordList();
    const last = @as(i64, @intCast(l.len)) - 1;
    if (last <= 0 or b < 0 or e0 < 0 or b == 0 and e0 >= last) return;
    const e = @min(e0, last);
    if (b > e) return;
    const cur = current() - b;
    putWords(l[@intCast(b)..@intCast(e + 1)]);
    put("CURRENT", fmt("{d}", .{cur}));
}
/// -n, -N, -p, -P, -s and -S of compset, and the conditions that ask the same.
pub fn compTest(kind: u8, na0: i64, sa: []const u8, nb0: i64, sb: ?[]const u8, change: bool) bool {
    var na = na0;
    switch (kind) {
        'n' => {
            const n: i64 = @intCast(wordList().len);
            na = if (na < 0) na + n else na - 1;
            const nb = if (nb0 < 0) nb0 + n else nb0 - 1;
            if (current() - 1 < na or current() - 1 > nb) return false;
            if (change) keepWords(na, nb);
            return true;
        },
        'N' => {
            const l = wordList();
            const cur = current() - 1;
            if (cur < 0 or cur >= l.len) return false;
            var p = G.Pattern.init(al(), sa);
            var i = cur - 1;
            while (i >= 0) : (i -= 1) if (p.matches(l[@intCast(i)])) break;
            if (i < 0) return false;
            const b = i + 1;
            var e: i64 = @as(i64, @intCast(l.len)) - 1;
            if (sb) |x| {
                p = G.Pattern.init(al(), x);
                var k: i64 = b;
                while (k < l.len) : (k += 1) if (p.matches(l[@intCast(k)])) {
                    e = k - 1;
                    if (k < current()) return false;
                    break;
                };
            }
            if (e < b) return false;
            if (change) keepWords(b, e);
            return true;
        },
        'p', 's' => {
            if (na < 0) return false;
            if (na == 0 or !change) return true;
            const t = get(if (kind == 'p') "PREFIX" else "SUFFIX");
            var n: usize = 0;
            while (na > 0 and n < t.len) : (na -= 1) {
                if (kind == 'p') n += S.charLen(t, n, S.isWide(t)) else {
                    n += 1;
                    while (n < t.len and t[t.len - n] & 0xc0 == 0x80) n += 1;
                }
            }
            if (na > 0) return false;
            if (kind == 'p') cutPrefix(n) else cutSuffix(n);
            return true;
        },
        else => {
            if (na == 0) return false;
            const front = kind == 'P';
            const t = dup(get(if (front) "PREFIX" else "SUFFIX"));
            var p = G.Pattern.init(al(), sa);
            if (t.len == 0) return (na == 1 or na == -1) and p.matches("");
            // from the short ones to the long ones, or the other way round
            const up = na > 0;
            var left = @abs(na);
            var n: usize = if (up) 1 else t.len;
            while (true) {
                const edge = if (front) n else t.len - n;
                const whole = edge == 0 or edge == t.len or t[edge] & 0xc0 != 0x80;
                if (whole and p.matches(if (front) t[0..n] else t[t.len - n ..])) {
                    left -= 1;
                    if (left == 0) break;
                }
                if (up) {
                    if (n == t.len) return false;
                    n += 1;
                } else {
                    if (n == 0) return false;
                    n -= 1;
                }
            }
            if (change) if (front) cutPrefix(n) else cutSuffix(n);
            return true;
        },
    }
}
pub fn compset(_: Allocator, name: []const u8, args: Args) u8 {
    if (!inFunction(name)) return 1;
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    if (args[0].len < 2 or args[0][0] != '-') return warn(name, "missing option", .{});
    const kind = args[0][1];
    if (kind == 'q') return splitWord();
    if (std.mem.indexOfScalar(u8, "nNpPsS", kind) == null) return warn(name, "bad option -{c}", .{kind});
    const rest = if (args[0].len > 2) std.mem.concat(al(), []const u8, &.{ &.{args[0][2..]}, args[1..] }) catch return 1 else args[1..];
    if (rest.len == 0) return warn(name, "missing string for option -{c}", .{kind});
    if (rest.len > @as(usize, if (kind == 'p' or kind == 's') 1 else 2)) return warn(name, "too many arguments", .{});
    const second: ?[]const u8 = if (rest.len > 1) rest[1] else null;
    const num = S.parseInt(std.mem.trim(u8, rest[0], " ")) orelse 0;
    return @intFromBool(!switch (kind) {
        'n' => compTest('n', num, "", if (second) |x| S.parseInt(x) orelse 0 else -1, null, true),
        'N' => compTest('N', 0, rest[0], 0, second, true),
        'p', 's' => compTest(kind, num, "", 0, null, true),
        else => if (second) |x| compTest(kind, num, x, 0, null, true) else compTest(kind, -1, rest[0], 0, null, true),
    });
}
/// compset -q: the current word is a command line of its own.
fn splitWord() u8 {
    const s = cat(&.{ get("PREFIX"), get("SUFFIX") });
    const at = get("PREFIX").len;
    // without the quotes around it
    var o = u.Vec(u8).init(al());
    var cur: usize = 0;
    var i: usize = 0;
    while (i <= s.len) {
        if (i <= at) cur = o.items.len;
        if (i == s.len) break;
        switch (quotes[0]) {
            .back => if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
            },
            .single => if (starts(u8, s[i..], "'\\''")) {
                i += 3;
            },
            .double => if (s[i] == '\\' and i + 1 < s.len and std.mem.indexOfScalar(u8, "\\\"$`", s[i + 1]) != null) {
                i += 1;
            },
            .dollars => if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                if (s[i] == 'n' or s[i] == 't') {
                    o.push(if (s[i] == 'n') '\n' else '\t');
                    i += 1;
                    continue;
                }
            },
        }
        o.push(s[i]);
        i += 1;
    }
    const plain = o.items;
    const x = needsX(plain, cur);
    const t = if (x) cat(&.{ plain[0..cur], "x", plain[cur..] }) else plain;
    var sc = Scanner{ .t = t, .cur = cur };
    const p = sc.scan(0, t.len) orelse return 1;
    const end = p.we - @intFromBool(x);
    const c = clean(plain[p.wb..end], cur - p.wb);
    const front = plain[0..p.wb];
    const after = plain[end..];
    var words = u.Vec([]const u8).init(al());
    for (p.words, 0..) |w, k| words.push(if (k == p.pos and x) without(w, cur - @min(cur, wordStart(p, t, k))) else w);
    var ws = words.items;
    if (p.pos < ws.len) ws[p.pos] = plain[p.wb..end];
    if (p.pos >= ws.len) words.push(plain[p.wb..end]);
    ws = words.items;
    const open: []const u8 = if (c.string) |q| switch (q) {
        .single => "'",
        .double => "\"",
        .dollars => "$'",
        .back => "",
    } else "";
    const close = if (open.len > 0) open[open.len - 1 ..] else "";
    put("QIPREFIX", cat(&.{ get("QIPREFIX"), get("IPREFIX"), multiQuote(cat(&.{ front, open }), false) }));
    put("QISUFFIX", cat(&.{ multiQuote(cat(&.{ if (c.closed) close else "", after }), false), get("ISUFFIX"), get("QISUFFIX") }));
    auto_quote = if (open.len > 0) (if (quotes.len > 0) "" else close) else null;
    quotes = std.mem.concat(al(), Quote, &.{ &.{c.string orelse .back}, quotes }) catch return 1;
    putState("quote", open);
    putState("quoting", if (c.string) |q| @as([]const u8, switch (q) {
        .single => "single",
        .double => "double",
        .dollars => "dollars",
        .back => "",
    }) else "");
    putState("all_quotes", quoteNames());
    const inside = Z.opt(.completeinword);
    put("PREFIX", if (inside) c.text.s[0..c.offs] else c.text.s);
    put("SUFFIX", if (inside) c.text.s[c.offs..] else "");
    put("IPREFIX", "");
    put("ISUFFIX", "");
    putWords(ws);
    put("CURRENT", fmt("{d}", .{@min(p.pos + 1, ws.len)}));
    return 0;
}
fn wordStart(p: Place, t: []const u8, k: usize) usize {
    _ = k;
    _ = t;
    return p.wb;
}
fn without(w: []const u8, i: usize) []const u8 {
    if (i >= w.len) return w;
    return cat(&.{ w[0..i], w[i + 1 ..] });
}
fn quoteNames() []const u8 {
    var o = u.Vec(u8).init(al());
    for (quotes) |q| o.push(switch (q) {
        .back => '\\',
        .single => '\'',
        .double => '"',
        .dollars => '$',
    });
    return o.items;
}
/// Is there no word at the cursor? Then an x is put there, as zsh does it.
fn needsX(t: []const u8, at: usize) bool {
    if (at >= t.len) return true;
    if (t[at] == ' ' or t[at] == '\t') return at == 0 or t[at - 1] != '\\';
    return std.mem.indexOfScalar(u8, "\n)`};|&><", t[at]) != null;
}

// ===================== inserting =====================
const Menu = struct { cur: ?usize = null, pos: usize = 0, len: usize = 0, end: usize = 0, we: bool = false, insc: usize = 0, asked: u8 = 0, pre: ?[]const u8 = null, post: ?[]const u8 = null };
var menu: Menu = .{};
var in_menu = false; // the next match with the next key
var accepted: usize = 0;
var from_comp_line = false;
var from_comp_word = false;
var last_ambig: u8 = 0;
var start_auto = false;
var valid = false; // there is a list of matches
var list_shown = false;
var want_list = false;
pub var only_expl: u8 = 0;
var use_menu: u8 = 0; // 1: menu, 2: automenu, 3: a number
var use_line: i8 = 0; // 0: insert nothing, -1: a tab, 2: all
var use_list: u8 = 0; // 1: list, 2: autolist, 3: ambiguous
var force_list = false;
var move_to_end: u8 = 0;
var ins_num: i64 = 0;
var ins_space = false;
var old_list = false;
var old_ins = false;
var last_count: usize = 0;
var in_backtick = false;
var in_vared: ?[]const u8 = null;

fn fixSuffix() void {
    L.suffix_len = 0;
}
fn setSuffix(func: ?[]const u8, chars: ?[]const u8, n: usize) void {
    L.setSuffix(n, null, "", false);
    if (func) |f| return L.setSuffix(n, null, f, false);
    const c = chars orelse return;
    var o = u.Vec(u8).init(al());
    var i: usize = 0;
    const not = c.len > 0 and (c[0] == '^' or c[0] == '!');
    if (not) i = 1;
    var none = false;
    while (i < c.len) {
        var ch = c[i];
        if (ch == '\\' and i + 1 < c.len) {
            i += 1;
            ch = switch (c[i]) {
                'n' => '\n',
                't' => '\t',
                '-' => {
                    none = true;
                    i += 1;
                    continue;
                },
                else => c[i],
            };
        }
        i += 1;
        if (i + 1 < c.len and c[i] == '-') {
            var k = ch;
            while (k < c[i + 1]) : (k += 1) o.push(k);
            ch = c[i + 1];
            i += 2;
        }
        o.push(ch);
    }
    L.setSuffix(n, o.items, "", not);
    L.suffix_any = none;
}
/// Put a match at the cursor; how long it is, and in `scs` where a suffix belongs.
fn insertMatch(m: *const Match, scs: *usize) usize {
    const a = cs;
    last_pre = null;
    last_post = null;
    if (m.ipre) |x| insert(x[if (accepted > 0) @min(m.qipl, x.len) else 0..], true);
    for ([_]?[]const u8{ m.pre, m.ppre, m.str }) |s| if (s) |x| insert(x, true);
    if (br_beg) |first| {
        var ocs = cs;
        var pcs = cs;
        var more: usize = if (m.pre) |x| x.len else 0;
        var b: ?*M.Brace = first;
        for (m.brpl) |at| {
            const x = b orelse break;
            cs = @min(line.items.len, a + @as(usize, @intCast(@max(at, 0))) + more);
            pcs = cs;
            brp_cs = cs;
            insert(x.str, true);
            more += x.str.len;
            ocs += x.str.len;
            b = x.next;
        }
        last_pre = dup(line.items[a..pcs]);
        cs = ocs;
    }
    var back = cs;
    if (m.psuf) |x| insert(x, true);
    var brb = cs;
    if (br_end) |first| {
        const e = cs;
        var more: usize = 0;
        var b: ?*M.Brace = first;
        for (m.brsl) |at| {
            const x = b orelse break;
            cs = e - @min(e, @as(usize, @intCast(@max(at, 0))));
            back = cs;
            brs_cs = cs;
            insert(x.str, true);
            brb = cs;
            more += x.str.len;
            b = x.next;
        }
        cs = e + more;
        scs.* = back;
    } else {
        brs_cs = null;
        scs.* = cs;
    }
    if (m.suf) |x| insert(x, true);
    if (m.isuf) |x| insert(x, true);
    if (br_end != null) last_post = dup(line.items[brb..cs]);
    last_end = cs;
    const len = cs - a;
    cs = back;
    return len;
}
/// Does a match give the same text before and behind the braces?
fn braceFits(m: *const Match, pre: ?[]const u8, post: ?[]const u8) bool {
    if (m.flags & F_ALL != 0) return true;
    const text = dup(line.items);
    const keep = .{ cs, last_end, brp_cs, brs_cs, last_pre, last_post };
    var scs: usize = 0;
    _ = insertMatch(m, &scs);
    const ok = opt(pre, last_pre) and opt(post, last_post);
    setLine(text, keep[0]);
    last_end = keep[1];
    brp_cs = keep[2];
    brs_cs = keep[3];
    last_pre = keep[4];
    last_post = keep[5];
    return ok;
}
fn doSingle(m: *const Match) void {
    var no_file = false;
    var suffixed = false;
    const par = m.flags & F_ISPAR != 0 and param_pre.len > 0;
    fixSuffix();
    if (menu.cur == null) {
        menu.pos = wb;
        menu.we = move_to_end >= 2 or move_to_end == 1 and !in_menu or move_to_end == 0 and cs == we;
        menu.end = we;
    }
    const n = if (menu.cur != null) menu.len + menu.insc else we - wb;
    menu.insc = 0;
    cs = @min(menu.pos, line.items.len);
    delete(n);
    if (m.flags & F_ALL != 0) return insertAll();
    var scs: usize = 0;
    menu.len = insertMatch(m, &scs);
    menu.end = cs;
    cs = menu.pos + menu.len;
    if (m.suf) |suf| {
        suffixed = true;
        menu.insc = suf.len;
        menu.len -= menu.insc;
        if (menu.we) {
            menu.end += menu.insc;
            if (m.flags & F_REMOVE != 0) setSuffix(m.remf, m.rems, suf.len);
            if (m.flags & F_REMOVE != 0 and suf.len == 1 and m.remf == null) L.addSuffixChar(suf[0]);
        }
    } else {
        cs = scs;
        if (par and m.flags & F_PARBR != 0) {
            cs += quote_close;
            for (0..quote_open) |_| insert("\"", true);
            menu.insc += quote_open;
            insert("}", true);
            menu.insc += 1;
            if (menu.we) menu.end += menu.insc;
            if (m.flags & F_PARNEST != 0) suffixed = true;
        }
        if ((m.flags & F_FILE != 0 or par and Z.opt(.autoparamslash)) and cs > 0 and line.items[cs - 1] != '/') {
            var dir = false;
            if (m.ipre != null and same(m.ipre.?, "~")) dir = true else {
                var path: []const u8 = "";
                if (par and m.psuf == null and m.flags & F_PARNEST == 0) {
                    const v = S.vars.get(m.orig);
                    if (v != null and v.?.arr == null) path = S.expandOne(al(), cat(&.{ param_pre, m.orig, if (m.flags & F_PARBR != 0) "}" else "" }), true) catch "";
                } else path = cat(&.{ m.prpre orelse "./", m.orig, m.psuf orelse "" });
                if (path.len > 0) if (fileAt(path, true)) |mode| {
                    dir = mode & linux.S.IFMT == linux.S.IFDIR;
                } else {
                    no_file = true;
                };
            }
            if (dir) {
                suffixed = true;
                insert("/", true);
                menu.insc += 1;
                if (menu.we) menu.end += 1;
                if (!in_menu or menu.we) {
                    if (m.remf != null or m.rems != null) setSuffix(m.remf, m.rems, 1) else if (Z.opt(.autoremoveslash)) {
                        L.setSuffix(1, null, "", false);
                        L.addSuffixChar('/');
                    }
                }
            }
        }
        if (menu.insc == 0) cs = menu.pos + menu.len - m.qisl;
    }
    if (br_beg != null) {
        if (suffixed) {
            if (Z.opt(.autoparamkeys)) {
                L.addSuffixChar(',');
                L.addSuffixChar('}');
            }
        } else if (!in_menu) {
            cs = scs;
            suffixed = true;
            insert(",", true);
            menu.insc += 1;
            L.setSuffix(1, null, "", false);
            if (Z.opt(.autoparamkeys)) {
                L.addSuffixChar(',');
                L.addSuffixChar('}');
            }
        }
    } else if (!suffixed and (m.flags & F_FILE == 0 or !no_file)) {
        if (m.auto_quote) |q| if (m.isuf == null or !starts(u8, m.isuf.?, q)) {
            insert(q, true);
            menu.insc += q.len;
        };
        if (!in_menu and m.flags & F_NOSPACE == 0 and (use_menu != 3 or ins_space)) {
            insert(" ", true);
            menu.insc += 1;
            if (menu.we) setSuffix(m.remf, m.rems, 1);
        }
    }
    if (menu.we and par and Z.opt(.autoparamkeys) and menu.insc > quote_open) {
        const br = m.flags & F_PARBR != 0;
        if (L.suffix_len == 0) L.setSuffix(menu.insc, null, "", false);
        const keys: []const u8 = if (br) ":[#%?-+=" else if (!Z.opt(.ksharrays)) ":[" else "";
        for (keys) |ch| L.addSuffixChar(ch);
    }
    if (in_menu and !menu.we or move_to_end == 0) {
        cs = menu.end;
        if (cs + m.qisl == last_end) cs += menu.insc;
        cs += (if (m.psuf) |x| x.len else 0) + (if (m.suf) |x| x.len else 0);
        cs = @min(cs, line.items.len);
    }
}
fn insertAll() void {
    const was = .{ in_menu, accepted, menu };
    in_menu = true;
    accepted = 0;
    var first = true;
    var left: usize = 0;
    for (flat) |m| if (m.flags & F_ALL == 0) {
        left += 1;
    };
    for (flat, 0..) |m, i| {
        if (m.flags & F_ALL != 0) continue;
        if (!first) acceptLast();
        first = false;
        left -= 1;
        if (left == 0 and !was[0]) in_menu = false;
        doSingle(m);
        menu.cur = i;
    }
    in_menu = was[0];
    accepted = was[1];
    const e = menu.end;
    menu = was[2];
    menu.end = e;
    menu.len = e -| menu.pos;
}
fn hidden(m: *const Match) bool {
    return accepted > 0 and !braceFits(m, menu.pre, menu.post) or m.flags & F_DUMMY != 0 or m.flags & (F_NOLIST | F_MULT) != 0 and m.str.len == 0;
}
/// To the next match of a menu, or by `n` of them.
fn menuStep(n0: i64) void {
    if (flat.len == 0) return;
    var n = n0;
    var cur: usize = menu.cur orelse 0;
    while (n != 0) : (n -= std.math.sign(n)) {
        var guard: usize = 0;
        while (guard <= flat.len) : (guard += 1) {
            cur = if (n > 0) (cur + 1) % flat.len else (cur + flat.len - 1) % flat.len;
            if (!hidden(flat[cur])) break;
        }
    }
    menu.cur = cur;
    doSingle(flat[cur]);
}
fn acceptLast() void {
    if (accepted == 0) {
        menu.pre = last_pre;
        menu.post = last_post;
    }
    accepted += 1;
    const cur = flat[menu.cur orelse 0];
    if (br_beg != null) {
        if (cs > 0 and line.items[cs - 1] == ',') {
            cs -= 1;
            delete(1);
        }
        var b = br_beg.?;
        while (b.next) |x| b = x;
        const e = brs_cs orelse cs;
        b.str = cat(&.{ line.items[brp_cs..@max(brp_cs, e)], "," });
        return;
    }
    cs = @min(line.items.len, menu.pos + menu.len + menu.insc);
    if (cs > 0 and L.suffix_len > 0 and line.items[cs - 1] == ' ') {
        cs -= 1;
        delete(1);
    }
    const e = cs;
    cs = @min(line.items.len, menu.pos + menu.len + menu.insc - @min(cur.qisl, menu.len + menu.insc));
    if (cs < e) delete(e - cs);
    insert(" ", true);
    menu.insc = 0;
    menu.len = 0;
    menu.pos = cs;
    menu.we = true;
    fixSuffix();
}
/// Where a number leads in a list of m things.
fn modulo(v: i64, m: usize) usize {
    const n: i64 = @intCast(m);
    return @intCast(@mod(if (v >= 0) v - 1 else v, n));
}
fn startMenu() void {
    if (use_menu != 3) {
        in_menu = true;
        accepted = 0;
        menu.cur = null;
    } else if (old_list) {
        if (old_ins and menu.cur != null) acceptLast();
    } else menu.cur = null;
    if (flat.len == 0) return;
    var k = modulo(if (ins_num == 0) 1 else ins_num, flat.len);
    var guard: usize = 0;
    while (use_menu != 3 and hidden(flat[k]) and guard < flat.len) : (guard += 1) k = (k + 1) % flat.len;
    doSingle(flat[k]);
    menu.cur = k;
}
fn doAmbiguous() u8 {
    in_menu = false;
    accepted = 0;
    if (first_exact == .one and !from_comp_line) {
        menu.cur = null;
        doSingle(exact_match.?);
        invalidate();
        return 0;
    }
    last_ambig = 1;
    if (use_menu != 0 or has_pattern and same(pattern_insert, "menu")) {
        startMenu();
    } else if (line_parts) |parts| {
        const at_end = cs == we;
        const was = dup(line.items[wb..we]);
        const old_cs = cs;
        menu.cur = null;
        menu.asked = 0;
        fixSuffix();
        cs = wb;
        delete(we - wb);
        _ = partsText(parts, 1, null);
        if (last_end < we and !len_changed and !has_unmatched) {
            cs = wb;
            delete(last_end - wb);
            insert(was, false);
            last_end = we;
            cs = old_cs;
        }
        if (quote_close > 0) {
            const at = cs;
            cs = last_end;
            for (0..quote_close) |_| insert("\"", false);
            cs = at;
        }
        const changed = !same(orig_line.items, line.items);
        from_comp_line = Z.opt(.automenu);
        from_comp_word = at_end and cs != last_end;
        if (move_to_end == 3) cs = last_end;
        if ((use_list == 3 or use_list == 0 and Z.opt(.bashautolist) and Z.opt(.listambiguous)) and changed) {
            const keep = .{ from_comp_line, from_comp_word };
            invalidate();
            from_comp_line = keep[0];
            from_comp_word = keep[1];
            L.hideBelow();
            return 0;
        }
    } else return 0;
    const ret: u8 = @intFromBool(Z.opt(.listbeep) and !old_list);
    if (use_list != 0 and (use_menu != 2 or !list_shown and !old_list) and (!want_list and (!list_shown or !old_list) or use_menu == 3 and !old_list) and (smatches >= 2 or force_list)) want_list = true;
    return ret;
}

/// Something else happens on the line: the matches are of no use any more.
pub fn invalidate() void {
    last_ambig = 0;
    in_menu = false;
    accepted = 0;
    valid = false;
    want_list = false;
    from_comp_line = false;
    from_comp_word = false;
    menu.cur = null;
    menu.asked = 0;
    menu.pre = null;
    menu.post = null;
    have_old = false;
}
var have_old = false;
/// The line is a different one: the next match is not to replace anything.
pub fn stopMenu() void {
    in_menu = false;
}
pub fn reset() void {
    invalidate();
    list_shown = false;
}
pub fn isCompleter(name: []const u8) bool {
    for ([_][]const u8{ "complete-word", "delete-char-or-list", "expand-or-complete", "expand-or-complete-prefix", "list-choices", "menu-complete", "menu-expand-or-complete", "reverse-menu-complete", "menu-select" }) |x| if (same(x, name)) return true;
    return false;
}
/// Before a widget of the shell itself, also one that a function calls.
pub fn before(w: []const u8) void {
    const keep = [_][]const u8{ "accept-and-menu-complete", "argument-base", "clear-screen", "describe-key-briefly", "digit-argument", "end-of-list", "list-expand", "neg-argument", "recursive-edit", "redisplay", "reset-prompt", "run-help", "set-mark-command", "split-undo", "universal-argument", "vi-set-buffer", "vi-set-mark", "visual-line-mode", "visual-mode", "what-cursor-position", "where-is", "which-command" };
    if (isCompleter(w)) return;
    for (keep) |x| if (same(x, w)) return;
    invalidate();
}

// ===================== a completion widget =====================
const Kind = enum { complete, expand, list };
pub fn complete(as0: []const u8, func: []const u8, args: Args) u8 {
    const as = if (as0.len > 0 and as0[0] == '.') as0[1..] else as0;
    if (active) {
        _ = warn("zle", "completion cannot be used recursively (yet)", .{});
        return 1;
    }
    const eq = same;
    var kind: Kind = .complete;
    var mult: i64 = L.count() orelse 1;
    use_menu = @intFromBool(Z.opt(.menucomplete));
    if (eq(as, "expand-or-complete") or eq(as, "expand-or-complete-prefix") or eq(as, "menu-expand-or-complete")) kind = .expand;
    if (eq(as, "menu-complete") or eq(as, "menu-expand-or-complete") or eq(as, "reverse-menu-complete") or eq(as, "menu-select")) use_menu = 1;
    if (eq(as, "reverse-menu-complete")) mult = -mult;
    if (eq(as, "list-choices") or eq(as, "delete-char-or-list")) kind = .list;
    if (eq(as, "delete-char-or-list") and L.cursor_() != L.text_().len) return L.runNamed("delete-char");
    const tab = eq(L.typed(), "\t") and for (L.text_()[lineStart(L.text_(), L.cursor_())..L.cursor_()]) |ch| {
        if (ch != ' ' and ch != '\t') break false;
    } else true;
    if (eq(as, "menu-select")) {
        if (menu.cur != null and valid and in_menu) return select(true);
        const st = work(kind, func, args, mult, false, eq(as, "expand-or-complete-prefix"));
        if (menu.cur != null and in_menu) return select(true);
        return st;
    }
    return work(kind, func, args, mult, tab and !eq(as, "list-choices"), eq(as, "expand-or-complete-prefix"));
}
fn lineStart(t: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, t[0..at], '\n')) |k| k + 1 else 0;
}
var pattern_insert: []const u8 = "";
var status: u8 = 0;

fn work(kind0: Kind, func: []const u8, args: Args, mult: i64, tab: bool, prefix_only: bool) u8 {
    var kind = kind0;
    const was_menu = in_menu;
    setLine(L.text_(), L.cursor_());
    if (menu.cur != null and in_menu) {
        if (kind == .list) {
            want_list = true;
            showList();
            return 0;
        }
        if (valid) {
            menuStep(mult);
            publish();
            if (list_shown) showList();
            return 0;
        }
    }
    if (from_comp_word) cs = @min(last_end, line.items.len);
    if (start_auto and last_ambig != 0 and (!Z.opt(.bashautolist) or last_ambig == 2)) use_menu = 2;
    if (std.mem.indexOfScalar(u8, line.items, '!') != null and Z.opt(.banghist)) if (B.expandLine(u.alloc, line.items)) |x| if (!same(x, line.items)) {
        setLine(x, x.len);
        publish();
        return 0;
    };
    // the matches of last time stay until there are new ones
    if (!have_old) _ = arenas[1 - arena_now].reset(.retain_capacity);
    const old_arena = arena_now;
    arena_now = 1 - arena_now;
    _ = arenas[arena_now].reset(.retain_capacity);
    M.al = al();
    defer if (!valid) {} else {};
    old_groups = if (have_old) groups else &.{};
    const old_flat = flat;
    const old_counts = .{ nmatches, smatches, diffmatches };
    orig_line.items.len = 0;
    orig_line.pushSlice(line.items);
    orig_cs = cs;
    const place = findPlace(prefix_only) orelse return 1;
    if (kind == .expand) {
        if (expands(place.raw, orig_cs -| (if (outer) |x| x.wb else place.p.wb))) {
            const text = dup(line.items);
            setLine(orig_line.items, orig_cs);
            if (expandHere(false)) {
                last_ambig = 0;
                return 0;
            }
            setLine(text, cs);
            _ = findPlaceAgain(prefix_only);
        }
        kind = .complete;
    }
    groups = &.{};
    flat = &.{};
    V.fresh();
    added = 0;
    nmatches = 0;
    smatches = 0;
    nmessages = 0;
    ignored = 0;
    line_parts = null;
    first_exact = .none;
    exact_match = null;
    exact_text = null;
    has_matched = false;
    has_unmatched = false;
    len_changed = false;
    has_all = false;
    has_pattern = false;
    unquoted_match = false;
    min_len = 1000000;
    common_for = null;
    M.common = &.{};
    M.stack.items.len = 0;
    force_list = false;
    only_expl = 0;
    quotes = al().dupe(Quote, &.{instring orelse .back}) catch return 1;
    use_line = if (tab) -1 else if (kind != .list) 1 else 0;
    use_list = if (use_line != 0) (if (Z.opt(.autolist) and !Z.opt(.bashautolist)) (if (Z.opt(.listambiguous)) @as(u8, 3) else 2) else 0) else 1;
    move_to_end = if (cs == we or Z.opt(.alwaystoend)) 2 else 1;
    want_list = false;
    if (!valid) last_ambig = 0;
    ins_num = mult;
    old_list = false;
    old_ins = false;
    in_menu = false;
    accepted = 0;
    beginGroup("default", 0);
    status = 0;
    const count_before = menu.cur;
    call(func, args, place, count_before);
    if (old_list) {
        arena_now = old_arena;
        groups = old_groups;
        flat = old_flat;
        nmatches = old_counts[0];
        smatches = old_counts[1];
        diffmatches = old_counts[2];
        valid = true;
    } else {
        const none = settle();
        last_count = flat.len;
        have_old = true;
        if ((none or nmatches == 0) and nmessages == 0) {
            toOriginal();
            L.hideBelow();
            list_shown = false;
            menu.cur = null;
            have_old = false;
            publish();
            if (use_line < 0) return L.runNamed("self-insert");
            L.bell();
            return 1;
        }
        valid = true;
    }
    last_pre = null;
    last_post = null;
    var ret = status;
    if (use_line < 0) {
        toOriginal();
        publish();
        return L.runNamed("self-insert");
    } else if (use_line == 0 and use_list != 0) {
        toOriginal();
        want_list = true;
    } else if (use_line == 2 and nmatches > 1) {
        menu.cur = null;
        doSingleAll();
        if (force_list) want_list = true else invalidate();
    } else if (use_line != 0) {
        if (nmatches > 1 and diffmatches) {
            const r = doAmbiguous();
            if (r != 0) L.bell();
        } else if (nmatches > 0) {
            menu.cur = null;
            menu.asked = 0;
            doSingle(flat[0]);
            if (force_list and use_list != 0) want_list = true else invalidate();
        } else if (nmessages > 0) {
            toOriginal();
            if (force_list and use_list != 0) want_list = true;
        }
    } else {
        invalidate();
        last_ambig = @intFromBool(Z.opt(.bashautolist));
        if (force_list) L.hideBelow();
        toOriginal();
        if (start_auto) last_ambig = 1;
    }
    if (!want_list and valid and use_menu != 2 and use_list != 0 and (nmatches != 1 or diffmatches) and use_line >= 0 and use_line != 2 and (!old_list or !list_shown)) {
        only_expl = 3;
        want_list = true;
    }
    if (in_menu and !was_menu) {
        if (S.getVar("MENUSELECT")) |v| if (nmatches >= (S.parseInt(v) orelse 0)) {
            publish();
            ret = select(false);
            return ret;
        };
    }
    publish();
    if (want_list) showList();
    return ret;
}
fn doSingleAll() void {
    // all matches, one after the other
    menu.pos = wb;
    menu.we = true;
    menu.end = we;
    cs = wb;
    delete(we - wb);
    menu.len = 0;
    insertAll();
}

const Found = struct { p: Place, text: Text, raw: []const u8, qipre: []const u8, qisuf: []const u8, iprefix: []const u8 = "", isuffix: []const u8 = "", words: Args, pos: usize };
var found_: Found = undefined;
/// Find out what is to be completed; the word on the line loses its quotes.
fn findPlace(prefix_only: bool) ?*Found {
    const x = needsX(line.items, cs) or prefix_only;
    // earlier lines of the same command
    const above = L.linesAbove();
    const t = cat(&.{ above, line.items[0..cs], if (x) "x" else "", if (prefix_only) " " else "", line.items[cs..] });
    const at = above.len + cs;
    var sc = Scanner{ .t = t, .cur = at };
    var p = sc.scan(0, t.len) orelse blk: {
        // no word here
        break :blk Place{ .wb = at, .we = at + @intFromBool(x), .command = true, .words = &.{"x"} };
    };
    if (p.wb < above.len) return null;
    in_backtick = p.backtick;
    p.wb -= above.len;
    p.we -= above.len;
    if (x) p.we -= 1;
    wb = p.wb;
    we = @min(p.we, line.items.len);
    var raw = dup(line.items[wb..we]);
    subscript(&p, raw);
    if (p.subscript) {
        wb = p.wb;
        we = p.we;
        raw = dup(line.items[wb..we]);
    }
    const words = al().dupe([]const u8, p.words) catch return null;
    if (x and !p.array and p.pos < words.len and p.redirect == null) {
        const from = if (p.what == .name or p.subscript) null else std.mem.lastIndexOfScalar(u8, words[p.pos][0..@min(words[p.pos].len, cs - p.wb + (words[p.pos].len - (p.we - p.wb + 1)) + 1)], 'x');
        if (from) |k| words[p.pos] = without(words[p.pos], k);
    } else if (x and p.array and p.pos < words.len) words[p.pos] = without(words[p.pos], cs - p.wb);
    const c = clean(raw, cs - wb);
    instring = if (p.what == .math) null else c.string;
    auto_quote = null;
    var f = Found{ .p = p, .text = c.text, .raw = raw, .qipre = "", .qisuf = "", .words = words, .pos = p.pos };
    if (p.what == .math) {
        offs = cs - wb;
        f.text = .{ .s = raw, .on = al().alloc(bool, raw.len) catch return null };
        @memset(@constCast(f.text.on), true);
    } else {
        // the quotes go away from the line
        if (!same(raw, c.line)) {
            cs = wb;
            delete(we - wb);
            insert(c.line, false);
            we = wb + c.line.len;
        }
        cs = wb + c.line_offs;
        offs = c.offs;
        if (c.string) |q| {
            f.qipre = switch (q) {
                .single => "'",
                .double => "\"",
                .dollars => "$'",
                .back => "",
            };
            auto_quote = f.qipre[f.qipre.len - 1 ..];
            if (c.closed) f.qisuf = auto_quote.?;
        }
    }
    f.text = if (p.what == .math) giveUp(f.text) else takeBraces(f.text);
    found_ = f;
    outer = null;
    param_pre = "";
    const old = .{ wb, we, offs };
    const cs_text = f.text;
    // (offsets in the text are those of the line only if nothing was quoted)
    if (checkParam(cs_text)) |name| {
        outer = .{ .wb = old[0], .we = old[1], .offs = old[2] };
        found_.text = name;
    }
    param_flags = if (param_kind == .brace) (F_PARBR | if (param_nested) @as(u32, F_PARNEST) else 0) else 0;
    return &found_;
}
fn findPlaceAgain(prefix_only: bool) ?*Found {
    setLine(orig_line.items, orig_cs);
    return findPlace(prefix_only);
}
/// Is the cursor in the subscript of a parameter?
fn subscript(p: *Place, raw: []const u8) void {
    if (p.what == .math or p.what == .cond) return;
    const at = @min(cs - p.wb, raw.len);
    var depth: usize = 0;
    var open: ?usize = null;
    var i: usize = 0;
    if (p.command) while (i < at and raw[i] == '[') {
        i += 1;
    };
    while (i < at) {
        const ch = raw[i];
        if (ch == '\\' or ch == '\'' or ch == '"') {
            i = S.skipQuotedRaw(raw, i);
            continue;
        }
        if (ch == '[') {
            if (depth == 0) open = i;
            depth += 1;
        } else if (ch == ']' and depth > 0) depth -= 1;
        i += 1;
    }
    if (depth == 0) return;
    const o = open.?;
    var b = o;
    while (b > 0 and S.isNameChar(raw[b - 1])) b -= 1;
    p.what = .math;
    p.subscript = true;
    p.param = dup(raw[b..o]);
    const e = std.mem.indexOfScalarPos(u8, raw, at, ']') orelse raw.len;
    p.we = p.wb + e;
    p.wb += o + 1;
}
/// Does TAB expand this word rather than complete it?
/// Is TAB to expand the word rather than to complete it?
fn expands(raw: []const u8, at: usize) bool {
    const w = clean(raw, at);
    const t = w.text;
    const quoted_ = raw.len > 0 and raw[0] == '"';
    var no_glob = false;
    if (t.at(0, '=')) {
        const rest = t.s[1..];
        const path = S.getVar("PATH") orelse "";
        if (rest.len > 0 and S.findCmd(al(), rest, path) != null) {
            if (Z.opt(.recexact)) return true;
            var n: usize = 0;
            if (C.special(al(), "commands")) |v| for (v.keys orelse &.{}) |x| {
                n += @intFromBool(starts(u8, x, rest));
            };
            if (n == 1) return true;
        }
    }
    var q: usize = 0;
    if (!quoted_) while (q < w.offs) {
        // a parameter with the cursor right behind it
        while (q < t.s.len and !t.at(q, '$')) q += 1;
        if (q >= t.s.len or q + 1 < t.s.len and std.mem.indexOfScalar(u8, "([", t.s[q + 1]) != null) break;
        q += 1;
        if (q < t.s.len and t.s[q] == '{') {
            q = S.skipQuotedRaw(t.s, q - 1);
            if (q <= t.s.len and t.s[q - 1] == '}' and q == w.offs) return true;
            q = @min(q, t.s.len);
        } else {
            while (q < t.s.len and std.mem.indexOfScalar(u8, "^=~", t.s[q]) != null) q += 1;
            if (q + 1 < t.s.len and (t.s[q] == '#' or t.s[q] == '+') and t.s[q + 1] != '$') q += 1;
            const from = q;
            if (q < t.s.len) {
                if (std.mem.indexOfScalar(u8, "?*$-!@", t.s[q]) != null) q += 1 else if (std.ascii.isDigit(t.s[q])) {
                    while (q < t.s.len and std.ascii.isDigit(t.s[q])) q += 1;
                } else while (q < t.s.len and S.isNameChar(t.s[q])) q += 1;
            }
            if (q == w.offs and (from < t.s.len and std.ascii.isDigit(t.s[from]) or isParam(t.s[from..q]))) return true;
        }
        no_glob = true;
    };
    if (!no_glob) for (t.s, t.on) |ch, on| if (on and (ch == '`' or ch == '$')) return true;
    return !Z.opt(.globcomplete) and hasWilds(t);
}
/// Does this name belong to one parameter only?
fn isParam(p: []const u8) bool {
    var n: usize = 0;
    var exact = false;
    for (C.special(al(), "parameters").?.keys.?) |x| if (starts(u8, x, p)) {
        n += 1;
        exact = exact or x.len == p.len;
    };
    return exact and (n == 1 or !in_menu and Z.opt(.recexact));
}
fn hasWilds(t: Text) bool {
    const s = t.s;
    if (s.len == 1 and (s[0] == '[' or s[0] == ']')) return false;
    var i: usize = 0;
    if (starts(u8, s, "%?")) i = 2;
    if (starts(u8, s, "~[")) if (std.mem.indexOfScalar(u8, s, ']')) |e| {
        i = e + 1;
    };
    while (i < s.len) : (i += 1) {
        if (!t.on[i]) continue;
        const ch = s[i];
        if (ch == '$') {
            i += 1;
            if (i < s.len and s[i] == '{') {
                i = S.skipQuotedRaw(s, i - 1) - 1;
            } else if (i < s.len and s[i] != '$') {
                while (i < s.len and std.mem.indexOfScalar(u8, "^=~", s[i]) != null) i += 1;
                if (i < s.len and s[i] == '#') i += 1;
                if (!(i < s.len and (s[i] == '*' or s[i] == '?'))) i -= 1;
            }
            continue;
        }
        const end: u8 = switch (ch) {
            '#', '^' => if (Z.opt(.extendedglob)) return true else continue,
            '*', '|', '?' => return true,
            '[' => ']',
            '<' => '>',
            '{' => if (Z.opt(.ignorebraces)) continue else '}',
            '(' => if (i + 1 < s.len and s[i + 1] == ':') ')' else continue,
            else => continue,
        };
        var depth: usize = 0;
        for (s[i..], t.on[i..]) |x, on| if (on) {
            if (x == ch) depth += 1;
            if (x == end) depth -= 1;
            if (depth == 0) return true;
        };
    }
    return false;
}

/// Put what the word stands for in its place; `list`: only show it. Did it change?
fn expandHere(list: bool) bool {
    setLine(L.text_(), L.cursor_());
    orig_line.items.len = 0;
    orig_line.pushSlice(line.items);
    orig_cs = cs;
    if (findPlace(false) == null) return false;
    const b = if (outer) |o| o.wb else found_.p.wb;
    const n = found_.raw.len;
    toOriginal();
    const word = dup(line.items[b..@min(line.items.len, b + n)]);
    if (word.len == 0) return false;
    const got = blk: {
        const keep = .{ S.hush, S.flow, S.last_status, Z.opt(.nullglob) };
        S.hush = true;
        Z.setOpt(.nullglob, true);
        defer {
            S.hush = keep[0];
            S.flow = keep[1];
            S.last_status = keep[2];
            Z.setOpt(.nullglob, keep[3]);
        }
        break :blk S.expandWords(al(), &.{word}, false) catch return false;
    };
    if (got.len == 0 or got.len == 1 and same(got[0], word)) return false;
    if (list) {
        showWords(got);
        return true;
    }
    cs = b;
    delete(word.len);
    for (got, 0..) |x, i| {
        insert(backQuote(x), true);
        if (got.len > 1 and i + 1 <= got.len) insert(" ", true);
    }
    publish();
    return true;
}
/// Run the function of the widget with its parameters.
fn call(func: []const u8, args: Args, f: *Found, had: ?usize) void {
    const p = f.p;
    var saved: [names.len + 1]?std.StringHashMapUnmanaged(S.Var).KV = undefined;
    const all = names ++ .{"compstate"};
    for (all, 0..) |n, i| saved[i] = S.vars.fetchRemove(n);
    defer {
        for (all, 0..) |n, i| {
            S.dropVar(n);
            if (saved[i]) |kv| S.vars.put(u.alloc, kv.key, kv.value) catch {};
        }
    }
    const st = S.getOrCreateVar("compstate") orelse return;
    S.setArr(st, S.newArr(true));
    var context: []const u8 = "command";
    var words = f.words;
    var cur = f.pos + 1;
    if (param_kind != .none) {
        context = if (param_kind == .brace) "brace_parameter" else "parameter";
    } else if (p.what == .name) {
        context = "assign_parameter";
    } else if (p.what == .math) {
        context = if (p.subscript) "subscript" else "math";
        if (p.subscript) putState("parameter", p.param);
        words = &.{};
        cur = 0;
    } else if (p.command) {
        context = "command";
    } else if (p.redirect) |r| {
        context = "redirect";
        putState("redirect", r);
    } else if (p.what == .value) {
        context = if (p.array) "array_value" else "value";
        putState("parameter", p.param);
        if (!p.array and p.pos > 0) {
            // an argument of typeset and the like
            words = words[1..];
            cur -= 1;
        }
    } else if (p.what == .cond) context = "condition";
    putState("context", context);
    putWords(words);
    S.setArrayVar("redirections", p.redirects);
    put("CURRENT", fmt("{d}", .{cur}));
    if (S.vars.getPtr("CURRENT")) |v| v.integer = true;
    if (instring) |q| {
        putState("quote", f.qipre);
        putState("quoting", switch (q) {
            .single => "single",
            .double => "double",
            .dollars => "dollars",
            .back => "",
        });
    } else if (in_backtick) {
        putState("quote", "`");
        putState("quoting", "backtick");
    }
    const math = p.what == .math;
    const inside = Z.opt(.completeinword);
    const at = if (inside) @min(offs, f.text.s.len) else f.text.s.len;
    const pre = if (math) f.text.s[0..at] else quote(f.text.part(0, at), quotes[0]);
    const suf = if (math) f.text.s[at..] else quote(f.text.part(at, f.text.s.len), quotes[0]);
    put("PREFIX", pre);
    put("SUFFIX", suf);
    var ipre: []const u8 = "";
    var isuf: []const u8 = "";
    if (outer) |o| {
        ipre = dup(line.items[@min(o.wb, wb)..wb]);
        isuf = dup(line.items[we..@max(o.we, we)]);
        wb = o.wb;
        we = o.we;
        offs = o.offs;
    }
    put("IPREFIX", ipre);
    put("ISUFFIX", isuf);
    put("QIPREFIX", f.qipre);
    put("QISUFFIX", f.qisuf);
    orig_pre = f.qipre.len + ipre.len + pre.len;
    orig_suf = f.qisuf.len + isuf.len + suf.len;
    putState("list", fmt("{s}{s}{s}", .{ switch (use_list) {
        0 => @as([]const u8, ""),
        1 => "list",
        2 => "autolist",
        else => "ambiguous",
    }, if (Z.opt(.listpacked)) " packed" else "", if (Z.opt(.listrowsfirst)) " rows" else "" }));
    if (use_line != 0) putState("insert", fmt("{s}{s}", .{ if (use_line < 0) "tab " else "", switch (use_menu) {
        0 => @as([]const u8, if (Z.opt(.automenu)) "automenu-unambiguous" else "unambiguous"),
        1 => "menu",
        else => "automenu",
    } }));
    putState("exact", if (Z.opt(.recexact)) "accept" else "");
    putState("to_end", if (move_to_end == 1) "single" else "match");
    if (Z.opt(.globcomplete)) putState("pattern_match", "*");
    putState("pattern_insert", "menu");
    if (Z.opt(.alwayslastprompt)) putState("last_prompt", "yes");
    putState("list_max", S.getVar("LISTMAX") orelse "100");
    putState("all_quotes", quoteNames());
    if (have_old and last_count > 0) {
        putState("old_list", if (list_shown) "shown" else "yes");
        if (had) |k| putState("old_insert", fmt("{d}", .{k + 1}));
    }
    putState("vared", L.varedName() orelse "");
    stale = true;
    const body = S.funcs.get(func) orelse return;
    active = true;
    const xtrace = S.opt_x;
    S.opt_x = false;
    status = L.callInside(body, std.mem.concat(al(), []const u8, &.{ &.{func}, args }) catch return);
    S.opt_x = xtrace;
    active = false;
    freshen();
    M.al = al();
    // what the function wants to be done
    const l = state("list");
    use_list = if (starts(u8, l, "list")) 1 else if (starts(u8, l, "auto")) 2 else if (starts(u8, l, "ambig")) 3 else 0;
    force_list = has(l, "force");
    only_expl = @as(u8, @intFromBool(has(l, "expl"))) | @as(u8, if (has(l, "messages")) 2 else 0);
    start_auto = false;
    const ins = state("insert");
    ins_space = false;
    if (has(ins, "tab")) use_line = -1 else if (same(ins, "unambig") or same(ins, "unambiguous") or same(ins, "automenu-unambiguous")) {
        use_line = 1;
        use_menu = 0;
    } else if (same(ins, "all")) {
        use_line = 2;
        use_menu = 0;
    } else if (ins.len > 0 and std.ascii.isDigit(ins[0])) {
        use_line = 1;
        use_menu = 3;
        var e: usize = 0;
        while (e < ins.len and std.ascii.isDigit(ins[e])) e += 1;
        ins_num = S.parseInt(ins[0..e]) orelse 1;
        ins_space = ins[ins.len - 1] == ' ';
    } else {
        use_line = 1;
        if (starts(u8, ins, "menu")) use_menu = 1 else if (starts(u8, ins, "auto")) use_menu = 2 else {
            use_line = 0;
            use_menu = 0;
            start_auto = Z.opt(.automenu);
            last_ambig = @intFromBool(start_auto);
        }
        if (use_line != 0) if (std.mem.indexOfScalar(u8, ins, ':')) |k| {
            ins_num = S.parseInt(ins[k + 1 ..]) orelse 1;
        };
    }
    start_auto = start_auto or same(ins, "automenu-unambiguous");
    if (first_exact != .none and !same(state("exact"), "accept")) first_exact = .none;
    const end = state("to_end");
    move_to_end = if (end.len == 0) 0 else if (same(end, "single")) 1 else if (same(end, "always")) 3 else 2;
    old_list = have_old and last_count > 0 and same(state("old_list"), "keep");
    old_ins = old_list and had != null and same(state("old_insert"), "keep");
    pattern_insert = if (same(state("pattern_insert"), "menu")) "menu" else "";
    const pm = state("pattern_match");
    if (pm.len > 0 and !Z.opt(.globcomplete)) has_pattern = true;
    const max = state("list_max");
    list_max = S.parseInt(max) orelse 0;
    last_prompt = state("last_prompt").len > 0;
}
var list_max: i64 = 0;
var last_prompt = true;

// ===================== the list =====================
pub fn keepsList() bool {
    return true;
}
var selected: ?usize = null; // in a menu: the number of the match

fn showList() void {
    want_list = false;
    const list = T.make(al(), groups, only_expl, if (selected) |k| flat[k].num else 0, false);
    if (list.rows.len == 0) {
        list_shown = false;
        return L.hideBelow();
    }
    const rows = L.screenRows();
    const paged = S.getVar("LISTPROMPT") != null and selected == null;
    if (menu.asked == 0 and selected == null and !paged and (list_max > 0 and list.count >= list_max or list_max < 0 and list.rows.len <= -list_max or list_max == 0 and list.rows.len >= rows)) {
        const q = if (only_expl == 0) fmt("zsh: do you wish to see all {d} possibilities ({d} lines)? ", .{ list.count, list.rows.len }) else fmt("zsh: do you wish to see all {d} lines? ", .{list.rows.len});
        L.show();
        const yes = L.askBelow(q);
        menu.asked = if (yes) 1 else 2;
        if (!yes) return L.hideBelow();
    }
    list_shown = true;
    if (last_prompt and list.rows.len + L.lineRows() <= rows) return L.showBelow(T.text(al(), list.rows), list.rows.len);
    // too long: it goes by, and the line comes again under it
    L.show();
    L.leave();
    if (paged) {
        const prompt = S.getVar("LISTPROMPT") orelse "";
        var i: usize = 0;
        var left = rows -| 1;
        while (i < list.rows.len) {
            const n = @min(@max(left, 1), list.rows.len - i);
            L.print(cat(&.{ T.text(al(), list.rows[i .. i + n]), "\r\n" }));
            i += n;
            if (i >= list.rows.len) break;
            L.print(T.status(al(), if (prompt.len > 0) prompt else "%SAt %p: Hit TAB for more, or the character to insert%s", i, list.rows.len, i, list.count, i < rows));
            const w = L.nextWidget("listscroll") orelse "";
            L.print("\r\x1b[K");
            if (isCompleter(w)) left = rows -| 1 else if (same(w, "accept-line") or same(w, "down-line-or-history") or same(w, "down-history")) left = 1 else {
                if (!same(w, "send-break") and !same(w, "accept-search")) L.againKeys();
                break;
            }
        }
    } else L.print(cat(&.{ T.text(al(), list.rows), "\r\n" }));
    list_shown = false;
}

// ===================== choosing from the list =====================
const Undo = struct { line: []const u8, cs: usize, menu: Menu, accepted: usize, brbeg: ?*M.Brace, sel: usize };
fn select(widget: bool) u8 {
    _ = widget;
    var undo = u.Vec(Undo).init(al());
    if (menu.cur == null or flat.len == 0) return 1;
    var sel = menu.cur.?;
    var top: usize = 0;
    var wish: ?usize = null;
    var search = u.Vec(u8).init(al());
    var searching: enum { no, forward, back } = .no;
    var failed = false;
    var interactive = false;
    if (S.getVar("MENUMODE")) |m| if (starts(u8, m, "search")) {
        searching = if (has(m, "back")) .back else .forward;
    } else if (same(m, "interactive")) {
        interactive = true;
    };
    defer selected = null;
    only_expl = 0;
    var st: u8 = 0;
    var keep = false;
    while (true) {
        selected = sel;
        menu.cur = sel;
        const list = T.make(al(), groups, 0, flat[sel].num, true);
        const spot = T.find(list, flat[sel].num) orelse {
            selected = null;
            publish();
            showList();
            return 0;
        };
        if (wish == null) wish = spot.col;
        // the part of the list that fits
        const prompt = S.getVar("MENUPROMPT");
        L.setMessage(switch (searching) {
            .no => "",
            else => fmt("{s}isearch{s}: {s}", .{ if (failed) "failed " else "", if (searching == .back) " backward" else "", search.items }),
        });
        publish();
        const space = @max(1, L.screenRows() -| L.lineRows() -| @intFromBool(searching != .no));
        const room = if (list.rows.len > space and prompt != null) @max(1, space - 1) else space;
        if (list.rows.len > space) {
            const step: usize = if (S.getVar("MENUSCROLL")) |v| blk: {
                const n = S.parseInt(v) orelse 1;
                break :blk if (n > 0) @intCast(n) else if (n == 0) @max(1, room / 2) else @intCast(@max(1, @as(i64, @intCast(room)) + n));
            } else 1;
            while (spot.row < top) top -|= step;
            while (spot.row >= top + room) top += step;
            top = @min(top, list.rows.len - room);
            var text = T.text(al(), list.rows[top .. top + room]);
            if (prompt) |p| text = cat(&.{ text, "\r\n", T.status(al(), if (p.len > 0) p else "%SScrolling active: current selection at %p%s", spot.row + 1, list.rows.len, flat[sel].num, list.count, top == 0 and spot.row == 0) });
            L.showBelow(text, @min(room + @intFromBool(prompt != null), space));
        } else L.showBelow(T.text(al(), list.rows), list.rows.len);
        list_shown = true;
        L.show();
        const w = L.nextWidget("menuselect") orelse "send-break";
        const eq = same;
        const cur = spot;
        const typed = L.typed();
        if (w.len == 0) {
            // an unknown key: the match stays, and so does the list
            L.bell();
            in_menu = false;
            last_ambig = 0;
            doSingle(flat[sel]);
            keep = true;
            break;
        }
        if (eq(w, "send-break")) {
            L.bell();
            st = 1;
            toOriginal();
            keep = false;
            break;
        } else if (searching != .no and eq(w, "self-insert")) {
            search.pushSlice(typed);
            const hit = T.search(list, search.items, cur, searching == .back, false);
            failed = hit == null;
            if (hit) |h| sel = numbered(h) orelse sel;
            wish = null;
        } else if (searching != .no and (eq(w, "backward-delete-char") or eq(w, "vi-backward-delete-char"))) {
            search.items.len -|= 1;
            while (search.items.len > 0 and search.items[search.items.len - 1] & 0xc0 == 0x80) search.items.len -= 1;
            failed = false;
            continue;
        } else if (eq(w, "history-incremental-search-forward") or eq(w, "history-incremental-search-backward")) {
            const back = eq(w, "history-incremental-search-backward");
            if (searching != .no and search.items.len > 0) {
                const hit = T.search(list, search.items, cur, back, true);
                failed = hit == null;
                if (hit) |h| sel = numbered(h) orelse sel;
                wish = null;
            }
            searching = if (back) .back else .forward;
        } else if (eq(w, "accept-line") or eq(w, "accept-search")) {
            if (searching != .no) {
                searching = .no;
                continue;
            }
            in_menu = false;
            last_ambig = 0;
            doSingle(flat[sel]);
            break;
        } else if (eq(w, "accept-and-hold") or eq(w, "accept-and-menu-complete")) {
            undo.push(.{ .line = dup(line.items), .cs = cs, .menu = menu, .accepted = accepted, .brbeg = br_beg, .sel = sel });
            acceptLast();
            menuStep(1);
            sel = menu.cur.?;
            wish = null;
            continue;
        } else if (eq(w, "accept-and-infer-next-history") or interactive and eq(w, "self-insert")) {
            // go on with what is there now
            if (eq(w, "self-insert")) toOriginal();
            in_menu = false;
            doSingle(flat[sel]);
            publish();
            invalidate();
            L.againKeysAs(if (eq(w, "self-insert")) typed else "\t");
            return 0;
        } else if (eq(w, "undo")) {
            if (undo.items.len == 0) {
                toOriginal();
                break;
            }
            const x = undo.items[undo.items.len - 1];
            undo.items.len -= 1;
            setLine(x.line, x.cs);
            menu = x.menu;
            accepted = x.accepted;
            br_beg = x.brbeg;
            sel = x.sel;
            wish = null;
            continue;
        } else if (eq(w, "redisplay") or eq(w, "clear-screen")) {
            _ = L.runNamed(w);
            continue;
        } else if (isCompleter(w) and !eq(w, "list-choices") and !eq(w, "delete-char-or-list")) {
            menuStep(if (eq(w, "reverse-menu-complete")) -1 else 1);
            sel = menu.cur.?;
            wish = null;
            searching = .no;
            continue;
        } else {
            const moves = std.StaticStringMap(T.Move).initComptime(.{
                .{ "down-history", .down },                     .{ "down-line-or-history", .down },      .{ "down-line-or-search", .down },          .{ "vi-down-line-or-history", .down },
                .{ "up-history", .up },                         .{ "up-line-or-history", .up },          .{ "up-line-or-search", .up },              .{ "vi-up-line-or-history", .up },
                .{ "forward-char", .right },                    .{ "vi-forward-char", .right },          .{ "backward-char", .left },                .{ "vi-backward-char", .left },
                .{ "forward-word", .page_down },                .{ "vi-forward-word", .page_down },      .{ "emacs-forward-word", .page_down },      .{ "vi-forward-word-end", .page_down },
                .{ "backward-word", .page_up },                 .{ "vi-backward-word", .page_up },       .{ "emacs-backward-word", .page_up },       .{ "beginning-of-history", .top },
                .{ "end-of-history", .bottom },                 .{ "beginning-of-line", .first },        .{ "beginning-of-line-hist", .first },      .{ "vi-beginning-of-line", .first },
                .{ "beginning-of-buffer-or-history", .first },  .{ "end-of-line", .last },               .{ "end-of-line-hist", .last },             .{ "vi-end-of-line", .last },
                .{ "end-of-buffer-or-history", .last },         .{ "vi-forward-blank-word", .next_group }, .{ "vi-forward-blank-word-end", .next_group }, .{ "vi-backward-blank-word", .prev_group },
            });
            const mv = moves.get(w) orelse {
                // some other command: the match stays, and the command is done
                L.againKeys();
                in_menu = false;
                last_ambig = 0;
                doSingle(flat[sel]);
                break;
            };
            searching = .no;
            const got = T.move(list, cur, mv, &wish, room);
            sel = numbered(got) orelse sel;
        }
        doSingle(flat[sel]);
    }
    selected = null;
    L.setMessage("");
    publish();
    if (!keep) {
        L.hideBelow();
        list_shown = false;
        const s = L.suffix_len;
        invalidate();
        L.suffix_len = s;
    }
    return st;
}
fn numbered(num: usize) ?usize {
    return if (num == 0 or num > flat.len) null else num - 1;
}

// ===================== without completion functions =====================
/// Words in columns, as a list under the line.
pub fn showWords(words: Args) void {
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var width: usize = 0;
    for (words) |w| width = @max(width, term.width(w));
    width += 2;
    const cols = L.screenCols();
    const n = @max(1, cols / width);
    const rows = (words.len + n - 1) / n;
    var o = u.Vec(u8).init(a);
    const max = @max(1, L.screenRows() -| L.lineRows());
    for (0..@min(rows, max)) |r| {
        if (r > 0) o.pushSlice("\r\n");
        var k = r;
        while (k < words.len) : (k += rows) {
            o.pushSlice(words[k]);
            if (k + rows < words.len) o.pushN(' ', width - term.width(words[k]));
        }
        o.pushSlice("\x1b[K");
    }
    L.showBelow(o.items, @min(rows, max));
}
/// The completion widgets without functions of zsh.
pub fn builtin(name: []const u8, args: Args) u8 {
    if (menu.cur != null and valid and in_menu and same(name, "accept-and-menu-complete")) {
        setLine(L.text_(), L.cursor_());
        acceptLast();
        menuStep(1);
        publish();
        return 0;
    }
    _ = args;
    if (same(name, "expand-word") or same(name, "list-expand")) {
        if (!expandHere(same(name, "list-expand"))) {
            L.bell();
            return 1;
        }
        return 0;
    }
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const text = a.dupe(u8, L.text_()) catch return 1;
    const at = L.cursor_();
    const got = B.completeLine(a, text, at);
    if (got.items.len == 0) {
        L.bell();
        return 1;
    }
    var n = got.items[0].insert.len;
    for (got.items) |it| {
        var k: usize = 0;
        while (k < @min(n, it.insert.len) and it.insert[k] == got.items[0].insert[k]) k += 1;
        n = k;
    }
    const list = same(name, "list-choices") or same(name, "delete-char-or-list");
    if (!list and got.items.len == 1) {
        const t = std.mem.concat(a, u8, &.{ got.items[0].insert, got.items[0].end }) catch return 1;
        L.change(got.start, at, t, got.start + t.len);
        return 0;
    }
    if (!list and n > at - got.start) {
        L.change(got.start, at, got.items[0].insert[0..n], got.start + n);
        L.bell();
        return 0;
    }
    var words = u.Vec([]const u8).init(a);
    for (got.items) |it| words.push(it.show);
    showWords(words.items);
    return 0;
}
