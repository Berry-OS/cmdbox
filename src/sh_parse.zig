// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_parse.zig - POSIX shell lexer and parser producing an AST
const std = @import("std");
const u = @import("util.zig");

/// Where trees are allocated; the caller decides how long they live.
pub var A: std.mem.Allocator = u.alloc;
/// Function definitions parsed so far.
pub var functions: usize = 0;

pub const Op = enum { in, out, append, dup_in, dup_out, rdwr, clobber, heredoc, herestr, both_out, both_append };

pub const HereDoc = struct {
    delim: []const u8,
    quoted: bool,
    strip: bool,
    body: []const u8 = "",
};

pub const Redir = struct {
    fd: i32,
    op: Op,
    word: []const u8 = "",
    fdvar: []const u8 = "",
    heredoc: ?*HereDoc = null,
};

pub const Assign = struct { name: []const u8, value: []const u8, append: bool = false };

pub const CaseItem = struct { patterns: [][]const u8, body: ?*Node, term: u8 = 0 }; // term: 0 ";;", 1 ";&" (fall through), 2 ";;&" (test next)

pub const Kind = enum { simple, pipeline, andor, list, subshell, group, if_, while_, until_, for_, case_, funcdef, dbracket, arith, for_arith, select_, time_, coproc, repeat_, anon, always, autoload };

pub const Node = struct {
    kind: Kind,
    line: u32 = 0,
    assigns: []Assign = &.{},
    words: [][]const u8 = &.{},
    redirs: []Redir = &.{},
    children: []*Node = &.{},
    ops: []u8 = &.{}, // list: ';', '&' or '!' (&!) per item; andor: '&' (&&) or '|' (||) per link
    negate: bool = false,
    name: []const u8 = "",
    cases: []CaseItem = &.{},
    has_in: bool = false, // for: explicit word list
    has_else: bool = false,
};

pub const ParseError = error{ Syntax, Incomplete };

const TokKind = enum { eof, newline, word, op, io_number };
const Tok = struct { kind: TokKind, text: []const u8 = "", line: u32 = 0 };

pub var err_msg: []const u8 = "";
/// The token at which parsing failed, for messages.
pub var err_token: []const u8 = "";
/// The quote or bracket that was still open at the end of the input (0: none).
pub var unclosed: u8 = 0;
/// bash lets functions have names that are not identifiers (foo-bar, a::b).
pub var any_func_name = false;
/// The syntax of zsh.
pub var zsh = false;

/// The end of a zsh number range <1-10> or <-> that starts at `at`.
pub fn rangeEnd(s: []const u8, at: usize) ?usize {
    var i = at + 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i >= s.len or s[i] != '-') return null;
    i += 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return if (i < s.len and s[i] == '>') i + 1 else null;
}

fn isFuncName(w: []const u8) bool {
    if (w.len == 0 or !zsh and std.ascii.isDigit(w[0])) return false;
    for (w) |ch| if (ch <= ' ' or (!zsh or ch == '$' or ch == '`') and std.mem.indexOfScalar(u8, "'\"\\`$=[]{}*?~#", ch) != null) return false;
    return true;
}

/// raw[at] is the "(" of a command or process substitution, or the "{" of ${...} (`dq`: inside
/// double quotes); returns the index after the bracket that closes it.
pub fn closing(a: std.mem.Allocator, raw: []const u8, at: usize, dq: bool) ?usize {
    var arena = u.Arena.init(a); // for the commands, which nobody needs
    defer arena.deinit();
    const outer = A;
    A = arena.allocator();
    defer A = outer;
    var p = Parser.init(raw);
    if (raw[at] == '{') return p.scanBrace(at, dq) catch null;
    return p.scanCmd(at) catch null;
}

/// The index after the ] of `$[ expression ]`; raw[at] is the [.
pub fn oldArith(raw: []const u8, at: usize) ?usize {
    var depth: usize = 0;
    for (raw[at..], at..) |ch, i| switch (ch) {
        '[' => depth += 1,
        ']' => {
            depth -= 1;
            if (depth == 0) return i + 1;
        },
        else => {},
    };
    return null;
}

