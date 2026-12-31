//! The words of a command line as zsh sees them: (z) and (Z) of ${...}, the word commands of the editor.
//! After Src/lex.c and bufferwords() in Src/hist.c of zsh 5.9 ((c) 1992-1997 Paul Falstad, zsh licence).
const std = @import("std");
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const Allocator = std.mem.Allocator;

pub const Mode = struct {
    comments: enum { none, keep, strip } = .none,
    newlines: bool = true, // a newline is a ; of its own
};
const Tok = enum { end, bad, word, assign, array, math, newline, semi, sep, open, close, both, redirect, bang, cond, cond_end, go, case, loop, other };
const reserved = std.StaticStringMap(Tok).initComptime(.{
    .{ "!", .other },     .{ "[[", .cond },     .{ "{", .go },         .{ "}", .other },     .{ "case", .case },  .{ "coproc", .other }, .{ "declare", .word },  .{ "do", .go },          .{ "done", .other },
    .{ "elif", .go },     .{ "else", .go },     .{ "end", .other },    .{ "esac", .other },  .{ "export", .word }, .{ "fi", .other },    .{ "float", .word },    .{ "for", .loop },       .{ "foreach", .loop },
    .{ "function", .other }, .{ "if", .other }, .{ "integer", .word }, .{ "local", .word },  .{ "nocorrect", .other }, .{ "readonly", .word }, .{ "repeat", .other }, .{ "select", .loop }, .{ "then", .go },
    .{ "time", .other },  .{ "typeset", .word }, .{ "until", .other }, .{ "while", .other },
});
const Lexer = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    mode: Mode,
    cmd: bool = true, // a command may start here
    cond: u8 = 0,
    infor: u8 = 0,
    inside: bool = false, // in the (( )) of for
    text: []const u8 = "",
    has_text: bool = false, // it is a string, not an operator
    joined: bool = false,

    fn at(l: *Lexer, k: usize) u8 {
        return if (l.i + k < l.s.len) l.s[l.i + k] else 0;
    }
    fn op(l: *Lexer, from: usize, n: usize, t: Tok, name: []const u8) Tok {
        l.i += n;
        const digits = l.s[from .. l.i - n];
        l.text = if (digits.len > 0) std.mem.concat(l.a, u8, &.{ digits, name }) catch name else name;
        return t;
    }
    fn string(l: *Lexer, from: usize, t: Tok) Tok {
        l.has_text = true;
        l.text = l.s[from..l.i];
        if (l.joined) l.text = std.mem.replaceOwned(u8, l.a, l.text, "\\\n", "") catch l.text;
        return t;
    }
    /// The end of an expression: at the `end` that belongs to it, or null.
    fn expression(l: *Lexer, from: usize, end: u8) ?usize {
        var i = from;
        var depth: usize = 0;
        while (i < l.s.len) {
            const ch = l.s[i];
            if (depth == 0 and ch == end) return i;
            switch (ch) {
                '\\' => i += 1,
                '(' => if (end != ']') {
                    depth += 1;
                },
                ')' => if (end != ']') {
                    depth -|= 1;
                },
                '[' => if (end == ']') {
                    depth += 1;
                },
                ']' => if (end == ']') {
                    depth -|= 1;
                },
                '`' => {
                    i += 1;
                    while (i < l.s.len and l.s[i] != '`') i += if (l.s[i] == '\\') 2 else 1;
                },
                '$' => if (i + 1 < l.s.len and (l.s[i + 1] == '(' or l.s[i + 1] == '{')) {
                    i = P.closing(l.a, l.s, i + 1, true) orelse return null;
                    continue;
                },
                else => {},
            }
            i += 1;
        }
        return null;
    }
    fn numbers(l: *Lexer, from: usize) ?usize {
        var i = from + 1;
        while (i < l.s.len and std.ascii.isDigit(l.s[i])) i += 1;
        if (i >= l.s.len or l.s[i] != '-') return null;
        i += 1;
        while (i < l.s.len and std.ascii.isDigit(l.s[i])) i += 1;
        return if (i < l.s.len and l.s[i] == '>') i + 1 else null;
    }

    fn next(l: *Lexer) Tok {
        l.has_text = false;
        l.joined = false;
        l.text = "";
        while (l.i < l.s.len) {
            if (l.s[l.i] == ' ' or l.s[l.i] == '\t') l.i += 1 else if (l.s[l.i] == '\\' and l.at(1) == '\n') l.i += 2 else break;
        }
        if (l.i >= l.s.len) return .end;
        const from = l.i;
        if (l.inside) {
            if (l.expression(from, if (l.infor > 0) ';' else ')')) |e| {
                l.i = e;
                _ = l.string(from, .math);
                l.i += 1;
                if (l.infor > 0) {
                    l.infor -= 1;
                    return .math;
                }
                if (l.at(0) == ')') {
                    l.i += 1;
                    l.inside = false;
                    return .other;
                }
            }
            l.i = l.s.len;
            return l.string(from, .bad);
        }
        var fd: usize = 0;
        if (std.ascii.isDigit(l.s[from]) and (l.at(1) == '<' or l.at(1) == '>' or l.at(1) == '&' and l.at(2) == '>')) fd = 1;
        l.i += fd;
        const d = l.at(1);
        const e = l.at(2);
        switch (l.at(0)) {
            '#' => if (l.mode.comments != .none) {
                l.i = std.mem.indexOfScalarPos(u8, l.s, l.i, '\n') orelse l.s.len;
                if (l.mode.comments == .keep) return l.string(from, .word);
                if (l.i >= l.s.len) return .end;
                l.i += 1;
                return .newline;
            },
            '\n' => {
                l.i += 1;
                return .newline;
            },
            ';' => return if (d == ';') l.op(from, 2, .sep, ";;") else if (d == '&') l.op(from, 2, .sep, ";&") else if (d == '|') l.op(from, 2, .sep, ";|") else l.op(from, 1, .semi, ";"),
            '&' => {
                if (d == '&') return l.op(from, 2, .sep, "&&");
                if (d == '!' or d == '|') return l.op(from, 2, .sep, "&|");
                if (d != '>') return l.op(from, 1, .sep, "&");
                if (e == '!' or e == '|') return l.op(from, 3, .redirect, "&>|");
                if (e != '>') return l.op(from, 2, .redirect, "&>");
                return if (l.at(3) == '!' or l.at(3) == '|') l.op(from, 4, .redirect, ">>&|") else l.op(from, 3, .redirect, ">>&");
            },
            '|' => return if (d == '|') l.op(from, 2, .sep, "||") else if (d == '&') l.op(from, 2, .sep, "|&") else l.op(from, 1, .sep, "|"),
            '(' => {
                if (d == '(' and l.infor > 0) {
                    l.inside = true;
                    return l.op(from, 2, .math, "((");
                }
                if (d == '(' and l.cmd) {
                    const end = l.expression(l.i + 2, ')') orelse {
                        l.i = l.s.len;
                        return l.string(from, .bad);
                    };
                    if (end + 1 < l.s.len and l.s[end + 1] == ')') {
                        l.i = end + 2;
                        return l.string(from, .math);
                    }
                    return l.op(from, 1, .open, "(");
                }
                if (d == ')') return l.op(from, 2, .both, "()");
                if (l.cond == 1 or l.cmd) return l.op(from, 1, .open, "(");
            },
            ')' => return l.op(from, 1, .close, ")"),
            '<' => if (d == '(') {
                l.i = from;
            } else if (d == '>') return l.op(from, 2, .redirect, "<>") else if (d == '<') {
                if (e == '(') return l.op(from, 1, .redirect, "<");
                return if (e == '<') l.op(from, 3, .redirect, "<<<") else if (e == '-') l.op(from, 3, .redirect, "<<-") else l.op(from, 2, .redirect, "<<");
            } else if (d == '&') return l.op(from, 2, .redirect, "<&") else if (l.numbers(l.i) != null) {
                l.i = from;
            } else return l.op(from, 1, .redirect, "<"),
            '>' => {
                if (d == '(') {
                    l.i = from;
                } else if (d == '&') {
                    return if (e == '!' or e == '|') l.op(from, 3, .redirect, "&>|") else l.op(from, 2, .redirect, ">&");
                } else if (d == '!' or d == '|') return l.op(from, 2, .redirect, ">|") else if (d == '>') {
                    if (e == '&') return if (l.at(3) == '!' or l.at(3) == '|') l.op(from, 4, .redirect, ">>&|") else l.op(from, 3, .redirect, ">>&");
                    if (e == '!' or e == '|') return l.op(from, 3, .redirect, ">>|");
                    return if (e == '(') l.op(from, 1, .redirect, ">") else l.op(from, 2, .redirect, ">>");
                } else return l.op(from, 1, .redirect, ">");
            },
            else => {},
        }
        l.i = from;
        return l.word();
    }
    fn word(l: *Lexer) Tok {
        const s = l.s;
        const from = l.i;
        var groups: usize = 0;
        var braces: usize = 0;
        var brackets: usize = 0;
        var kind: Tok = .word;
        var fresh: usize = from; // where = may start =(...)
        var loose = false; // the last } has no {
        while (l.i < s.len) {
            const i = l.i;
            const was_loose = loose;
            loose = false;
            switch (s[i]) {
                ' ', '\t', '\n' => if (groups == 0) {
                    loose = was_loose;
                    break;
                },
                ';', '&' => {
                    loose = was_loose;
                    break;
                },
                '|' => if (groups == 0) {
                    loose = was_loose;
                    break;
                },
                ')' => {
                    if (groups == 0) {
                        loose = was_loose;
                        break;
                    }
                    groups -= 1;
                },
                '(' => {
                    if (i + 1 < s.len and s[i + 1] == ')') {
                        loose = was_loose;
                        break;
                    }
                    groups += 1;
                },
                '$' => if (i + 1 < s.len) switch (s[i + 1]) {
                    '(', '{' => {
                        l.i = P.closing(l.a, s, i + 1, false) orelse {
                            l.i = s.len;
                            return l.string(from, .bad);
                        };
                        continue;
                    },
                    '[' => {
                        l.i = (l.expression(i + 2, ']') orelse {
                            l.i = s.len;
                            return l.string(from, .bad);
                        }) + 1;
                        continue;
                    },
                    '\'' => {
                        l.i += 2;
                        while (l.i < s.len and s[l.i] != '\'') l.i += if (s[l.i] == '\\') 2 else 1;
                        l.i = @min(l.i + 1, s.len);
                        continue;
                    },
                    else => {},
                },
                '[' => brackets += 1,
                ']' => brackets -|= 1,
                '{' => {
                    if (i == from and l.cmd) {
                        l.i += 1;
                        return l.string(from, .word);
                    }
                    braces += 1;
                },
                '}' => if (braces > 0) {
                    braces -= 1;
                } else {
                    loose = true;
                },
                '<', '>' => |ch| {
                    if (i + 1 < s.len and s[i + 1] == '(') {
                        l.i = P.closing(l.a, s, i + 1, false) orelse {
                            l.i = s.len;
                            return l.string(from, .bad);
                        };
                        continue;
                    }
                    const n = if (ch == '<') l.numbers(i) else null;
                    l.i = n orelse {
                        loose = was_loose;
                        break;
                    };
                    continue;
                },
                '=' => if (i == fresh) {
                    if (i + 1 < s.len and s[i + 1] == '(') {
                        l.i = P.closing(l.a, s, i + 1, false) orelse {
                            l.i = s.len;
                            return l.string(from, .bad);
                        };
                        continue;
                    }
                } else if (kind == .word and l.cmd and braces == 0 and brackets == 0 and isTarget(s[from..i])) {
                    if (i + 1 < s.len and s[i + 1] == '(') {
                        l.i += 2;
                        return l.string(from, .array);
                    }
                    kind = .assign;
                    fresh = i + 1;
                },
                '\\' => {
                    if (i + 1 < s.len and s[i + 1] == '\n') l.joined = true;
                    l.i = @min(i + 2, s.len);
                    continue;
                },
                '\'' => {
                    l.i = if (std.mem.indexOfScalarPos(u8, s, i + 1, '\'')) |e| e + 1 else s.len;
                    continue;
                },
                '"' => {
                    l.i += 1;
                    while (l.i < s.len and s[l.i] != '"') {
                        if (s[l.i] == '$' and l.i + 1 < s.len and (s[l.i + 1] == '(' or s[l.i + 1] == '{')) {
                            l.i = P.closing(l.a, s, l.i + 1, true) orelse s.len;
                        } else l.i += if (s[l.i] == '\\') 2 else 1;
                    }
                    l.i = @min(l.i + 1, s.len);
                    continue;
                },
                '`' => {
                    l.i += 1;
                    while (l.i < s.len and s[l.i] != '`') l.i += if (s[l.i] == '\\') 2 else 1;
                    l.i = @min(l.i + 1, s.len);
                    continue;
                },
                else => {},
            }
            l.i += 1;
        }
        l.i = @min(l.i, s.len);
        if (kind == .word and loose and l.i > from + 1) l.i -= 1; // {foo}
        return l.string(from, kind);
    }
};
/// Is it what may be before an = : name, name[...], a number, with a + at the end?
fn isTarget(s0: []const u8) bool {
    const s = if (std.mem.endsWith(u8, s0, "+")) s0[0 .. s0.len - 1] else s0;
    if (s.len == 0) return false;
    var i: usize = 0;
    if (std.ascii.isDigit(s[0])) {
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        return i == s.len;
    }
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] >= 0x80)) i += 1;
    if (i == 0) return false;
    if (i < s.len and s[i] == '[') {
        var depth: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '[') depth += 1;
            if (s[i] == ']') {
                depth -= 1;
                if (depth == 0) return i + 1 == s.len;
            }
        }
        return false;
    }
    return i == s.len;
}