pub const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    peeked: ?Tok = null,
    pending: u.Vec(*HereDoc),
    aliases: ?*const fn ([]const u8) ?[]const u8 = null,
    alias_depth: u32 = 0,
    any_alias: ?*const fn ([]const u8) ?[]const u8 = null, // alias -g
    comments: bool = true,
    args: bool = false, // zsh: past the command word, where "(" begins a pattern
    foreach: u32 = 0, // zsh: inside of foreach ... end
    alias_ok: bool = true, // next word is in command position
    eof_hit: bool = false,
    ended_by_eof: bool = false,
    last: Tok = .{ .kind = .eof },
    delta: isize = 0, // growth of src caused by alias splicing (to map pos back to the original text)

    pub fn init(src: []const u8) Parser {
        return .{ .src = src, .pending = u.Vec(*HereDoc).init(A) };
    }

    fn fail(self: *Parser, msg: []const u8) ParseError {
        err_msg = msg;
        err_token = if (self.last.kind == .newline) "newline" else self.last.text;
        return error.Syntax;
    }

    // ---------- lexer ----------
    fn isBlank(c: u8) bool {
        return c == ' ' or c == '\t';
    }

    fn isOpChar(c: u8) bool {
        return c == '|' or c == '&' or c == ';' or c == '<' or c == '>' or c == '(' or c == ')';
    }

    fn skipBlanks(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (isBlank(c)) {
                self.pos += 1;
            } else if (c == '\\' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\n') {
                self.pos += 2;
                self.line += 1;
            } else break;
        }
    }

    fn readHeredocBodies(self: *Parser) ParseError!void {
        for (self.pending.items) |hd| {
            var body = u.Vec(u8).init(A);
            var found = false;
            while (self.pos < self.src.len) {
                const eol = std.mem.indexOfScalarPos(u8, self.src, self.pos, '\n') orelse self.src.len;
                var ln = self.src[self.pos..eol];
                const had_nl = eol < self.src.len;
                self.pos = if (had_nl) eol + 1 else eol;
                self.line += 1;
                var cmp = ln;
                if (hd.strip) {
                    var k: usize = 0;
                    while (k < cmp.len and cmp[k] == '\t') k += 1;
                    cmp = cmp[k..];
                    ln = cmp;
                }
                if (std.mem.eql(u8, cmp, hd.delim)) {
                    found = true;
                    break;
                }
                body.pushSlice(ln);
                body.push('\n');
            }
            if (!found) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            hd.body = body.items;
        }
        self.pending.items.len = 0;
    }

    fn scanQuotedDq(self: *Parser, start: usize) ParseError!usize {
        // src[start] is the char after the opening quote; returns index after closing quote
        var i = start;
        while (i < self.src.len) {
            const c = self.src[i];
            if (c == '"') return i + 1;
            if (c == '\\' and i + 1 < self.src.len) {
                i += 2;
                continue;
            }
            if (c == '$' and i + 1 < self.src.len) {
                const n = self.src[i + 1];
                if (n == '(') {
                    i = try self.scanCmd(i + 1);
                    continue;
                }
                if (n == '{') {
                    i = try self.scanBrace(i + 1, true);
                    continue;
                }
            }
            if (c == '`') {
                i = try self.scanBacktick(i + 1);
                continue;
            }
            i += 1;
        }
        self.eof_hit = true;
        unclosed = '"';
        return error.Incomplete;
    }

    /// src[at] is the "(" of a command: like scanParen(), but where the text may have brackets
    /// or quotes that do not count (case patterns, comments, here-documents) it is parsed.
    fn scanCmd(self: *Parser, at: usize) ParseError!usize {
        const simple = self.scanParen(at);
        const text = self.src[at..(if (simple) |e| e else |_| self.src.len)];
        const arith = at + 1 < self.src.len and self.src[at + 1] == '(';
        if (!arith and (std.mem.indexOf(u8, text, "case") != null or std.mem.indexOfScalar(u8, text, '#') != null or std.mem.indexOf(u8, text, "<<") != null)) {
            if (self.scanList(at + 1, ")")) |e| return e;
        }
        return simple;
    }

    /// The end of a list of commands that starts at `from` and is closed by `end`.
    fn scanList(self: *Parser, from: usize, end: []const u8) ?usize {
        const defs = functions;
        defer functions = defs;
        const token = err_token;
        defer err_token = token;
        var p = Parser.init(self.src);
        p.pos = from;
        p.line = self.line;
        _ = p.parseList(true) catch return null;
        const t = p.take() catch return null;
        return if (std.mem.eql(u8, t.text, end) and t.kind != .eof) p.pos else null;
    }

    // src[at] == '(' ; returns index after matching ')'
    fn scanParen(self: *Parser, at: usize) ParseError!usize {
        var depth: usize = 0;
        var i = at;
        while (i < self.src.len) {
            const c = self.src[i];
            switch (c) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return i + 1;
                },
                '\'' => {
                    i += 1;
                    while (i < self.src.len and self.src[i] != '\'') i += 1;
                },
                '"' => {
                    i = (try self.scanQuotedDq(i + 1)) - 1;
                },
                '\\' => i += 1,
                '`' => {
                    i = (try self.scanBacktick(i + 1)) - 1;
                },
                else => {},
            }
            i += 1;
        }
        self.eof_hit = true;
        return error.Incomplete;
    }

    fn scanBrace(self: *Parser, at: usize, dq: bool) ParseError!usize {
        if (at + 1 < self.src.len and std.mem.indexOfScalar(u8, " \t\n|", self.src[at + 1]) != null) {
            // ${ commands; } and ${| commands; }
            if (self.scanList(at + 1 + @as(usize, @intFromBool(self.src[at + 1] == '|')), "}")) |e| return e;
            self.eof_hit = true;
            unclosed = '}';
            return error.Incomplete;
        }
        // in "${x:-it's}" the quote is an ordinary character, in "${x#'a'}" it is not
        var literal = false;
        if (dq) {
            var k = at + 1;
            while (k < self.src.len and (std.ascii.isAlphanumeric(self.src[k]) or std.mem.indexOfScalar(u8, "_!@*[]", self.src[k]) != null)) k += 1;
            if (k < self.src.len and self.src[k] == ':') k += 1;
            literal = k < self.src.len and std.mem.indexOfScalar(u8, "-+=?", self.src[k]) != null;
        }
        var depth: usize = 0;
        var i = at;
        while (i < self.src.len) {
            const c = self.src[i];
            switch (c) {
                // zsh: within quotes only those of ${...} count
                '{' => if (i == at or !(zsh and dq)) {
                    depth += 1;
                },
                '}' => {
                    depth -= 1;
                    if (depth == 0) return i + 1;
                },
                '\'' => if (!literal and !(zsh and dq)) {
                    i += 1;
                    while (i < self.src.len and self.src[i] != '\'') i += 1;
                },
                '"' => {
                    i = (try self.scanQuotedDq(i + 1)) - 1;
                },
                '\\' => i += 1,
                '$' => {
                    if (i + 1 < self.src.len and self.src[i + 1] == '(') {
                        i = (try self.scanCmd(i + 1)) - 1;
                    } else if (zsh and dq and i + 1 < self.src.len and self.src[i + 1] == '{') {
                        i = (try self.scanBrace(i + 1, true)) - 1;
                    }
                },
                else => {},
            }
            i += 1;
        }
        self.eof_hit = true;
        return error.Incomplete;
    }

    fn scanBacktick(self: *Parser, start: usize) ParseError!usize {
        var i = start;
        while (i < self.src.len) {
            if (self.src[i] == '\\') {
                i += 2;
                continue;
            }
            if (self.src[i] == '`') return i + 1;
            i += 1;
        }
        self.eof_hit = true;
        return error.Incomplete;
    }

    fn scanWord(self: *Parser) ParseError!Tok {
        const start = self.pos;
        var braces: usize = 0;
        const line = self.line;
        var i = self.pos;
        while (i < self.src.len) {
            const c = self.src[i];
            if (c == '(' and i > start and std.mem.indexOfScalar(u8, "?*+@!", self.src[i - 1]) != null) {
                // extglob group: ?(a|b) *(a) +(a) @(a) !(a)
                i = try self.scanParen(i);
                continue;
            }
            if ((c == '<' or c == '>') and i + 1 < self.src.len and self.src[i + 1] == '(') {
                // process substitution <(cmd) >(cmd)
                i = try self.scanCmd(i + 1);
                continue;
            }
            if (c == '[' and i > start and words_all_name(self.src[start..i])) {
                // name[subscript]= may contain blanks
                var depth: usize = 0;
                var k = i;
                while (k < self.src.len) : (k += 1) {
                    const d = self.src[k];
                    if (d == '\\') {
                        k += 1;
                    } else if (d == '\'') {
                        k += 1;
                        while (k < self.src.len and self.src[k] != '\'') k += 1;
                    } else if (d == '"') {
                        k += 1;
                        while (k < self.src.len and self.src[k] != '"') {
                            if (self.src[k] == '\\') k += 1;
                            k += 1;
                        }
                    } else if (d == '\n') {
                        break;
                    } else if (d == '[') depth += 1 else if (d == ']') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                if (k < self.src.len and self.src[k] == ']' and k + 1 < self.src.len and (self.src[k + 1] == '=' or (self.src[k + 1] == '+' and k + 2 < self.src.len and self.src[k + 2] == '='))) {
                    i = k + 1;
                    continue;
                }
            }
            if (c == '(' and i > start and self.src[i - 1] == '=' and isAssignWord(self.src[start..i]) != null) {
                // array literal: name=( ... )
                var depth: usize = 0;
                var k = i;
                while (k < self.src.len) : (k += 1) {
                    const d = self.src[k];
                    if (d == '\\') {
                        k += 1;
                    } else if (d == '\'') {
                        k += 1;
                        while (k < self.src.len and self.src[k] != '\'') k += 1;
                    } else if (d == '"') {
                        k = try self.scanQuotedDq(k + 1) - 1;
                    } else if (d == '\n') {
                        self.line += 1;
                    } else if (d == '#' and (isBlank(self.src[k - 1]) or self.src[k - 1] == '\n')) {
                        while (k + 1 < self.src.len and self.src[k + 1] != '\n') k += 1;
                    } else if (d == '`') {
                        k = try self.scanBacktick(k + 1) - 1;
                    } else if (d == '$' and k + 1 < self.src.len and (self.src[k + 1] == '(' or self.src[k + 1] == '{')) {
                        k = (if (self.src[k + 1] == '(') try self.scanCmd(k + 1) else try self.scanBrace(k + 1, false)) - 1;
                    } else if (d == '(') depth += 1 else if (d == ')') {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                if (k >= self.src.len) {
                    self.eof_hit = true;
                    return error.Incomplete;
                }
                i = k + 1;
                continue;
            }
            if (zsh and c == '(' and (i > start or self.args)) {
                if (i > start and i + 1 < self.src.len and self.src[i + 1] == ')') break;
                i = try self.scanParen(i);
                continue;
            }
            if (zsh and c == '<') if (rangeEnd(self.src, i)) |e| {
                i = e;
                continue;
            };
            if (isBlank(c) or c == '\n' or isOpChar(c)) break;
            if (zsh and c == '{') braces += 1;
            if (zsh and c == '}' and i > start) {
                // closes a group at the end of a word: {echo a}
                if (braces == 0 and (i + 1 >= self.src.len or isBlank(self.src[i + 1]) or self.src[i + 1] == '\n' or isOpChar(self.src[i + 1])) and self.src[i - 1] != '=') break;
                braces -|= 1;
            }
            switch (c) {
                '\\' => {
                    if (i + 1 >= self.src.len) {
                        i += 1;
                    } else if (self.src[i + 1] == '\n') {
                        i += 2; // line continuation inside word: keep raw, expansion removes it
                        self.line += 1;
                    } else i += 2;
                },
                '\'' => {
                    i += 1;
                    while (i < self.src.len and self.src[i] != '\'') {
                        if (self.src[i] == '\n') self.line += 1;
                        i += 1;
                    }
                    if (i >= self.src.len) {
                        self.eof_hit = true;
                        unclosed = '\'';
                        return error.Incomplete;
                    }
                    i += 1;
                },
                '"' => {
                    const e = try self.scanQuotedDq(i + 1);
                    for (self.src[i..e]) |ch| if (ch == '\n') {
                        self.line += 1;
                    };
                    i = e;
                },
                '`' => {
                    const e = try self.scanBacktick(i + 1);
                    i = e;
                },
                '$' => {
                    if (i + 1 < self.src.len and self.src[i + 1] == '\'') {
                        // $'...' ANSI-C quoting: backslash escapes the next character
                        var k = i + 2;
                        while (k < self.src.len and self.src[k] != '\'') {
                            if (self.src[k] == '\\') k += 1;
                            k += 1;
                        }
                        if (k >= self.src.len) {
                            self.eof_hit = true;
                            return error.Incomplete;
                        }
                        i = k + 1;
                    } else if (any_func_name and i + 1 < self.src.len and self.src[i + 1] == '[') {
                        i = oldArith(self.src, i + 1) orelse i + 1;
                    } else if (i + 1 < self.src.len and self.src[i + 1] == '(') {
                        const e = try self.scanCmd(i + 1);
                        for (self.src[i..e]) |ch| if (ch == '\n') {
                            self.line += 1;
                        };
                        i = e;
                    } else if (i + 1 < self.src.len and self.src[i + 1] == '{') {
                        const e = try self.scanBrace(i + 1, false);
                        for (self.src[i..e]) |ch| if (ch == '\n') {
                            self.line += 1;
                        };
                        i = e;
                    } else i += 1;
                },
                else => i += 1,
            }
        }
        self.pos = i;
        return .{ .kind = .word, .text = self.src[start..i], .line = line };
    }

    /// Is the "(" at the current position the one of "()"?
    fn emptyParens(self: *Parser) bool {
        var i = self.pos + 1;
        while (i < self.src.len and isBlank(self.src[i])) i += 1;
        return i < self.src.len and self.src[i] == ')';
    }

    fn lex(self: *Parser) ParseError!Tok {
        self.skipBlanks();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .line = self.line };
        const c = self.src[self.pos];
        if (c == '#' and self.comments) {
            while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            return self.lex();
        }
        if (c == '\n') {
            self.pos += 1;
            const ln = self.line;
            self.line += 1;
            if (self.pending.items.len > 0) try self.readHeredocBodies();
            return .{ .kind = .newline, .line = ln };
        }
        if ((c == '<' or c == '>') and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '(') {
            return self.scanWord();
        }
        if (zsh and (c == '<' and rangeEnd(self.src, self.pos) != null or c == '(' and self.args and !self.emptyParens())) return self.scanWord();
        if (zsh and isOpChar(c)) {
            for ([_][]const u8{ "&>>|", "&>>!", "&>|", "&>!", ">>|", ">>!", ">!", "&|", "&!", ";|" }) |op| if (std.mem.startsWith(u8, self.src[self.pos..], op)) {
                self.pos += op.len;
                return .{ .kind = .op, .text = op, .line = self.line };
            };
        }
        if (isOpChar(c)) {
            const ops = [_][]const u8{ "<<<", "<<-", "&>>", ";;&", "&&", "||", "|&", "&>", ";;", ";&", "<<", ">>", "<&", ">&", "<>", ">|", "|", "&", ";", "<", ">", "(", ")" };
            for (ops) |op| {
                if (std.mem.startsWith(u8, self.src[self.pos..], op)) {
                    self.pos += op.len;
                    return .{ .kind = .op, .text = op, .line = self.line };
                }
            }
        }
        const w = try self.scanWord();
        // IO_NUMBER
        if (self.pos < self.src.len and (self.src[self.pos] == '<' or self.src[self.pos] == '>')) {
            var all = w.text.len > 0;
            for (w.text) |ch| if (ch < '0' or ch > '9') {
                all = false;
            };
            if (!all and w.text.len > 2 and w.text[0] == '{' and w.text[w.text.len - 1] == '}' and (validName(w.text[1 .. w.text.len - 1]) or zsh and allDigits(w.text[1 .. w.text.len - 1]))) all = true;
            if (all) return .{ .kind = .io_number, .text = w.text, .line = w.line };
        }
        return w;
    }

    fn peek(self: *Parser) ParseError!Tok {
        if (self.peeked == null) {
            self.peeked = try self.lex();
            self.last = self.peeked.?;
        }
        return self.peeked.?;
    }

    /// Where a command may start, zsh wants no blank after "{".
    fn peekBrace(self: *Parser) ParseError!Tok {
        var t = try self.peek();
        if (zsh and t.kind == .word and t.text.len > 1 and t.text[0] == '{' and std.mem.endsWith(u8, self.src[0..self.pos], t.text)) {
            self.pos -= t.text.len - 1;
            self.line = t.line;
            t.text = "{";
            self.peeked = t;
        }
        return t;
    }

    fn take(self: *Parser) ParseError!Tok {
        const t = try self.peek();
        self.peeked = null;
        return t;
    }

    fn isOp(t: Tok, op: []const u8) bool {
        return t.kind == .op and std.mem.eql(u8, t.text, op);
    }

    fn isWordEq(t: Tok, w: []const u8) bool {
        return t.kind == .word and std.mem.eql(u8, t.text, w) and !wordOff(w);
    }

    fn isReserved(t: Tok) bool {
        if (t.kind != .word) return false;
        const rw = [_][]const u8{ "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!" };
        for (rw) |r| if (std.mem.eql(u8, t.text, r)) return true;
        return false;
    }

    fn skipNewlines(self: *Parser) ParseError!void {
        while ((try self.peek()).kind == .newline) _ = try self.take();
    }

    // ---------- grammar ----------
    /// Parse one complete command (a list ended by newline/EOF). Returns null at EOF.
    pub fn parseComplete(self: *Parser) ParseError!?*Node {
        // skip leading newlines
        while (true) {
            const t = try self.peek();
            if (t.kind == .newline) {
                _ = try self.take();
                continue;
            }
            if (t.kind == .eof) return null;
            break;
        }
        const list = try self.parseList(false);
        const t = try self.peek();
        self.ended_by_eof = t.kind == .eof;
        if (t.kind == .newline) {
            _ = try self.take();
        } else if (t.kind != .eof) {
            return self.fail(if (t.kind == .op and std.mem.eql(u8, t.text, ")")) "Syntax error: \")\" unexpected" else if (t.kind == .op) "Syntax error: unexpected token" else "Syntax error: unexpected word");
        }
        if (self.pending.items.len > 0) {
            self.eof_hit = true;
            return error.Incomplete;
        }
        return list;
    }

    fn atListEnd(self: *Parser) ParseError!bool {
        const t = try self.peek();
        if (t.kind == .eof) return true;
        if (t.kind == .op and (std.mem.eql(u8, t.text, ")") or std.mem.eql(u8, t.text, ";;") or std.mem.eql(u8, t.text, ";&") or std.mem.eql(u8, t.text, ";;&") or zsh and std.mem.eql(u8, t.text, ";|"))) return true;
        if (t.kind == .word) {
            const stops = [_][]const u8{ "then", "else", "elif", "fi", "do", "done", "esac", "}" };
            for (stops) |s| if (std.mem.eql(u8, t.text, s)) return true;
            if (self.foreach > 0 and std.mem.eql(u8, t.text, "end")) return true;
        }
        return false;
    }

    fn newNode(kind: Kind, line: u32) *Node {
        if (kind == .funcdef) functions += 1;
        const n = A.create(Node) catch @panic("oom");
        n.* = .{ .kind = kind, .line = line };
        return n;
    }

    // list: and_or { (;|&|newline) and_or }
    pub fn parseList(self: *Parser, nested: bool) ParseError!*Node {
        var items = u.Vec(*Node).init(A);
        var ops = u.Vec(u8).init(A);
        const line = self.line;
        while (true) {
            if (nested) {
                try self.skipNewlines();
            } else if (items.items.len > 0 and (try self.peek()).kind == .newline) break;
            if (zsh and isOp(try self.peek(), ";")) {
                _ = try self.take(); // an empty command
                continue;
            }
            if (try self.atListEnd()) break;
            const ao = try self.parseAndOr();
            items.push(ao);
            const t = try self.peek();
            if (isOp(t, ";")) {
                _ = try self.take();
                ops.push(';');
            } else if (isOp(t, "&")) {
                _ = try self.take();
                ops.push('&');
                if (zsh and isOp(try self.peek(), ";")) _ = try self.take();
            } else if (zsh and (isOp(t, "&!") or isOp(t, "&|"))) {
                _ = try self.take();
                ops.push('!');
                if (isOp(try self.peek(), ";")) _ = try self.take();
            } else if (t.kind == .newline) {
                ops.push(';');
                if (!nested) break; // leave the newline for parseComplete
                _ = try self.take();
                continue;
            } else {
                ops.push(';');
                break;
            }
        }
        const n = newNode(.list, line);
        n.children = items.items;
        n.ops = ops.items;
        return n;
    }

    fn parseAndOr(self: *Parser) ParseError!*Node {
        const first = try self.parsePipeline();
        var t = try self.peek();
        if (!(isOp(t, "&&") or isOp(t, "||"))) return first;
        var kids = u.Vec(*Node).init(A);
        var ops = u.Vec(u8).init(A);
        kids.push(first);
        while (isOp(t, "&&") or isOp(t, "||")) {
            _ = try self.take();
            ops.push(if (t.text[0] == '&') '&' else '|');
            try self.skipNewlines();
            if ((try self.peek()).kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            kids.push(try self.parsePipeline());
            t = try self.peek();
        }
        const n = newNode(.andor, first.line);
        n.children = kids.items;
        n.ops = ops.items;
        return n;
    }

    fn parsePipeline(self: *Parser) ParseError!*Node {
        var negate = false;
        var t = try self.peek();
        while (isWordEq(t, "!")) {
            _ = try self.take();
            negate = !negate;
            t = try self.peek();
        }
        if (isWordEq(t, "time")) {
            _ = try self.take();
            var posix = false;
            var t2 = try self.peek();
            if (!zsh and t2.kind == .word and std.mem.eql(u8, t2.text, "-p")) {
                _ = try self.take();
                posix = true;
                t2 = try self.peek();
            }
            const tn = newNode(.time_, self.line);
            tn.has_in = posix;
            const inner = if (t2.kind == .eof or t2.kind == .newline or isOp(t2, ";")) newNode(.list, self.line) else try self.parsePipeline();
            tn.children = A.dupe(*Node, &.{inner}) catch @panic("oom");
            return tn;
        }
        const first = try self.parseCommand();
        t = try self.peek();
        if (!isOp(t, "|") and !isOp(t, "|&") and !negate) return first;
        var kids = u.Vec(*Node).init(A);
        kids.push(first);
        while (isOp(t, "|") or isOp(t, "|&")) {
            const both = isOp(t, "|&");
            _ = try self.take();
            if (both) {
                const prev = kids.items[kids.items.len - 1];
                var rl = u.Vec(Redir).init(A);
                rl.pushSlice(prev.redirs);
                rl.push(.{ .fd = 2, .op = .dup_out, .word = "1" });
                prev.redirs = rl.items;
            }
            try self.skipNewlines();
            if ((try self.peek()).kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            kids.push(try self.parseCommand());
            t = try self.peek();
        }
        const n = newNode(.pipeline, first.line);
        n.children = kids.items;
        n.negate = negate;
        return n;
    }

    fn parseCommand(self: *Parser) ParseError!*Node {
        var t = try self.peek();
        if (t.kind == .eof) {
            self.eof_hit = true;
            return error.Incomplete;
        }
        t = try self.peekBrace();
        if (t.kind == .op) {
            if (isOp(t, "(")) {
                if (zsh) {
                    self.pos -= 1;
                    const none = self.emptyParens();
                    self.pos += 1;
                    if (none) return self.parseAnon();
                }
                if (self.pos < self.src.len and self.src[self.pos] == '(') {
                    if (try self.tryArithCommand()) |n| return n;
                }
                return self.parseSubshell();
            }
            if (isRedirOp(t.text)) return self.parseSimple();
            return self.fail("Syntax error: unexpected operator");
        }
        if (t.kind == .word) {
            if (isWordEq(t, "if")) return self.parseIf();
            if (isWordEq(t, "while") or isWordEq(t, "until")) return self.parseWhile();
            if (isWordEq(t, "for")) return self.parseFor();
            if (isWordEq(t, "case")) return self.parseCase();
            if (isWordEq(t, "{")) return self.parseGroup();
            if (isWordEq(t, "[[")) return self.parseDbracket();
            if (isWordEq(t, "select")) return self.parseFor();
            if (isWordEq(t, "function")) return self.parseFunctionKw();
            if (isWordEq(t, "coproc")) return self.parseCoproc();
            if (zsh) {
                if (isWordEq(t, "repeat")) return self.parseRepeat();
                if (isWordEq(t, "foreach")) return self.parseFor();
                if (isWordEq(t, "nocorrect")) {
                    _ = try self.take();
                    return self.parseCommand();
                }
            }
            if (isReserved(t) and !isWordEq(t, "!")) {
                return self.fail("Syntax error: unexpected keyword");
            }
        }
        return self.parseSimple();
    }

    fn expectWord(self: *Parser, w: []const u8) ParseError!void {
        try self.skipNewlinesIfKw(w);
        const t = try self.take();
        if (t.kind == .eof) {
            self.eof_hit = true;
            return error.Incomplete;
        }
        if (!isWordEq(t, w)) return self.fail("Syntax error: unexpected token");
    }

    fn skipNewlinesIfKw(self: *Parser, w: []const u8) ParseError!void {
        _ = w;
        try self.skipNewlines();
    }

    fn parseRedirsAfter(self: *Parser, node: *Node) ParseError!void {
        var reds = u.Vec(Redir).init(A);
        while (true) {
            const t = try self.peek();
            if (t.kind == .io_number or (t.kind == .op and isRedirOp(t.text))) {
                try self.parseRedir(&reds);
            } else break;
        }
        node.redirs = reds.items;
    }

    fn isRedirOp(s: []const u8) bool {
        const ro = [_][]const u8{ "<", ">", ">>", "<<", "<<-", "<<<", "<&", ">&", "<>", ">|", "&>", "&>>" };
        for (ro) |r| if (std.mem.eql(u8, s, r)) return true;
        if (zsh and s.len > 1 and (s[s.len - 1] == '!' or s[s.len - 1] == '|') and s[s.len - 2] == '>') return true;
        return false;
    }

    fn parseRedir(self: *Parser, reds: *u.Vec(Redir)) ParseError!void {
        var fd: i32 = -1;
        var t = try self.take();
        var fdvar: []const u8 = "";
        if (t.kind == .io_number) {
            if (t.text.len > 2 and t.text[0] == '{') {
                fdvar = t.text[1 .. t.text.len - 1];
            } else fd = std.fmt.parseInt(i32, t.text, 10) catch return self.fail("Syntax error: bad fd");
            t = try self.take();
        }
        const op_text = t.text;
        const w = try self.take();
        if (w.kind != .word) {
            if (w.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            return self.fail("Syntax error: redirection needs a word");
        }
        var r = Redir{ .fd = fd, .op = .in, .word = w.text, .fdvar = fdvar };
        if (std.mem.eql(u8, op_text, "<")) {
            r.op = .in;
            if (fd < 0) r.fd = 0;
        } else if (std.mem.eql(u8, op_text, ">")) {
            r.op = .out;
            if (fd < 0) r.fd = 1;
        } else if (std.mem.eql(u8, op_text, ">|") or std.mem.eql(u8, op_text, ">!")) {
            r.op = .clobber;
            if (fd < 0) r.fd = 1;
        } else if (std.mem.eql(u8, op_text, ">>") or std.mem.eql(u8, op_text, ">>|") or std.mem.eql(u8, op_text, ">>!")) {
            r.op = .append;
            if (fd < 0) r.fd = 1;
        } else if (std.mem.eql(u8, op_text, "<&")) {
            r.op = .dup_in;
            if (fd < 0) r.fd = 0;
        } else if (std.mem.eql(u8, op_text, ">&")) {
            r.op = .dup_out;
            if (fd < 0) r.fd = 1;
            // >&file is &>file
            if (fd < 0 and fdvar.len == 0 and any_func_name and std.mem.indexOfScalar(u8, "0123456789-$`\"'", w.text[0]) == null and (!zsh or !std.mem.eql(u8, w.text, "p"))) r.op = .both_out;
        } else if (std.mem.eql(u8, op_text, "<>")) {
            r.op = .rdwr;
            if (fd < 0) r.fd = 0;
        } else if (std.mem.eql(u8, op_text, "<<<")) {
            r.op = .herestr;
            if (fd < 0) r.fd = 0;
        } else if (std.mem.startsWith(u8, op_text, "&>") and !std.mem.startsWith(u8, op_text, "&>>")) {
            r.op = .both_out;
            r.fd = 1;
        } else if (std.mem.startsWith(u8, op_text, "&>>")) {
            r.op = .both_append;
            r.fd = 1;
        } else {
            // here-document
            r.op = .heredoc;
            if (fd < 0) r.fd = 0;
            const hd = A.create(HereDoc) catch @panic("oom");
            var quoted = false;
            var dl = u.Vec(u8).init(A);
            var k: usize = 0;
            const raw = w.text;
            while (k < raw.len) : (k += 1) {
                const ch = raw[k];
                if (ch == '\'') {
                    quoted = true;
                    k += 1;
                    while (k < raw.len and raw[k] != '\'') : (k += 1) dl.push(raw[k]);
                } else if (ch == '"') {
                    quoted = true;
                    k += 1;
                    while (k < raw.len and raw[k] != '"') : (k += 1) {
                        if (raw[k] == '\\' and k + 1 < raw.len) k += 1;
                        dl.push(raw[k]);
                    }
                } else if (ch == '\\' and k + 1 < raw.len) {
                    quoted = true;
                    k += 1;
                    dl.push(raw[k]);
                } else dl.push(ch);
            }
            hd.* = .{ .delim = dl.items, .quoted = quoted, .strip = std.mem.eql(u8, op_text, "<<-") };
            r.heredoc = hd;
            self.pending.push(hd);
        }
        reds.push(r);
    }

    fn parseSubshell(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // (
        const body = try self.parseList(true);
        const t = try self.take();
        if (t.kind == .eof) {
            self.eof_hit = true;
            return error.Incomplete;
        }
        if (!isOp(t, ")")) return self.fail("Syntax error: \")\" expected");
        const n = newNode(.subshell, line);
        n.children = A.dupe(*Node, &.{body}) catch @panic("oom");
        try self.parseRedirsAfter(n);
        return n;
    }

    fn parseGroup(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // {
        const body = try self.parseList(true);
        try self.expectWord("}");
        const n = newNode(.group, line);
        n.children = A.dupe(*Node, &.{body}) catch @panic("oom");
        if (zsh and isWordEq(try self.peek(), "always")) {
            _ = try self.take();
            _ = try self.peekBrace();
            try self.expectWord("{");
            const last = try self.parseList(true);
            try self.expectWord("}");
            const all = newNode(.always, line);
            all.children = A.dupe(*Node, &.{ body, last }) catch @panic("oom");
            try self.parseRedirsAfter(all);
            return all;
        }
        try self.parseRedirsAfter(n);
        return n;
    }

    fn parseIf(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // if
        var kids = u.Vec(*Node).init(A);
        kids.push(try self.parseList(true));
        if (zsh and !isWordEq(try self.peek(), "then")) return self.parseShortIf(&kids, line);
        try self.expectWord("then");
        kids.push(try self.parseList(true));
        var has_else = false;
        while (true) {
            try self.skipNewlines();
            const t = try self.peek();
            if (isWordEq(t, "elif")) {
                _ = try self.take();
                kids.push(try self.parseList(true));
                try self.expectWord("then");
                kids.push(try self.parseList(true));
            } else if (isWordEq(t, "else")) {
                _ = try self.take();
                kids.push(try self.parseList(true));
                has_else = true;
                try self.expectWord("fi");
                break;
            } else {
                try self.expectWord("fi");
                break;
            }
        }
        const n = newNode(.if_, line);
        n.children = kids.items;
        n.has_else = has_else;
        try self.parseRedirsAfter(n);
        return n;
    }

    fn parseWhile(self: *Parser) ParseError!*Node {
        const line = self.line;
        const kw = try self.take();
        const cond = try self.parseList(true);
        const body = try self.parseLoopBody();
        const n = newNode(if (std.mem.eql(u8, kw.text, "until")) .until_ else .while_, line);
        n.children = A.dupe(*Node, &.{ cond, body }) catch @panic("oom");
        try self.parseRedirsAfter(n);
        return n;
    }

    fn allDigits(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isDigit(c)) return false;
        return s.len > 0;
    }
    pub fn validName(s: []const u8) bool {
        if (s.len == 0) return false;
        if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
        for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
        return true;
    }

    fn parseFor(self: *Parser) ParseError!*Node {
        const line = self.line;
        const is_select = std.mem.eql(u8, (try self.peek()).text, "select");
        const is_foreach = std.mem.eql(u8, (try self.peek()).text, "foreach");
        _ = try self.take(); // for
        {
            // for (( init; cond; step )) ...
            var k = self.pos;
            while (k < self.src.len and (self.src[k] == ' ' or self.src[k] == '\t')) k += 1;
            if (self.peeked == null and k + 1 < self.src.len and self.src[k] == '(' and self.src[k + 1] == '(') {
                const close = self.scanArithClose(k + 2) orelse return self.fail("Syntax error: bad arithmetic for");
                const expr = self.src[k + 2 .. close];
                self.pos = close + 2;
                var parts = u.Vec([]const u8).init(A);
                var depth: usize = 0;
                var st: usize = 0;
                for (expr, 0..) |ch, ix| {
                    if (ch == '(') depth += 1 else if (ch == ')') {
                        if (depth > 0) depth -= 1;
                    } else if (ch == ';' and depth == 0) {
                        parts.push(std.mem.trim(u8, expr[st..ix], " \t\n"));
                        st = ix + 1;
                    }
                }
                parts.push(std.mem.trim(u8, expr[st..], " \t\n"));
                if (parts.items.len != 3) return self.fail("Syntax error: arithmetic for needs three expressions");
                const t0 = try self.peek();
                if (isOp(t0, ";") or t0.kind == .newline) _ = try self.take();
                try self.skipNewlines();
                const t1 = try self.peek();
                if (!zsh and !isWordEq(t1, "do") and !isWordEq(t1, "{")) return self.fail("Syntax error: \"do\" expected");
                const body = try self.parseLoopBody();
                const n = newNode(.for_arith, line);
                n.words = parts.items;
                n.children = A.dupe(*Node, &.{body}) catch @panic("oom");
                try self.parseRedirsAfter(n);
                return n;
            }
        }
        const nm = try self.take();
        if (nm.kind != .word or !validName(nm.text) and !(zsh and isFuncName(nm.text))) {
            if (nm.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            return self.fail("Syntax error: bad for loop variable");
        }
        var words = u.Vec([]const u8).init(A);
        var has_in = false;
        var names = nm.text;
        if (zsh) while (true) {
            const more = try self.peek();
            if (more.kind != .word or isReserved(more) or !validName(more.text) and !allDigits(more.text)) break;
            _ = try self.take();
            names = std.mem.concat(A, u8, &.{ names, " ", more.text }) catch @panic("oom");
        };
        try self.skipNewlines();
        var t = try self.peek();
        if (zsh and isOp(t, "(")) {
            has_in = true;
            self.args = true;
            defer self.args = false;
            _ = try self.take();
            while (true) {
                try self.skipNewlines();
                t = try self.take();
                if (t.kind == .word) words.push(t.text) else if (isOp(t, ")")) break else if (t.kind == .eof) {
                    self.eof_hit = true;
                    return error.Incomplete;
                } else return self.fail("Syntax error: \")\" expected");
            }
            self.args = false;
            t = try self.peek();
            if (isOp(t, ";")) _ = try self.take();
        } else if (isWordEq(t, "in")) {
            has_in = true;
            self.args = true;
            defer self.args = false;
            _ = try self.take();
            while (true) {
                t = try self.peek();
                if (t.kind == .word) {
                    words.push(t.text);
                    _ = try self.take();
                } else break;
            }
            self.args = false;
            t = try self.peek();
            if (isOp(t, ";") or t.kind == .newline) _ = try self.take() else if (t.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
        } else if (isOp(t, ";")) {
            _ = try self.take();
        }
        var body: *Node = undefined;
        if (is_foreach) {
            try self.skipNewlines();
            const t1 = try self.peekBrace();
            if (isWordEq(t1, "do") or isWordEq(t1, "{")) body = try self.parseLoopBody() else {
                self.foreach += 1;
                defer self.foreach -= 1;
                body = try self.parseList(true);
                try self.expectWord("end");
            }
        } else body = try self.parseLoopBody();
        const n = newNode(if (is_select) .select_ else .for_, line);
        n.name = names;
        n.words = words.items;
        n.has_in = has_in;
        n.children = A.dupe(*Node, &.{body}) catch @panic("oom");
        try self.parseRedirsAfter(n);
        return n;
    }

    fn parseCase(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // case
        self.args = true;
        defer self.args = false;
        const w = try self.take();
        self.args = false;
        if (w.kind != .word) {
            if (w.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            return self.fail("Syntax error: case word expected");
        }
        try self.skipNewlines();
        while (zsh and isOp(try self.peek(), ";")) {
            _ = try self.take();
            try self.skipNewlines();
        }
        _ = try self.peekBrace();
        const inn = try self.take();
        if (inn.kind == .eof) {
            self.eof_hit = true;
            return error.Incomplete;
        }
        const braced = zsh and isWordEq(inn, "{");
        if (!isWordEq(inn, "in") and !braced) return self.fail("Syntax error: \"in\" expected");
        var items = u.Vec(CaseItem).init(A);
        while (true) {
            try self.skipNewlines();
            while (zsh and items.items.len == 0 and isOp(try self.peek(), ";")) {
                _ = try self.take();
                try self.skipNewlines();
            }
            var t = try self.peek();
            if (t.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            if (isWordEq(t, if (braced) "}" else "esac")) {
                _ = try self.take();
                break;
            }
            if (isOp(t, "(") and !zsh) {
                _ = try self.take();
            }
            var pats = u.Vec([]const u8).init(A);
            if (zsh) {
                try self.scanCasePatterns(t, &pats);
            } else while (true) {
                t = try self.take();
                if (t.kind != .word) {
                    if (t.kind == .eof) {
                        self.eof_hit = true;
                        return error.Incomplete;
                    }
                    return self.fail("Syntax error: case pattern expected");
                }
                pats.push(t.text);
                t = try self.take();
                if (isOp(t, "|")) continue;
                if (isOp(t, ")")) break;
                if (t.kind == .eof) {
                    self.eof_hit = true;
                    return error.Incomplete;
                }
                return self.fail("Syntax error: \")\" expected in case");
            }
            const body = try self.parseList(true);
            t = try self.peek();
            var term: u8 = 0;
            if (isOp(t, ";;")) _ = try self.take() else if (isOp(t, ";&")) {
                term = 1;
                _ = try self.take();
            } else if (isOp(t, ";;&")) {
                term = 2;
                _ = try self.take();
            } else if (isOp(t, ";|")) {
                term = 3;
                _ = try self.take();
            }
            items.push(.{ .patterns = pats.items, .body = if (body.children.len == 0) null else body, .term = term });
        }
        const n = newNode(.case_, line);
        n.words = A.dupe([]const u8, &.{w.text}) catch @panic("oom");
        n.cases = items.items;
        try self.parseRedirsAfter(n);
        return n;
    }

    /// find the "))" that closes an arithmetic command starting at `from` (just after "((")
    fn scanArithClose(self: *Parser, from: usize) ?usize {
        var depth: usize = 0;
        var i = from;
        while (i + 1 < self.src.len) : (i += 1) {
            const ch = self.src[i];
            if (ch == '(') depth += 1 else if (ch == ')') {
                if (depth == 0) return if (self.src[i + 1] == ')') i else null;
                depth -= 1;
            } else if (ch == '\'') {
                i += 1;
                while (i < self.src.len and self.src[i] != '\'') i += 1;
            } else if (ch == '"') {
                i += 1;
                while (i < self.src.len and self.src[i] != '"') {
                    if (self.src[i] == '\\') i += 1;
                    i += 1;
                }
            }
        }
        return null;
    }

    fn tryArithCommand(self: *Parser) ParseError!?*Node {
        // self.peeked holds "(" and src[pos] is the second "("
        const close = self.scanArithClose(self.pos + 1) orelse return null;
        const line = self.line;
        const expr = self.src[self.pos + 1 .. close];
        for (expr) |ch| if (ch == '\n') {
            self.line += 1;
        };
        self.pos = close + 2;
        self.peeked = null;
        const n = newNode(.arith, line);
        n.words = A.dupe([]const u8, &.{expr}) catch @panic("oom");
        try self.parseRedirsAfter(n);
        return n;
    }

    fn isDbDelim(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == ';' or c == '&' or c == '|' or c == ')' or c == '(';
    }

    fn parseDbracket(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // [[
        var toks = u.Vec([]const u8).init(A);
        var after_re = false;
        var after_pat = false; // zsh: "(" begins a pattern here
        var i = self.pos;
        const src = self.src;
        while (true) {
            while (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n')) {
                if (src[i] == '\n') self.line += 1;
                i += 1;
            }
            if (i >= src.len) {
                self.eof_hit = true;
                self.pos = i;
                return error.Incomplete;
            }
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                self.line += 1;
                continue;
            }
            if (src[i] == ']' and i + 1 < src.len and src[i + 1] == ']' and (i + 2 >= src.len or isDbDelim(src[i + 2]))) {
                i += 2;
                break;
            }
            if (!after_re and !after_pat and (src[i] == '(' or src[i] == ')')) {
                toks.push(src[i .. i + 1]);
                i += 1;
                continue;
            }
            if (!after_re and ((src[i] == '&' and i + 1 < src.len and src[i + 1] == '&') or (src[i] == '|' and i + 1 < src.len and src[i + 1] == '|'))) {
                toks.push(src[i .. i + 2]);
                i += 2;
                continue;
            }
            // a word
            const st = i;
            var depth: usize = 0;
            while (i < src.len) {
                const ch = src[i];
                if (ch == ' ' or ch == '\t' or ch == '\n') break;
                if (!after_re) {
                    if (ch == '(' and (i > st and (zsh or std.mem.indexOfScalar(u8, "?*+@!", src[i - 1]) != null) or after_pat)) {
                        i = try self.scanParen(i);
                        continue;
                    }
                    if (zsh and ch == '<') if (rangeEnd(src, i)) |e| {
                        i = e;
                        continue;
                    };
                    if (ch == '(' or ch == ')' or ch == '&' or ch == '|' or ch == ';') break;
                    if ((ch == '<' or ch == '>') and i > st) break;
                } else {
                    if (ch == '(') depth += 1 else if (ch == ')') {
                        if (depth == 0) break;
                        depth -= 1;
                    } else if (ch == '&' or ch == ';') break;
                }
                switch (ch) {
                    '\\' => i += 2,
                    '\'' => {
                        i += 1;
                        while (i < src.len and src[i] != '\'') i += 1;
                        i += 1;
                    },
                    '"' => {
                        i = self.scanQuotedDq(i + 1) catch {
                            self.eof_hit = true;
                            return error.Incomplete;
                        };
                    },
                    '$' => {
                        if (i + 1 < src.len and src[i + 1] == '(') {
                            i = try self.scanCmd(i + 1);
                        } else if (i + 1 < src.len and src[i + 1] == '{') {
                            i = try self.scanBrace(i + 1, false);
                        } else i += 1;
                    },
                    '`' => i = try self.scanBacktick(i + 1),
                    else => i += 1,
                }
            }
            if (i == st) {
                // a lone "<" / ">" operator word
                i += 1;
            }
            const tk = src[st..@min(i, src.len)];
            toks.push(tk);
            after_re = std.mem.eql(u8, tk, "=~");
            after_pat = zsh and (std.mem.eql(u8, tk, "=") or std.mem.eql(u8, tk, "==") or std.mem.eql(u8, tk, "!="));
        }
        self.pos = i;
        self.peeked = null;
        const n = newNode(.dbracket, line);
        n.words = toks.items;
        try self.parseRedirsAfter(n);
        return n;
    }

    /// do LIST done, and in zsh also { LIST } or one command
    fn parseLoopBody(self: *Parser) ParseError!*Node {
        if (zsh or any_func_name) {
            try self.skipNewlines();
            const t = try self.peekBrace();
            if (isWordEq(t, "{")) {
                _ = try self.take();
                const body = try self.parseList(true);
                try self.expectWord("}");
                return body;
            }
            if (zsh and !isWordEq(t, "do")) return self.parseAndOr();
        }
        try self.expectWord("do");
        const body = try self.parseList(true);
        try self.expectWord("done");
        return body;
    }

    /// if COND { LIST } elif COND { LIST } else { LIST }, or if COND COMMAND
    fn parseShortIf(self: *Parser, kids: *u.Vec(*Node), line: u32) ParseError!*Node {
        const n = newNode(.if_, line);
        while (true) {
            if (!isWordEq(try self.peekBrace(), "{")) {
                if ((try self.peek()).kind == .eof) {
                    self.eof_hit = true;
                    return error.Incomplete;
                }
                // "if COND fi" is what zsh takes for a command that is missing
                kids.push(if (try self.atListEnd()) newNode(.list, line) else try self.parseAndOr());
                break;
            }
            kids.push(try self.parseLoopBody());
            const back = .{ self.pos, self.line, self.peeked };
            try self.skipNewlines();
            const t = try self.peek();
            if (isWordEq(t, "elif")) {
                _ = try self.take();
                kids.push(try self.parseList(true));
                continue;
            }
            if (isWordEq(t, "else")) {
                _ = try self.take();
                kids.push(try self.parseLoopBody());
                n.has_else = true;
            } else {
                self.pos = back[0];
                self.line = back[1];
                self.peeked = back[2];
            }
            break;
        }
        n.children = kids.items;
        try self.parseRedirsAfter(n);
        return n;
    }

    fn parseRepeat(self: *Parser) ParseError!*Node {
        const n = newNode(.repeat_, self.line);
        _ = try self.take();
        const count = try self.take();
        if (count.kind != .word) return self.fail("Syntax error: count expected");
        n.words = A.dupe([]const u8, &.{count.text}) catch @panic("oom");
        if (isOp(try self.peek(), ";")) _ = try self.take();
        n.children = A.dupe(*Node, &.{try self.parseLoopBody()}) catch @panic("oom");
        try self.parseRedirsAfter(n);
        return n;
    }

    /// () BODY ARGS and function BODY ARGS: a function that is called once
    fn parseAnon(self: *Parser) ParseError!*Node {
        const n = newNode(.anon, self.line);
        if (isOp(try self.peek(), "(")) {
            _ = try self.take();
            _ = try self.take();
        }
        try self.skipNewlines();
        functions += 1; // the text is kept
        n.children = A.dupe(*Node, &.{try self.parseCommand()}) catch @panic("oom");
        var words = u.Vec([]const u8).init(A);
        self.args = true;
        defer self.args = false;
        if (n.children[0].kind != .simple) while (true) {
            const t = try self.peek();
            if (t.kind != .word or isWordEq(t, "}")) break;
            words.push(t.text);
            _ = try self.take();
        };
        n.words = words.items;
        try self.parseRedirsAfter(n);
        return n;
    }

    /// The patterns of a case item; `t` is the token that they begin with.
    fn scanCasePatterns(self: *Parser, t: Tok, pats: *u.Vec([]const u8)) ParseError!void {
        const src = self.src;
        var at = self.pos - t.text.len;
        self.peeked = null;
        var end: usize = undefined;
        var next: usize = undefined;
        const close: ?usize = if (src[at] == '(') try self.scanParen(at) else null;
        if (close != null and (close.? >= src.len or src[close.?] == ' ' or src[close.?] == '\t' or src[close.?] == '\n')) {
            at += 1;
            end = close.? - 1;
            next = close.?;
        } else {
            var i = at;
            while (true) switch (if (i < src.len) src[i] else 0) {
                0 => {
                    self.eof_hit = true;
                    return error.Incomplete;
                },
                '(' => i = try self.scanParen(i),
                ')' => break,
                '\\' => i += 2,
                '\'' => i = (std.mem.indexOfScalarPos(u8, src, i + 1, '\'') orelse {
                    self.eof_hit = true;
                    return error.Incomplete;
                }) + 1,
                '"' => i = try self.scanQuotedDq(i + 1),
                '$' => i = if (i + 1 < src.len and src[i + 1] == '{') try self.scanBrace(i + 1, false) else if (i + 1 < src.len and src[i + 1] == '(') try self.scanCmd(i + 1) else i + 1,
                else => i += 1,
            };
            end = i;
            next = i + 1;
        }
        // the alternatives
        var from = at;
        var i = at;
        while (i <= end) {
            if (i == end or src[i] == '|') {
                pats.push(std.mem.trim(u8, src[from..i], " \t\n"));
                from = i + 1;
                i += 1;
            } else i = switch (src[i]) {
                '(' => try self.scanParen(i),
                '\\' => i + 2,
                '\'' => (std.mem.indexOfScalarPos(u8, src, i + 1, '\'') orelse end) + 1,
                '"' => try self.scanQuotedDq(i + 1),
                '$' => if (src[i + 1] == '{') try self.scanBrace(i + 1, false) else if (src[i + 1] == '(') try self.scanCmd(i + 1) else i + 1,
                else => i + 1,
            };
        }
        for (src[at..next]) |ch| if (ch == '\n') {
            self.line += 1;
        };
        self.pos = next;
    }

    /// NAME ... () BODY; `self` is after the names.
    fn parseBody(self: *Parser, names: []const []const u8, line: u32) ParseError!*Node {
        if (isOp(try self.peek(), "(")) {
            _ = try self.take();
            if (!isOp(try self.take(), ")")) return self.fail("Syntax error: \")\" expected");
        }
        self.args = false;
        try self.skipNewlines();
        const body = try self.parseCommand();
        const all = newNode(.list, line);
        all.children = A.alloc(*Node, names.len) catch @panic("oom");
        all.ops = A.alloc(u8, names.len) catch @panic("oom");
        for (names, all.children, all.ops) |name, *def, *op| {
            def.* = newNode(.funcdef, line);
            def.*.name = name;
            def.*.children = A.dupe(*Node, &.{body}) catch @panic("oom");
            op.* = ';';
        }
        return if (names.len == 1) all.children[0] else all;
    }

    /// The whole text as one list.
    pub fn parseAll(self: *Parser) ParseError!*Node {
        const n = try self.parseList(true);
        if ((try self.peek()).kind != .eof) return self.fail("Syntax error: unexpected token");
        return n;
    }

    fn startsCompound(t: Tok) bool {
        if (isOp(t, "(")) return true;
        if (t.kind != .word) return false;
        for ([_][]const u8{ "{", "if", "while", "until", "for", "case", "select", "[[" }) |w| if (std.mem.eql(u8, t.text, w)) return true;
        return false;
    }

    /// coproc [NAME] compound-command, or coproc simple-command
    fn parseCoproc(self: *Parser) ParseError!*Node {
        const n = newNode(.coproc, self.line);
        _ = try self.take(); // coproc
        n.name = "COPROC";
        const t = try self.peek();
        var body: *Node = undefined;
        if (!startsCompound(t) and t.kind == .word and validName(t.text)) {
            const back = .{ self.pos, self.line, self.peeked };
            _ = try self.take();
            if (startsCompound(try self.peek())) {
                n.name = t.text;
                n.has_in = true;
                body = try self.parseCommand();
            } else {
                self.pos = back[0];
                self.line = back[1];
                self.peeked = back[2];
                body = try self.parseCommand();
            }
        } else body = try self.parseCommand();
        n.children = A.dupe(*Node, &.{body}) catch @panic("oom");
        return n;
    }

    fn parseFunctionKw(self: *Parser) ParseError!*Node {
        const line = self.line;
        _ = try self.take(); // function
        if (zsh) {
            var names = u.Vec([]const u8).init(A);
            while (true) {
                const t = try self.peek();
                if (t.kind != .word or isWordEq(t, "{")) break;
                names.push((try self.take()).text);
            }
            return if (names.items.len == 0) self.parseAnon() else self.parseBody(names.items, line);
        }
        const nm = try self.take();
        if (nm.kind != .word) return self.fail("Syntax error: function name expected");
        var t = try self.peek();
        if (isOp(t, "(")) {
            _ = try self.take();
            const cl = try self.take();
            if (!isOp(cl, ")")) return self.fail("Syntax error: \")\" expected");
        }
        try self.skipNewlines();
        t = try self.peek();
        const body = try self.parseCommand();
        const fnode = newNode(.funcdef, line);
        fnode.name = nm.text;
        fnode.children = A.dupe(*Node, &.{body}) catch @panic("oom");
        return fnode;
    }

    fn words_all_name(w: []const u8) bool {
        if (w.len == 0 or !(std.ascii.isAlphabetic(w[0]) or w[0] == '_')) return false;
        for (w) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
        return true;
    }

    /// position of the "=" of an assignment word (name=, name+=, name[sub]=, name[sub]+=)
    fn isAssignWord(w: []const u8) ?usize {
        var i: usize = 0;
        if (zsh and w.len > 1 and std.ascii.isDigit(w[0])) {
            // 0=name, 1=x, 1+=y
            while (i < w.len and std.ascii.isDigit(w[i])) i += 1;
            if (i + 1 < w.len and w[i] == '+') i += 1;
            return if (i < w.len and w[i] == '=') i else null;
        }
        if (w.len == 0 or !(std.ascii.isAlphabetic(w[0]) or w[0] == '_')) return null;
        while (i < w.len and (std.ascii.isAlphanumeric(w[i]) or w[i] == '_')) i += 1;
        if (i < w.len and w[i] == '[') {
            var depth: usize = 0;
            while (i < w.len) : (i += 1) {
                if (w[i] == '\\') i += 1 else if (w[i] == '[') depth += 1 else if (w[i] == ']') {
                    depth -= 1;
                    if (depth == 0) {
                        i += 1;
                        break;
                    }
                }
            } else return null;
        }
        if (i < w.len and w[i] == '+') i += 1;
        if (i < w.len and w[i] == '=') return i;
        return null;
    }

    fn inList(list: []const []const u8, name: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, name)) return true;
        return false;
    }
    /// Put the text of an alias in place of the word `t`, the last one that was read.
    fn splice(self: *Parser, t: Tok, val: []const u8) void {
        const word_start = self.pos - t.text.len;
        self.src = std.mem.concat(A, u8, &.{ self.src[0..word_start], val, self.src[self.pos..] }) catch @panic("oom");
        self.delta += @as(isize, @intCast(val.len)) - @as(isize, @intCast(t.text.len));
        self.pos = word_start;
        self.peeked = null;
    }

    fn parseSimple(self: *Parser) ParseError!*Node {
        const line = self.line;
        var assigns = u.Vec(Assign).init(A);
        var words = u.Vec([]const u8).init(A);
        var reds = u.Vec(Redir).init(A);
        var first = true;
        var used: [16][]const u8 = undefined; // aliases do not expand again in what they gave
        var used_n: usize = 0;
        var again_at: ?usize = null; // an alias that ends in a blank: the word after it may be one too
        const outer_args = self.args;
        defer self.args = outer_args;
        self.args = false;
        while (true) {
            if (zsh and words.items.len > 0) self.args = true;
            var t = try self.peek();
            if (zsh) {
                if (isOp(t, "(") and words.items.len > 0 and assigns.items.len == 0 and reds.items.len == 0) return self.parseBody(words.items, line);
                if (isWordEq(t, "}") and words.items.len + assigns.items.len + reds.items.len > 0) break;
                if (t.kind == .word) if (self.any_alias) |find| if (used_n < used.len) if (find(t.text)) |val| if (!inList(used[0..used_n], t.text)) {
                    used[used_n] = t.text;
                    used_n += 1;
                    self.splice(t, val);
                    continue;
                };
            }
            if (again_at) |at| if (t.kind == .word and words.items.len > 0 and self.pos - t.text.len >= at) {
                again_at = null;
                if (self.aliases) |find| if (find(t.text)) |val| {
                    if (val.len > 0 and val[val.len - 1] == ' ') again_at = self.pos - t.text.len + val.len;
                    self.splice(t, val);
                    t = try self.peek();
                };
            };
            if (t.kind == .io_number or (t.kind == .op and isRedirOp(t.text))) {
                try self.parseRedir(&reds);
                continue;
            }
            if (t.kind != .word) break;
            // alias expansion on the first word
            while (words.items.len == 0 and first and self.aliases != null and self.alias_depth < 16 and used_n < used.len) {
                if (self.aliases.?(t.text)) |val| {
                    if (inList(used[0..used_n], t.text)) break;
                    used[used_n] = t.text;
                    used_n += 1;
                    if (val.len > 0 and val[val.len - 1] == ' ') again_at = self.pos - t.text.len + val.len;
                    self.splice(t, val);
                    self.alias_depth += 1;
                    t = try self.peek();
                    if (t.kind != .word) {
                        // alias expanded to operators/redirections: restart classification
                        if (t.kind == .io_number or (t.kind == .op and isRedirOp(t.text))) {
                            try self.parseRedir(&reds);
                            continue;
                        }
                        break;
                    }
                    if (isReserved(t) and words.items.len == 0 and assigns.items.len == 0 and reds.items.len == 0) {
                        self.alias_depth = 0;
                        return self.parseCommand();
                    }
                } else break;
            }
            if (t.kind != .word) {
                if (t.kind == .io_number or (t.kind == .op and isRedirOp(t.text))) continue;
                break;
            }
            first = false;
            _ = try self.take();
            if (words.items.len == 0) {
                if (isAssignWord(t.text)) |eq| {
                    const app = eq > 0 and t.text[eq - 1] == '+';
                    assigns.push(.{ .name = t.text[0 .. if (app) eq - 1 else eq], .value = t.text[eq + 1 ..], .append = app });
                    first = true;
                    continue;
                }
            }
            // function definition: name ( )
            if (!zsh and words.items.len == 0 and assigns.items.len == 0 and reds.items.len == 0 and (validName(t.text) or any_func_name and isFuncName(t.text))) {
                const nx = try self.peek();
                if (isOp(nx, "(")) {
                    _ = try self.take();
                    const cl = try self.take();
                    if (!isOp(cl, ")")) return self.fail("Syntax error: \")\" expected");
                    try self.skipNewlines();
                    const body = try self.parseCommand();
                    const fnode = newNode(.funcdef, line);
                    fnode.name = t.text;
                    fnode.children = A.dupe(*Node, &.{body}) catch @panic("oom");
                    self.alias_depth = 0;
                    return fnode;
                }
            }
            words.push(t.text);
        }
        self.alias_depth = 0;
        if (words.items.len == 0 and assigns.items.len == 0 and reds.items.len == 0) {
            const t = try self.peek();
            if (t.kind == .eof) {
                self.eof_hit = true;
                return error.Incomplete;
            }
            return self.fail("Syntax error: unexpected token");
        }
        const n = newNode(.simple, line);
        n.assigns = assigns.items;
        n.words = words.items;
        n.redirs = reds.items;
        return n;
    }
};

/// Reserved words that `disable -r` of zsh has made ordinary ones.
pub var words_off = u.Vec([]const u8).init(u.alloc);
pub fn wordOff(w: []const u8) bool {
    for (words_off.items) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}