pub fn words(a: Allocator, s: []const u8, mode: Mode) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    var l = Lexer{ .a = a, .s = s, .mode = mode };
    var array = false;
    var redirected = false;
    var old_cmd = true;
    var last: Tok = .semi;
    var last_text: []const u8 = "";
    var for_parts: u8 = 0;
    while (true) {
        const eq = std.mem.eql;
        if (l.cond > 0) l.cond = if (last == .cond or last == .open or eq(u8, last_text, "||") or eq(u8, last_text, "&&") or last == .bang) 1 else 2;
        var t = l.next();
        if (t == .word and l.has_text) {
            if (l.cmd or eq(u8, l.text, "}")) {
                if (reserved.get(l.text)) |r| t = r;
                if (t == .cond) l.cond = 1;
            } else if (l.cond > 0 and eq(u8, l.text, "]]")) {
                t = .cond_end;
                l.cond = 0;
            } else if (l.cond == 1 and eq(u8, l.text, "!")) t = .bang;
        }
        switch (t) {
            .newline, .semi, .sep, .open, .both, .go, .cond_end => l.cmd = true,
            .word, .array, .close, .case, .cond => l.cmd = false,
            else => {},
        }
        if (t != .math) l.infor = if (t == .loop and eq(u8, l.text, "for")) 2 else 0;
        if (t == .redirect or t == .loop) {
            redirected = true;
            old_cmd = l.cmd;
            l.cmd = false;
        } else if (redirected) {
            l.cmd = old_cmd;
            redirected = false;
        }
        if (t == .end) break;
        if (t == .close and array) {
            l.cmd = true;
            array = false;
        }
        if (t == .array) array = true;
        if (t == .newline) {
            if (mode.newlines) o.push(";");
        } else if (for_parts > 0 and l.has_text) {
            for_parts -= 1;
            if (t == .math) o.push(std.mem.concat(a, u8, &.{ l.text, ";" }) catch "") else if (l.text.len > 0) o.push(l.text);
            if (for_parts == 0) o.push("))");
        } else if (l.text.len > 0) o.push(l.text);
        if (l.inside and for_parts == 0) for_parts = 3;
        if (t == .bad) break;
        last = t;
        last_text = l.text;
    }
    return o.items;
}
