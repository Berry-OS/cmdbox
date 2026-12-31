// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// awk - POSIX awk with the commonly used GNU awk (gawk) extensions.
//
// A tree-walking interpreter.  Regular expressions use the statically linked
// musl POSIX ERE engine after translating awk's escape syntax.
//
// Memory model: temporaries live in an arena that is reset once per record
// cycle.  Values stored in variables, arrays and fields are duplicated into
// the persistent allocator; replaced storage is retired and freed at the end of
// the cycle so that values still referenced by an in-flight expression stay valid.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const dfa = @import("dfa.zig");
const mem = @import("memops.zig");
const regex = @import("regex.zig");
const big = @import("awkbig.zig");
const c = @cImport({
    @cInclude("regex.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("time.h");
    @cInclude("math.h");
    @cInclude("unistd.h");
    @cInclude("netdb.h");
    @cInclude("sys/socket.h");
    @cInclude("sys/stat.h");
    @cInclude("sys/wait.h");
    @cInclude("fnmatch.h");
    @cInclude("grp.h");
});

const A = u.alloc;
fn say(comptime fmt: []const u8, args: anytype) void {
    u.errf("{s}: ", .{u.applet_name});
    u.errf(fmt, args);
}
const Err = error{ Exit, Next, NextFile, Fatal, Syntax };
const Flow = enum { normal, brk, cont, ret };

// ---------------------------------------------------------------- values
/// `rx` is a strongly typed regexp (@/.../); `arr` is an array stored in an array element.
const Kind = enum { uninit, num, str, strnum, rx, arr };
const Val = struct {
    kind: Kind = .uninit,
    n: f64 = 0,
    /// The text; for a number under -M, the packed value when `n` alone cannot hold it.
    s: []const u8 = "",
    /// Spare capacity of a persistently owned string (append fast path); the array of an `arr`;
    /// 1 marks a number made by mkbool().
    cap: usize = 0,
    fn array(p: *Array) Val {
        return .{ .kind = .arr, .cap = @intFromPtr(p) };
    }
    fn sub(v: Val) *Array {
        return @ptrFromInt(v.cap);
    }
    fn num(x: f64) Val {
        return .{ .kind = .num, .n = x };
    }
    fn str(x: []const u8) Val {
        return .{ .kind = .str, .s = x };
    }
};
const Array = struct { map: std.StringArrayHashMapUnmanaged(Val) = .empty };
const Cell = union(enum) { unset, val: Val, arr: *Array };

inline fn isBlank(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n';
}

/// Fields separated by runs of blanks, 16 bytes at a time: a bit for each byte that is not
/// blank, and the bits where that changes are where the fields begin and end.
fn splitBlanks(s: []const u8, out: *u.Vec([]const u8)) void {
    const V = @Vector(16, u8);
    var in = false; // inside a field that began at `st`
    var st: usize = 0;
    var i: usize = 0;
    while (i + 16 <= s.len) : (i += 16) {
        const v: V = s[i..][0..16].*;
        const blank: u16 = @as(u16, @bitCast(v == @as(V, @splat(' ')))) |
            @as(u16, @bitCast(v == @as(V, @splat('\t')))) | @as(u16, @bitCast(v == @as(V, @splat('\n'))));
        var change: u16 = ~blank ^ ((~blank << 1) | @intFromBool(in));
        while (change != 0) : (change &= change - 1) {
            const at = i + @ctz(change);
            if (in) out.push(s[st..at]) else st = at;
            in = !in;
        }
    }
    while (i < s.len) : (i += 1) {
        if (isBlank(s[i]) == in) {
            if (in) out.push(s[st..i]) else st = i;
            in = !in;
        }
    }
    if (in) out.push(s[st..]);
}

const NumPrefix = struct { n: f64, len: usize, ok: bool };
/// Longest numeric prefix (after leading blanks); `len` is relative to `s`.
fn numPrefix(s: []const u8) NumPrefix {
    var i: usize = 0;
    while (i < s.len and (isBlank(s[i]) or s[i] == '\r' or s[i] == 0x0b or s[i] == 0x0c)) i += 1;
    const begin = i;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
        // gawk accepts only signed inf/nan spellings
        if (i + 3 <= s.len) {
            const w = s[i .. i + 3];
            if (std.ascii.eqlIgnoreCase(w, "inf")) {
                var l: usize = 3;
                if (i + 8 <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + 8], "infinity")) l = 8;
                return .{ .n = if (neg) -std.math.inf(f64) else std.math.inf(f64), .len = i + l, .ok = true };
            }
            if (std.ascii.eqlIgnoreCase(w, "nan")) return .{ .n = if (neg) std.math.copysign(std.math.nan(f64), -1.0) else std.math.nan(f64), .len = i + 3, .ok = true };
        }
    }
    var digits: usize = 0;
    var mant: u64 = 0; // of the first 19 digits
    var frac: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        digits += 1;
        mant = mant *% 10 +% (s[i] - '0');
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            digits += 1;
            frac += 1;
            mant = mant *% 10 +% (s[i] - '0');
        }
    }
    if (digits == 0) return .{ .n = 0, .len = 0, .ok = false };
    var exp = false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
            exp = true;
        }
    }
    if (!exp and digits <= 15) {
        // both exact in a double, so one division rounds the way strtod does
        const pow10 = [_]f64{ 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15 };
        const v = @as(f64, @floatFromInt(mant)) / pow10[frac];
        return .{ .n = if (neg) -v else v, .len = i, .ok = true };
    }
    var buf: [128]u8 = undefined;
    const text = s[begin..i];
    const slice = if (text.len < buf.len) blk: {
        @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        break :blk buf[0..text.len :0];
    } else u.zstr(text);
    const value = c.strtod(slice.ptr, null);
    return .{ .n = value, .len = i, .ok = true };
}
fn strToNum(s: []const u8) f64 {
    return numPrefix(s).n;
}
fn looksNumeric(s: []const u8) ?f64 {
    const p = numPrefix(s);
    if (!p.ok) return null;
    var i = p.len;
    while (i < s.len and (isBlank(s[i]) or s[i] == '\r' or s[i] == 0x0b or s[i] == 0x0c)) i += 1;
    if (i != s.len) return null;
    return p.n;
}
/// 0x1F and 017, where those are allowed in the data.
fn otherBase(s: []const u8) ?f64 {
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
        const v = otherBase(s[1..]) orelse return null;
        return if (s[0] == '-') -v else v;
    }
    if (s.len < 2 or s[0] != '0') return null;
    const hex = s[1] == 'x' or s[1] == 'X';
    const digits = s[if (hex) 2 else 1..];
    if (digits.len == 0) return null;
    var v: f64 = 0;
    for (digits) |ch| {
        const d = std.fmt.charToDigit(ch, if (hex) 16 else 8) catch return null;
        v = v * @as(f64, if (hex) 16 else 8) + @as(f64, @floatFromInt(d));
    }
    return v;
}
fn mkStrnum(s: []const u8) Val {
    if (looksNumeric(s)) |n| return .{ .kind = .strnum, .n = n, .s = s };
    return Val.str(s);
}

// ---------------------------------------------------------------- regex
const Rx = struct { re: c.regex_t, empty: bool, nsub: usize, literal: ?[]const u8 = null, filter: dfa.Filter = .{} };

fn isRegexMeta(ch: u8) bool {
    return std.mem.indexOfScalar(u8, ".[]()*+?{}|^$\\", ch) != null;
}
fn pushLit(out: *u.Vec(u8), ch: u8) void {
    if (isRegexMeta(ch)) out.push('\\');
    out.push(ch);
}
fn simpleEscape(ch: u8) ?u8 {
    return switch (ch) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'f' => 0x0c,
        'v' => 0x0b,
        'a' => 0x07,
        'b' => 0x08,
        '/' => '/',
        '"' => '"',
        else => null,
    };
}
/// Parse \ddd or \xHH starting at s[i]==the char after backslash. Returns byte and length consumed.
fn numericEscape(s: []const u8, i: usize) ?struct { byte: u8, len: usize } {
    if (i >= s.len) return null;
    if (s[i] >= '0' and s[i] <= '7') {
        var v: u32 = 0;
        var k: usize = 0;
        while (k < 3 and i + k < s.len and s[i + k] >= '0' and s[i + k] <= '7') : (k += 1) v = v * 8 + (s[i + k] - '0');
        return .{ .byte = @truncate(v), .len = k };
    }
    if (s[i] == 'x' and i + 1 < s.len and std.ascii.isHex(s[i + 1])) {
        var v: u32 = 0;
        var k: usize = 1;
        while (k < 3 and i + k < s.len and std.ascii.isHex(s[i + k])) : (k += 1) v = v * 16 + (std.fmt.charToDigit(s[i + k], 16) catch 0);
        return .{ .byte = @truncate(v), .len = k };
    }
    return null;
}
/// \uHHHHHHHH: one to eight hexadecimal digits of a code point, as UTF-8.
fn unicodeEscape(s: []const u8, i: usize) ?struct { bytes: [4]u8, n: usize, len: usize } {
    if (i + 1 >= s.len or s[i] != 'u' or !std.ascii.isHex(s[i + 1])) return null;
    var v: u32 = 0;
    var k: usize = 1;
    while (k < 9 and i + k < s.len and std.ascii.isHex(s[i + k])) : (k += 1) v = v << 4 | (std.fmt.charToDigit(s[i + k], 16) catch 0);
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(@min(v, 0x10ffff)), &b) catch {
        b[0] = '?';
        return .{ .bytes = b, .n = 1, .len = k };
    };
    return .{ .bytes = b, .n = n, .len = k };
}
fn validInterval(s: []const u8, i: usize) bool {
    // s[i] == '{'
    var j = i + 1;
    var d: usize = 0;
    while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) d += 1;
    if (d == 0) return false;
    if (j < s.len and s[j] == ',') {
        j += 1;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {}
    }
    return j < s.len and s[j] == '}';
}
fn translateBracket(src: []const u8, start: usize, out: *u.Vec(u8)) !usize {
    var j = start + 1;
    var negate = false;
    if (j < src.len and src[j] == '^') {
        negate = true;
        j += 1;
    }
    var body = u.Vec(u8).init(A);
    var rsb = false;
    var dash = false;
    var first = true;
    while (true) {
        if (j >= src.len) return error.Syntax;
        const ch = src[j];
        if (ch == ']' and !first) break;
        first = false;
        if (ch == '[' and j + 1 < src.len and (src[j + 1] == ':' or src[j + 1] == '.' or src[j + 1] == '=')) {
            const kind = src[j + 1];
            var k = j + 2;
            while (k + 1 < src.len and !(src[k] == kind and src[k + 1] == ']')) k += 1;
            if (k + 1 >= src.len) return error.Syntax;
            body.pushSlice(src[j .. k + 2]);
            j = k + 2;
            continue;
        }
        if (ch == '\\' and j + 1 < src.len) {
            const e = src[j + 1];
            if (numericEscape(src, j + 1)) |ne| {
                if (ne.byte == ']') rsb = true else if (ne.byte == '-') dash = true else body.push(ne.byte);
                j += 1 + ne.len;
                continue;
            }
            if (simpleEscape(e)) |b| {
                body.push(b);
            } else if (e == ']') rsb = true else if (e == '-') dash = true else if (e == '\\') body.push('\\') else if (e == '^' and body.items.len == 0) {
                body.push('\\'); // keep literal ^ from becoming a negation (never first after '[')
                body.items.len -= 1;
                dash = dash; // no-op
                body.push('^');
                // a leading '^' would negate; move it after the first item by marking
            } else body.push(e);
            j += 2;
            continue;
        }
        body.push(ch);
        j += 1;
    }
    out.push('[');
    if (negate) out.push('^');
    if (rsb) out.push(']');
    // a literal '^' must not be first when not negated
    if (!negate and !rsb and body.items.len > 0 and body.items[0] == '^') {
        out.pushSlice(body.items[1..]);
        out.push('^');
    } else out.pushSlice(body.items);
    if (dash) out.push('-');
    out.push(']');
    return j + 1;
}
fn translateRegex(src: []const u8) ![]const u8 {
    var out = u.Vec(u8).init(A);
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        switch (ch) {
            '\\' => {
                if (i + 1 >= src.len) {
                    out.push('\\');
                    out.push('\\');
                    i += 1;
                    continue;
                }
                const e = src[i + 1];
                if (numericEscape(src, i + 1)) |ne| {
                    pushLit(&out, ne.byte);
                    i += 1 + ne.len;
                    continue;
                }
                if (e == 'y') {
                    out.push('\\');
                    out.push('b');
                } else if (e == 'b') {
                    out.push(0x08);
                } else if (simpleEscape(e)) |b| {
                    pushLit(&out, b);
                } else if (e == 'B' or e == '<' or e == '>' or e == 'w' or e == 'W' or e == 's' or e == 'S') {
                    out.push('\\');
                    out.push(e);
                } else if (std.ascii.isAlphanumeric(e)) {
                    out.push(e);
                } else {
                    out.push('\\');
                    out.push(e);
                }
                i += 2;
            },
            '[' => i = try translateBracket(src, i, &out),
            '{' => {
                if (out.items.len > 0 and validInterval(src, i)) out.push('{') else {
                    out.push('\\');
                    out.push('{');
                }
                i += 1;
            },
            else => {
                out.push(ch);
                i += 1;
            },
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- AST
const Tag = enum {
    trx, symelem, icall, ext, s_switch, s_case,
    num, str, regex, gvar, lvar, field, index, assign, cond, lor, land, in_, match, nmatch,
    cmp, concat, arith, neg, pos, not, preinc, predec, postinc, postdec, builtin, call,
    getline, group,
    s_expr, s_print, s_printf, s_if, s_while, s_do, s_for, s_forin, s_block, s_next,
    s_nextfile, s_exit, s_return, s_break, s_continue, s_delete,
};
pub const Node = struct {
    tag: Tag,
    op: u8 = 0,
    a: ?*Node = null,
    b: ?*Node = null,
    c: ?*Node = null,
    d: ?*Node = null,
    list: []*Node = &.{},
    n: f64 = 0,
    s: []const u8 = "",
    i: usize = 0,
    rx: ?*Rx = null,
    text: []const u8 = "", // a number as it was written
    count: u32 = 0, // how often a statement ran (--profile)
};
pub const RuleKind = enum { begin, end, main, beginfile, endfile };
pub const Rule = struct { kind: RuleKind, p1: ?*Node, p2: ?*Node, action: ?*Node, in_range: bool = false, tested: u32 = 0, ran: u32 = 0 };
pub const Func = struct { name: []const u8, nparams: usize = 0, body: ?*Node = null, defined: bool = false, params: []const []const u8 = &.{}, count: u32 = 0 };

const B = enum {
    length, substr, index, split, sub, gsub, match, sprintf, sin, cos, atan2, exp, log, sqrt, int,
    rand, srand, tolower, toupper, system, close, fflush, gensub, strftime, systime, mktime,
    asort, asorti, patsplit, @"and", @"or", xor, lshift, rshift, compl, strtonum, isarray, typeof,
    mkbool, dcgettext, dcngettext, bindtextdomain,
};
/// The least and the most arguments of each builtin function.
fn arity(b: B) [2]u8 {
    return switch (b) {
        .length, .rand, .systime, .srand, .fflush => .{ 0, if (b == .rand or b == .systime) 0 else 1 },
        .strftime => .{ 0, 3 },
        .sin, .cos, .exp, .log, .sqrt, .int, .tolower, .toupper, .system, .compl, .strtonum, .isarray, .mkbool => .{ 1, 1 },
        .close, .mktime, .typeof, .bindtextdomain => .{ 1, 2 },
        .asort, .asorti, .dcgettext => .{ 1, 3 },
        .index, .atan2, .lshift, .rshift => .{ 2, 2 },
        .substr, .sub, .gsub, .match => .{ 2, 3 },
        .split, .patsplit => .{ 2, 4 },
        .gensub => .{ 3, 4 },
        .dcngettext => .{ 3, 5 },
        .sprintf => .{ 1, 255 },
        .@"and", .@"or", .xor => .{ 2, 255 },
    };
}
/// What POSIX awk has; everything else is not a function name with --traditional and --posix.
fn isPosixFn(b: B) bool {
    return switch (b) {
        .length, .substr, .index, .split, .sub, .gsub, .match, .sprintf, .sin, .cos, .atan2, .exp, .log, .sqrt, .int, .rand, .srand, .tolower, .toupper, .system, .close, .fflush => true,
        else => false,
    };
}
/// Functions of the loadable extensions (`@load`), which are built in here.
const E = enum { ord, chr, gettimeofday, sleep, chdir, stat, readfile, fnmatch, fork, waitpid, wait, intdiv };
const extensions = [_]struct { []const u8, []const E }{
    .{ "ordchr", &.{ .ord, .chr } },        .{ "time", &.{ .gettimeofday, .sleep } },
    .{ "filefuncs", &.{ .chdir, .stat } },  .{ "readfile", &.{.readfile} },
    .{ "fnmatch", &.{.fnmatch} },           .{ "fork", &.{ .fork, .waitpid, .wait } },
    .{ "intdiv", &.{.intdiv} },
};

// ---------------------------------------------------------------- lexer
const T = enum {
    eof, nl, lbrace, rbrace, lparen, rparen, lbracket, rbracket, semi, comma, plus, minus, star,
    slash, percent, caret, not, gt, lt, pipe, question, colon, tilde, nomatch, dollar, assign,
    add_assign, sub_assign, mul_assign, div_assign, mod_assign, pow_assign, eq, ne, le, ge,
    and_, or_, incr, decr, append, number, string, ere, funcname, name, builtin,
    kw_begin, kw_end, kw_beginfile, kw_endfile, kw_function, kw_if, kw_else, kw_while, kw_for,
    kw_do, kw_break, kw_continue, kw_next, kw_nextfile, kw_exit, kw_return, kw_delete, kw_in,
    kw_getline, kw_print, kw_printf, at, pipe_amp, kw_switch, kw_case, kw_default,
};
const Tok = struct { t: T = .eof, s: []const u8 = "", n: f64 = 0, start: usize = 0, b: B = .length, text: []const u8 = "" };
const keywords = [_]struct { []const u8, T }{
    .{ "BEGIN", .kw_begin },       .{ "END", .kw_end },     .{ "BEGINFILE", .kw_beginfile },
    .{ "ENDFILE", .kw_endfile },   .{ "function", .kw_function }, .{ "func", .kw_function },
    .{ "if", .kw_if },             .{ "else", .kw_else },   .{ "while", .kw_while },
    .{ "for", .kw_for },           .{ "do", .kw_do },       .{ "break", .kw_break },
    .{ "continue", .kw_continue }, .{ "next", .kw_next },   .{ "nextfile", .kw_nextfile },
    .{ "exit", .kw_exit },         .{ "return", .kw_return }, .{ "delete", .kw_delete },
    .{ "in", .kw_in },             .{ "getline", .kw_getline }, .{ "print", .kw_print },
    .{ "printf", .kw_printf },     .{ "switch", .kw_switch }, .{ "case", .kw_case },
    .{ "default", .kw_default },
};

const SLOT_NF = 0;
const SLOT_NR = 1;
const SLOT_FNR = 2;
const SLOT_FS = 3;
const SLOT_OFS = 4;
const SLOT_ORS = 5;
const SLOT_RS = 6;
const SLOT_FILENAME = 7;
const SLOT_SUBSEP = 8;
const SLOT_RSTART = 9;
const SLOT_RLENGTH = 10;
const SLOT_CONVFMT = 11;
const SLOT_OFMT = 12;
const SLOT_ENVIRON = 13;
const SLOT_ARGC = 14;
const SLOT_ARGV = 15;
const SLOT_RT = 16;
const SLOT_IGNORECASE = 17;
const SLOT_FPAT = 18;
const SLOT_FIELDWIDTHS = 19;
const SLOT_PREC = 20;
const SLOT_ROUNDMODE = 21;
/// Assignments to the slots up to here have side effects.
const SLOT_LAST_SYNCED = 21;
const SLOT_ERRNO = 22;
const SLOT_ARGIND = 23;
const SLOT_PROCINFO = 24;
const SLOT_SYMTAB = 25;
const SLOT_FUNCTAB = 26;
const SLOT_LINT = 27;
const SLOT_BINMODE = 28;
const SLOT_TEXTDOMAIN = 29;
const special_names = [_][]const u8{ "NF", "NR", "FNR", "FS", "OFS", "ORS", "RS", "FILENAME", "SUBSEP", "RSTART", "RLENGTH", "CONVFMT", "OFMT", "ENVIRON", "ARGC", "ARGV", "RT", "IGNORECASE", "FPAT", "FIELDWIDTHS", "PREC", "ROUNDMODE", "ERRNO", "ARGIND", "PROCINFO", "SYMTAB", "FUNCTAB", "LINT", "BINMODE", "TEXTDOMAIN" };

const Parser = struct {
    it: *Interp,
    src: []const u8,
    pos: usize = 0,
    peeked: ?Tok = null,
    params: []const []const u8 = &.{},
    no_gt: bool = false,
    no_in: bool = false,
    /// The file being parsed ("" for the command line) and the namespace in force.
    file: []const u8 = "",
    ns: []const u8 = "awk",
    rule: ?RuleKind = null,
    in_func: bool = false,
    loops: usize = 0,
    switches: usize = 0,
    quiet: bool = false,

    const Saved = struct { pos: usize, peeked: ?Tok };
    /// The full name of a variable or function: `ns::name` outside of the namespace "awk".
    fn resolve(self: *Parser, name: []const u8) []const u8 {
        if (std.mem.startsWith(u8, name, "awk::")) return name[5..];
        if (std.mem.eql(u8, self.ns, "awk") or std.mem.indexOf(u8, name, "::") != null) return name;
        for (name) |ch| {
            if (std.ascii.isLower(ch)) break;
        } else return name;
        return u.allocPrint(A, "{s}::{s}", .{ self.ns, name }) catch @panic("oom");
    }
    fn save(self: *Parser) Saved {
        return .{ .pos = self.pos, .peeked = self.peeked };
    }
    fn restore(self: *Parser, s: Saved) void {
        self.pos = s.pos;
        self.peeked = s.peeked;
    }
    fn fail(self: *Parser, msg: []const u8) error{Syntax} {
        var line: usize = 1;
        for (self.src[0..@min(self.pos, self.src.len)]) |ch| if (ch == '\n') {
            line += 1;
        };
        // a trial parse (the parentheses after print) is repeated, so say it once
        if (!self.quiet) say("{s}{s}line {d}: syntax error: {s}\n", .{ self.file, if (self.file.len > 0) ": " else "", line, msg });
        return error.Syntax;
    }
    fn peek(self: *Parser) !Tok {
        if (self.peeked) |t| return t;
        const t = try self.lex();
        self.peeked = t;
        return t;
    }
    fn next(self: *Parser) !Tok {
        const t = try self.peek();
        self.peeked = null;
        return t;
    }
    fn accept(self: *Parser, t: T) !bool {
        if ((try self.peek()).t == t) {
            self.peeked = null;
            return true;
        }
        return false;
    }
    fn expect(self: *Parser, t: T, what: []const u8) !void {
        if (!try self.accept(t)) return self.fail(what);
    }
    fn skipNl(self: *Parser) !void {
        while ((try self.peek()).t == .nl) self.peeked = null;
    }
    fn skipTerms(self: *Parser) !void {
        while (true) {
            const t = (try self.peek()).t;
            if (t == .nl or t == .semi) self.peeked = null else break;
        }
    }

    fn lex(self: *Parser) !Tok {
        const s = self.src;
        while (self.pos < s.len) {
            const ch = s[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r') {
                self.pos += 1;
            } else if (ch == '\\' and self.pos + 1 < s.len and s[self.pos + 1] == '\n') {
                self.pos += 2;
            } else if (ch == '\\' and self.pos + 2 < s.len and s[self.pos + 1] == '\r' and s[self.pos + 2] == '\n') {
                self.pos += 3;
            } else if (ch == '#') {
                while (self.pos < s.len and s[self.pos] != '\n') self.pos += 1;
            } else break;
        }
        const start = self.pos;
        if (self.pos >= s.len) return .{ .t = .eof, .start = start };
        const ch = s[self.pos];
        self.pos += 1;
        const nx: u8 = if (self.pos < s.len) s[self.pos] else 0;
        const simple = struct {
            fn tok(t: T, st: usize) Tok {
                return .{ .t = t, .start = st };
            }
        };
        switch (ch) {
            '\n' => return simple.tok(.nl, start),
            '{' => return simple.tok(.lbrace, start),
            '}' => return simple.tok(.rbrace, start),
            '(' => return simple.tok(.lparen, start),
            ')' => return simple.tok(.rparen, start),
            '[' => return simple.tok(.lbracket, start),
            ']' => return simple.tok(.rbracket, start),
            ';' => return simple.tok(.semi, start),
            ',' => return simple.tok(.comma, start),
            '?' => return simple.tok(.question, start),
            ':' => return simple.tok(.colon, start),
            '$' => return simple.tok(.dollar, start),
            '~' => return simple.tok(.tilde, start),
            '@' => return simple.tok(.at, start),
            '+' => {
                if (nx == '+') {
                    self.pos += 1;
                    return simple.tok(.incr, start);
                }
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.add_assign, start);
                }
                return simple.tok(.plus, start);
            },
            '-' => {
                if (nx == '-') {
                    self.pos += 1;
                    return simple.tok(.decr, start);
                }
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.sub_assign, start);
                }
                return simple.tok(.minus, start);
            },
            '*' => {
                if (nx == '*') {
                    self.pos += 1;
                    if (self.pos < s.len and s[self.pos] == '=') {
                        self.pos += 1;
                        return simple.tok(.pow_assign, start);
                    }
                    return simple.tok(.caret, start);
                }
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.mul_assign, start);
                }
                return simple.tok(.star, start);
            },
            '/' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.div_assign, start);
                }
                return simple.tok(.slash, start);
            },
            '%' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.mod_assign, start);
                }
                return simple.tok(.percent, start);
            },
            '^' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.pow_assign, start);
                }
                return simple.tok(.caret, start);
            },
            '!' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.ne, start);
                }
                if (nx == '~') {
                    self.pos += 1;
                    return simple.tok(.nomatch, start);
                }
                return simple.tok(.not, start);
            },
            '>' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.ge, start);
                }
                if (nx == '>') {
                    self.pos += 1;
                    return simple.tok(.append, start);
                }
                return simple.tok(.gt, start);
            },
            '<' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.le, start);
                }
                return simple.tok(.lt, start);
            },
            '=' => {
                if (nx == '=') {
                    self.pos += 1;
                    return simple.tok(.eq, start);
                }
                return simple.tok(.assign, start);
            },
            '&' => {
                if (nx == '&') {
                    self.pos += 1;
                    return simple.tok(.and_, start);
                }
                return self.fail("unexpected '&'");
            },
            '|' => {
                if (nx == '|') {
                    self.pos += 1;
                    return simple.tok(.or_, start);
                }
                if (nx == '&') {
                    self.pos += 1;
                    return simple.tok(.pipe_amp, start);
                }
                return simple.tok(.pipe, start);
            },
            '"' => {
                var out = u.Vec(u8).init(A);
                while (true) {
                    if (self.pos >= s.len or s[self.pos] == '\n') return self.fail("unterminated string");
                    const d = s[self.pos];
                    self.pos += 1;
                    if (d == '"') break;
                    if (d != '\\') {
                        out.push(d);
                        continue;
                    }
                    if (self.pos >= s.len) return self.fail("unterminated string");
                    const e = s[self.pos];
                    if (e == '\n') {
                        self.pos += 1;
                        continue;
                    }
                    if (numericEscape(s, self.pos)) |ne| {
                        out.push(ne.byte);
                        self.pos += ne.len;
                        continue;
                    }
                    if (unicodeEscape(s, self.pos)) |ue| {
                        out.pushSlice(ue.bytes[0..ue.n]);
                        self.pos += ue.len;
                        continue;
                    }
                    self.pos += 1;
                    if (simpleEscape(e)) |b| out.push(b) else if (e == '\\') out.push('\\') else if (std.ascii.isAlphanumeric(e) or e == '.' or e == '[' or e == ']' or e == '(' or e == ')' or e == '*' or e == '+' or e == '?' or e == '{' or e == '}' or e == '|' or e == '^' or e == '$') {
                        // gawk: unknown escapes drop the backslash (warning), except regex
                        // metacharacters which are kept so "\." works as a dynamic regexp.
                        if (std.ascii.isAlphanumeric(e)) out.push(e) else {
                            out.push(e);
                        }
                    } else out.push(e);
                }
                return .{ .t = .string, .s = out.items, .start = start };
            },
            else => {},
        }
        if (std.ascii.isDigit(ch) or (ch == '.' and std.ascii.isDigit(nx))) {
            self.pos = start;
            if (ch == '0' and (nx == 'x' or nx == 'X') and self.pos + 2 < s.len and std.ascii.isHex(s[self.pos + 2])) {
                var j = self.pos + 2;
                var v: f64 = 0;
                while (j < s.len and std.ascii.isHex(s[j])) : (j += 1) v = v * 16 + @as(f64, @floatFromInt(std.fmt.charToDigit(s[j], 16) catch 0));
                self.pos = j;
                return .{ .t = .number, .n = v, .start = start, .text = s[start..j] };
            }
            const p = numPrefix(s[start..]);
            self.pos = start + p.len;
            const text = s[start..self.pos];
            if (text.len > 1 and text[0] == '0' and std.mem.indexOfAny(u8, text, ".eE89") == null) {
                return .{ .t = .number, .n = @floatFromInt(std.fmt.parseInt(u64, text, 8) catch 0), .start = start, .text = text };
            }
            return .{ .t = .number, .n = p.n, .start = start, .text = text };
        }
        if (std.ascii.isAlphabetic(ch) or ch == '_') {
            var j = self.pos;
            while (j < s.len) {
                if (std.ascii.isAlphanumeric(s[j]) or s[j] == '_') j += 1 else if (s[j] == ':' and j + 2 < s.len and s[j + 1] == ':' and (std.ascii.isAlphabetic(s[j + 2]) or s[j + 2] == '_') and std.mem.indexOfScalar(u8, s[start..j], ':') == null) j += 2 else break;
            }
            self.pos = j;
            // _"text" is a string to be translated
            if (j == start + 1 and ch == '_' and j < s.len and s[j] == '"') {
                var t = try self.lex();
                t.start = start;
                self.it.messages.push(.{ t.s, "" });
                return t;
            }
            var word = s[start..j];
            const old = self.it.posix;
            if (std.mem.startsWith(u8, word, "awk::") and !std.mem.eql(u8, word, "awk::")) {
                if (std.meta.stringToEnum(B, word[5..]) != null) word = word[5..];
            }
            for (keywords) |kw| if (std.mem.eql(u8, kw[0], word) and !(old and switch (kw[1]) {
                .kw_switch, .kw_case, .kw_default, .kw_beginfile, .kw_endfile => true,
                else => false,
            })) return .{ .t = kw[1], .s = word, .start = start };
            if (std.meta.stringToEnum(B, word)) |b| if (!old or isPosixFn(b)) return .{ .t = .builtin, .s = word, .b = b, .start = start };
            if (self.pos < s.len and s[self.pos] == '(') return .{ .t = .funcname, .s = word, .start = start };
            return .{ .t = .name, .s = word, .start = start };
        }
        return self.fail("unexpected character");
    }

    /// Re-scan from a '/' or '/=' token as a regular expression literal.
    fn scanRegex(self: *Parser, tok: Tok) ![]const u8 {
        self.pos = tok.start + 1;
        self.peeked = null;
        const s = self.src;
        var out = u.Vec(u8).init(A);
        var in_br = false;
        while (true) {
            if (self.pos >= s.len or s[self.pos] == '\n') return self.fail("unterminated regexp");
            const ch = s[self.pos];
            self.pos += 1;
            if (ch == '\\' and self.pos < s.len) {
                const e = s[self.pos];
                self.pos += 1;
                if (e == '/') out.push('/') else {
                    out.push('\\');
                    out.push(e);
                }
                continue;
            }
            if (in_br) {
                if (ch == ']') in_br = false;
                out.push(ch);
                continue;
            }
            if (ch == '[') {
                in_br = true;
                out.push(ch);
                // a leading ']' or '^]' is literal
                if (self.pos < s.len and s[self.pos] == '^') {
                    out.push('^');
                    self.pos += 1;
                }
                if (self.pos < s.len and s[self.pos] == ']') {
                    out.push(']');
                    self.pos += 1;
                }
                continue;
            }
            if (ch == '/') break;
            out.push(ch);
        }
        return out.items;
    }

    // ---- program
    fn parseProgram(self: *Parser) !void {
        const it = self.it;
        while (true) {
            try self.skipTerms();
            const t = try self.peek();
            if (t.t == .eof) break;
            if (t.t == .kw_function) {
                try self.parseFunction();
                continue;
            }
            if (t.t == .at) {
                try self.directive();
                continue;
            }
            var rule = Rule{ .kind = .main, .p1 = null, .p2 = null, .action = null };
            switch (t.t) {
                .kw_begin, .kw_end, .kw_beginfile, .kw_endfile => {
                    _ = try self.next();
                    rule.kind = switch (t.t) {
                        .kw_begin => .begin,
                        .kw_end => .end,
                        .kw_beginfile => .beginfile,
                        else => .endfile,
                    };
                    if ((try self.peek()).t != .lbrace) return self.fail("BEGIN/END require an action");
                },
                .lbrace => {},
                else => {
                    rule.p1 = try self.parseExpr();
                    if (try self.accept(.comma)) {
                        try self.skipNl();
                        rule.p2 = try self.parseExpr();
                    }
                },
            }
            self.rule = rule.kind;
            if ((try self.peek()).t == .lbrace) rule.action = try self.parseBlock();
            self.rule = null;
            it.rules.push(rule);
            const e = (try self.peek()).t;
            if (e != .eof and e != .nl and e != .semi and e != .rbrace and rule.action == null) return self.fail("unexpected token after pattern");
        }
    }
    /// @include "file", @load "extension", @namespace "name"
    fn directive(self: *Parser) error{ Syntax, OutOfMemory }!void {
        const it = self.it;
        _ = try self.next();
        const what = (try self.next()).s;
        const arg = try self.next();
        if (arg.t != .string) return self.fail("a string is expected after @include, @load and @namespace");
        const e = (try self.peek()).t;
        if (e != .nl and e != .semi and e != .eof) return self.fail("unexpected token");
        if (std.mem.eql(u8, what, "namespace")) {
            for (arg.s, 0..) |ch, i| if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (i > 0 and std.ascii.isDigit(ch)))) return self.fail("not a valid namespace name");
            if (arg.s.len == 0) return self.fail("not a valid namespace name");
            self.ns = arg.s;
        } else if (std.mem.eql(u8, what, "load")) {
            if (!it.loadExt(arg.s)) return error.Syntax;
        } else if (std.mem.eql(u8, what, "include")) {
            if (std.mem.eql(u8, arg.s, "inplace") or std.mem.eql(u8, arg.s, "inplace.awk")) {
                it.inplace = true;
                return;
            }
            const f = findSource(arg.s) orelse {
                say("{s}{s}error: cannot open source file `{s}' for reading: No such file or directory\n", .{ self.file, if (self.file.len > 0) ": " else "", arg.s });
                return error.Syntax;
            };
            for (it.included.items) |old| if (std.mem.eql(u8, old, f.path)) return;
            it.included.push(f.path);
            var inner = Parser{ .it = it, .src = f.data, .file = f.path };
            try inner.parseProgram();
        } else return self.fail("unknown @ directive");
    }
    fn parseFunction(self: *Parser) !void {
        _ = try self.next();
        const name_tok = try self.next();
        if (name_tok.t != .name and name_tok.t != .funcname) return self.fail("function name expected");
        try self.expect(.lparen, "'(' expected");
        var params = u.Vec([]const u8).init(A);
        try self.skipNl();
        while ((try self.peek()).t != .rparen) {
            const p = try self.next();
            if (p.t != .name) return self.fail("parameter name expected");
            for (params.items) |q| if (std.mem.eql(u8, q, p.s)) return self.fail("duplicate parameter name");
            params.push(p.s);
            try self.skipNl();
            if (!try self.accept(.comma)) break;
            try self.skipNl();
        }
        try self.expect(.rparen, "')' expected");
        try self.skipNl();
        const idx = self.it.funcIndex(self.resolve(name_tok.s));
        const f = &self.it.funcs.items[idx];
        if (f.defined) return self.fail("function redefined");
        f.defined = true;
        f.nparams = params.items.len;
        f.params = params.items;
        self.params = params.items;
        self.in_func = true;
        const body = try self.parseBlock();
        self.in_func = false;
        self.params = &.{};
        self.it.funcs.items[idx].body = body;
    }
    fn parseBlock(self: *Parser) !*Node {
        try self.expect(.lbrace, "'{' expected");
        var list = u.Vec(*Node).init(A);
        while (true) {
            try self.skipTerms();
            if ((try self.peek()).t == .rbrace) {
                self.peeked = null;
                break;
            }
            if ((try self.peek()).t == .eof) return self.fail("missing '}'");
            list.push(try self.parseStmt());
        }
        return self.mk(.{ .tag = .s_block, .list = list.items });
    }
    fn mk(self: *Parser, n: Node) !*Node {
        _ = self;
        const p = try A.create(Node);
        p.* = n;
        return p;
    }
    fn endSimple(self: *Parser) !void {
        const t = (try self.peek()).t;
        switch (t) {
            .semi, .nl => {
                self.peeked = null;
            },
            .rbrace, .eof => {},
            else => return self.fail("unexpected token"),
        }
    }
    fn parseLoopBody(self: *Parser) !*Node {
        self.loops += 1;
        defer self.loops -= 1;
        return self.parseSimpleOrBlockBody();
    }
    fn parseSimpleOrBlockBody(self: *Parser) !*Node {
        try self.skipNl();
        if ((try self.peek()).t == .semi) {
            self.peeked = null;
            return self.mk(.{ .tag = .s_block });
        }
        return self.parseStmt();
    }
    fn parseStmt(self: *Parser) error{ Syntax, OutOfMemory }!*Node {
        const t = try self.peek();
        switch (t.t) {
            .lbrace => return self.parseBlock(),
            .semi => {
                self.peeked = null;
                return self.mk(.{ .tag = .s_block });
            },
            .kw_if => {
                _ = try self.next();
                try self.expect(.lparen, "'(' expected after if");
                const cond = try self.parseExpr();
                try self.expect(.rparen, "')' expected");
                const then = try self.parseSimpleOrBlockBody();
                const sv = self.save();
                try self.skipTerms();
                var els: ?*Node = null;
                if ((try self.peek()).t == .kw_else) {
                    _ = try self.next();
                    els = try self.parseSimpleOrBlockBody();
                } else self.restore(sv);
                return self.mk(.{ .tag = .s_if, .a = cond, .b = then, .c = els });
            },
            .kw_switch => {
                _ = try self.next();
                try self.expect(.lparen, "'(' expected after switch");
                const value = try self.parseExpr();
                try self.expect(.rparen, "')' expected");
                try self.skipNl();
                try self.expect(.lbrace, "'{' expected");
                self.switches += 1;
                defer self.switches -= 1;
                var cases = u.Vec(*Node).init(A);
                var stmts = u.Vec(*Node).init(A);
                while (true) {
                    try self.skipTerms();
                    const k = try self.next();
                    var label: ?*Node = null;
                    switch (k.t) {
                        .rbrace => break,
                        .kw_case => label = try self.parsePrintable(),
                        .kw_default => for (cases.items) |old| {
                            if (old.a == null) return self.fail("duplicate `default' in switch body");
                        },
                        else => return self.fail("`case' or `default' expected"),
                    }
                    try self.skipNl();
                    try self.expect(.colon, "':' expected");
                    stmts = u.Vec(*Node).init(A);
                    while (true) {
                        try self.skipTerms();
                        const n = (try self.peek()).t;
                        if (n == .kw_case or n == .kw_default or n == .rbrace) break;
                        if (n == .eof) return self.fail("missing '}'");
                        stmts.push(try self.parseStmt());
                    }
                    cases.push(try self.mk(.{ .tag = .s_case, .a = label, .list = stmts.items }));
                }
                return self.mk(.{ .tag = .s_switch, .a = value, .list = cases.items });
            },
            .kw_while => {
                _ = try self.next();
                try self.expect(.lparen, "'(' expected after while");
                const cond = try self.parseExpr();
                try self.expect(.rparen, "')' expected");
                if ((try self.peek()).t == .semi) {
                    self.peeked = null;
                    return self.mk(.{ .tag = .s_while, .a = cond, .b = try self.mk(.{ .tag = .s_block }) });
                }
                const body = try self.parseLoopBody();
                return self.mk(.{ .tag = .s_while, .a = cond, .b = body });
            },
            .kw_do => {
                _ = try self.next();
                const body = try self.parseLoopBody();
                try self.skipTerms();
                if (!try self.accept(.kw_while)) return self.fail("'while' expected after do body");
                try self.expect(.lparen, "'(' expected");
                const cond = try self.parseExpr();
                try self.expect(.rparen, "')' expected");
                try self.endSimple();
                return self.mk(.{ .tag = .s_do, .a = body, .b = cond });
            },
            .kw_for => {
                _ = try self.next();
                try self.expect(.lparen, "'(' expected after for");
                const sv = self.save();
                if ((try self.peek()).t == .name) {
                    const var_tok = try self.next();
                    if (try self.accept(.kw_in)) {
                        const arr_tok = try self.peek();
                        if (arr_tok.t == .name) {
                            const arr = try self.arrayRef();
                            if (try self.accept(.rparen)) {
                                const v = try self.varNode(var_tok.s);
                                const body = try self.parseLoopBody();
                                return self.mk(.{ .tag = .s_forin, .a = v, .b = arr, .c = body });
                            }
                        }
                    }
                }
                self.restore(sv);
                var init_n: ?*Node = null;
                var cond_n: ?*Node = null;
                var incr_n: ?*Node = null;
                if ((try self.peek()).t != .semi) init_n = try self.parseSimpleStmtExpr();
                try self.expect(.semi, "';' expected in for");
                try self.skipNl();
                if ((try self.peek()).t != .semi) cond_n = try self.parseExpr();
                try self.expect(.semi, "';' expected in for");
                try self.skipNl();
                if ((try self.peek()).t != .rparen) incr_n = try self.parseSimpleStmtExpr();
                try self.expect(.rparen, "')' expected");
                if ((try self.peek()).t == .semi) {
                    self.peeked = null;
                    return self.mk(.{ .tag = .s_for, .a = init_n, .b = cond_n, .c = incr_n, .d = try self.mk(.{ .tag = .s_block }) });
                }
                const body = try self.parseLoopBody();
                return self.mk(.{ .tag = .s_for, .a = init_n, .b = cond_n, .c = incr_n, .d = body });
            },
            else => {},
        }
        const n = try self.parseSimpleStmt();
        try self.endSimple();
        return n;
    }
    /// The constant after `case`.
    fn parsePrintable(self: *Parser) !*Node {
        const t = (try self.peek()).t;
        return switch (t) {
            .number, .string, .slash, .div_assign, .at => self.parsePrimary(),
            .minus, .plus => self.parseUnary(),
            else => self.fail("a constant is expected after `case'"),
        };
    }
    fn parseSimpleStmtExpr(self: *Parser) !*Node {
        const e = try self.parseExpr();
        return self.mk(.{ .tag = .s_expr, .a = e });
    }
    fn parseSimpleStmt(self: *Parser) !*Node {
        const t = try self.peek();
        switch (t.t) {
            .kw_next => {
                _ = try self.next();
                if (self.rule) |k| if (k != .main) return self.fail("`next' used in a special rule");
                return self.mk(.{ .tag = .s_next });
            },
            .kw_nextfile => {
                _ = try self.next();
                if (self.rule) |k| if (k != .main and k != .beginfile) return self.fail("`nextfile' used in a special rule");
                return self.mk(.{ .tag = .s_nextfile });
            },
            .kw_break => {
                _ = try self.next();
                if (self.loops + self.switches == 0) return self.fail("`break' is not allowed outside a loop or switch");
                return self.mk(.{ .tag = .s_break });
            },
            .kw_continue => {
                _ = try self.next();
                if (self.loops == 0) return self.fail("`continue' is not allowed outside a loop");
                return self.mk(.{ .tag = .s_continue });
            },
            .kw_exit, .kw_return => {
                _ = try self.next();
                if (t.t == .kw_return and !self.in_func) return self.fail("`return' used outside function context");
                var e: ?*Node = null;
                const p = (try self.peek()).t;
                if (p != .semi and p != .nl and p != .rbrace and p != .eof) e = try self.parseExpr();
                return self.mk(.{ .tag = if (t.t == .kw_exit) .s_exit else .s_return, .a = e });
            },
            .kw_delete => {
                _ = try self.next();
                const paren = try self.accept(.lparen);
                const ref = try self.arrayRef();
                if (paren) try self.expect(.rparen, "')' expected");
                // the last subscript names the element to delete
                if (ref.tag == .index) return self.mk(.{ .tag = .s_delete, .a = ref.a, .list = ref.list });
                return self.mk(.{ .tag = .s_delete, .a = ref, .op = 1 });
            },
            .kw_print, .kw_printf => return self.parsePrint(),
            else => return self.parseSimpleStmtExpr(),
        }
    }
    fn parsePrint(self: *Parser) !*Node {
        const kw = try self.next();
        var args = u.Vec(*Node).init(A);
        const old_gt = self.no_gt;
        defer self.no_gt = old_gt;
        const p = (try self.peek()).t;
        var done = false;
        if (p == .lparen) {
            // try "(list)" followed by end of statement or a redirection
            const sv = self.save();
            _ = try self.next();
            self.no_gt = false;
            var tmp = u.Vec(*Node).init(A);
            var ok = true;
            while (true) {
                try self.skipNl();
                const loud = self.quiet;
                self.quiet = true;
                const got = self.parseExpr();
                self.quiet = loud;
                const e = got catch {
                    ok = false;
                    break;
                };
                tmp.push(e);
                try self.skipNl();
                if (!try self.accept(.comma)) break;
            }
            if (ok and try self.accept(.rparen)) {
                const after = (try self.peek()).t;
                if (after == .semi or after == .nl or after == .rbrace or after == .eof or after == .gt or after == .append or after == .pipe or after == .pipe_amp) {
                    args = tmp;
                    done = true;
                }
            }
            if (!done) self.restore(sv);
        }
        if (!done and p != .semi and p != .nl and p != .rbrace and p != .eof and p != .gt and p != .append and p != .pipe and p != .pipe_amp) {
            self.no_gt = true;
            while (true) {
                args.push(try self.parseExpr());
                if (!try self.accept(.comma)) break;
                try self.skipNl();
            }
        }
        self.no_gt = old_gt;
        var redirect: u8 = 0;
        var target: ?*Node = null;
        const r = (try self.peek()).t;
        if (r == .gt or r == .append or r == .pipe or r == .pipe_amp) {
            _ = try self.next();
            redirect = switch (r) {
                .gt => '>',
                .append => 'a',
                .pipe_amp => '&',
                else => '|',
            };
            self.no_gt = true;
            target = try self.parseConcat();
            self.no_gt = old_gt;
        }
        if (kw.t == .kw_printf and args.items.len == 0) return self.fail("printf: no format");
        return self.mk(.{ .tag = if (kw.t == .kw_print) .s_print else .s_printf, .list = args.items, .op = redirect, .a = target });
    }

    // ---- variables
    fn varNode(self: *Parser, name: []const u8) !*Node {
        for (self.params, 0..) |p, i| if (std.mem.eql(u8, p, name)) return self.mk(.{ .tag = .lvar, .i = i, .s = name });
        const full = self.resolve(name);
        return self.mk(.{ .tag = .gvar, .i = self.it.globalSlot(full), .s = full });
    }
    /// A name and any number of subscripts.
    fn arrayRef(self: *Parser) !*Node {
        const t = try self.next();
        if (t.t != .name) return self.fail("array name expected");
        return self.subscripts(try self.varNode(t.s));
    }
    fn subscripts(self: *Parser, base: *Node) error{ Syntax, OutOfMemory }!*Node {
        var node = base;
        while ((try self.peek()).t == .lbracket) {
            _ = try self.next();
            var subs = u.Vec(*Node).init(A);
            const old_gt = self.no_gt;
            const old_in = self.no_in;
            self.no_gt = false;
            self.no_in = false;
            defer {
                self.no_gt = old_gt;
                self.no_in = old_in;
            }
            while (true) {
                try self.skipNl();
                subs.push(try self.parseExpr());
                try self.skipNl();
                if (!try self.accept(.comma)) break;
            }
            try self.expect(.rbracket, "']' expected");
            node = try self.mk(.{ .tag = if (node.tag == .gvar and node.i == SLOT_SYMTAB) .symelem else .index, .a = node, .list = subs.items, .s = base.s });
        }
        return node;
    }
    fn isLvalue(n: *Node) bool {
        return switch (n.tag) {
            .gvar, .lvar, .field, .index, .symelem => true,
            else => false,
        };
    }

    // ---- expressions
    fn parseExpr(self: *Parser) error{ Syntax, OutOfMemory }!*Node {
        const lhs = try self.parseTernary();
        const t = try self.peek();
        const op: ?u8 = switch (t.t) {
            .assign => 0,
            .add_assign => '+',
            .sub_assign => '-',
            .mul_assign => '*',
            .div_assign => '/',
            .mod_assign => '%',
            .pow_assign => '^',
            else => null,
        };
        if (op) |o| {
            if (!isLvalue(lhs)) return self.fail("assignment to non-lvalue");
            _ = try self.next();
            try self.skipNl();
            const rhs = try self.parseExpr();
            return self.mk(.{ .tag = .assign, .op = o, .a = lhs, .b = rhs });
        }
        return lhs;
    }
    fn parseTernary(self: *Parser) !*Node {
        const cond = try self.parseOr();
        if (try self.accept(.question)) {
            try self.skipNl();
            const a = try self.parseExpr();
            try self.skipNl();
            try self.expect(.colon, "':' expected");
            try self.skipNl();
            const b = try self.parseExpr();
            return self.mk(.{ .tag = .cond, .a = cond, .b = a, .c = b });
        }
        return cond;
    }
    fn parseOr(self: *Parser) !*Node {
        var lhs = try self.parseAnd();
        while (try self.accept(.or_)) {
            try self.skipNl();
            const rhs = try self.parseAnd();
            lhs = try self.mk(.{ .tag = .lor, .a = lhs, .b = rhs });
        }
        return lhs;
    }
    fn parseAnd(self: *Parser) !*Node {
        var lhs = try self.parseIn();
        while (try self.accept(.and_)) {
            try self.skipNl();
            const rhs = try self.parseIn();
            lhs = try self.mk(.{ .tag = .land, .a = lhs, .b = rhs });
        }
        return lhs;
    }
    fn parseIn(self: *Parser) !*Node {
        var lhs = try self.parseMatch();
        while (!self.no_in and (try self.peek()).t == .kw_in) {
            _ = try self.next();
            const arr = try self.arrayRef();
            var subs = u.Vec(*Node).init(A);
            subs.push(lhs);
            lhs = try self.mk(.{ .tag = .in_, .a = arr, .list = subs.items });
        }
        return lhs;
    }
    fn parseMatch(self: *Parser) !*Node {
        var lhs = try self.parseCmp();
        while (true) {
            const t = (try self.peek()).t;
            if (t != .tilde and t != .nomatch) break;
            _ = try self.next();
            const rhs = try self.parseCmp();
            lhs = try self.mk(.{ .tag = if (t == .tilde) .match else .nmatch, .a = lhs, .b = rhs });
        }
        return lhs;
    }
    fn pipeGetlineAhead(self: *Parser) !bool {
        const p = (try self.peek()).t;
        if (p != .pipe and p != .pipe_amp) return false;
        const sv = self.save();
        _ = try self.next();
        const t = (try self.peek()).t;
        self.restore(sv);
        return t == .kw_getline;
    }
    fn parseCmp(self: *Parser) !*Node {
        var lhs = try self.parseConcat();
        while (try self.pipeGetlineAhead()) {
            const amp = (try self.next()).t == .pipe_amp;
            _ = try self.next();
            const lv = try self.parseOptLvalue();
            lhs = try self.mk(.{ .tag = .getline, .op = if (amp) '&' else '|', .a = lv, .b = lhs });
        }
        while (true) {
            const t = (try self.peek()).t;
            const op: u8 = switch (t) {
                .lt => '<',
                .le => 'l',
                .gt => if (self.no_gt) return lhs else '>',
                .ge => 'g',
                .eq => '=',
                .ne => '!',
                else => return lhs,
            };
            _ = try self.next();
            const rhs = try self.parseConcat();
            lhs = try self.mk(.{ .tag = .cmp, .op = op, .a = lhs, .b = rhs });
            while (try self.pipeGetlineAhead()) {
                const amp = (try self.next()).t == .pipe_amp;
                _ = try self.next();
                const lv = try self.parseOptLvalue();
                lhs = try self.mk(.{ .tag = .getline, .op = if (amp) '&' else '|', .a = lv, .b = lhs });
            }
        }
    }
    fn parseConcat(self: *Parser) !*Node {
        var lhs = try self.parseAdd();
        while (true) {
            const t = (try self.peek()).t;
            const ok = switch (t) {
                .number, .string, .name, .funcname, .builtin, .dollar, .lparen, .incr, .decr, .at => true,
                else => false,
            };
            if (!ok) return lhs;
            const rhs = try self.parseAdd();
            lhs = try self.mk(.{ .tag = .concat, .a = lhs, .b = rhs });
        }
    }
    fn parseAdd(self: *Parser) !*Node {
        var lhs = try self.parseMul();
        while (true) {
            const t = (try self.peek()).t;
            if (t != .plus and t != .minus) return lhs;
            _ = try self.next();
            const rhs = try self.parseMul();
            lhs = try self.mk(.{ .tag = .arith, .op = if (t == .plus) '+' else '-', .a = lhs, .b = rhs });
        }
    }
    fn parseMul(self: *Parser) !*Node {
        var lhs = try self.parseUnary();
        while (true) {
            const t = (try self.peek()).t;
            const op: u8 = switch (t) {
                .star => '*',
                .slash => '/',
                .percent => '%',
                else => return lhs,
            };
            _ = try self.next();
            const rhs = try self.parseUnary();
            if (rhs.tag == .num and rhs.n == 0 and op != '*') return self.fail("division by zero attempted");
            lhs = try self.mk(.{ .tag = .arith, .op = op, .a = lhs, .b = rhs });
        }
    }
    fn parseUnary(self: *Parser) !*Node {
        const t = (try self.peek()).t;
        switch (t) {
            .not => {
                _ = try self.next();
                return self.mk(.{ .tag = .not, .a = try self.parseUnary() });
            },
            .minus => {
                _ = try self.next();
                return self.mk(.{ .tag = .neg, .a = try self.parseUnary() });
            },
            .plus => {
                _ = try self.next();
                return self.mk(.{ .tag = .pos, .a = try self.parseUnary() });
            },
            else => return self.parsePow(),
        }
    }
    fn parsePow(self: *Parser) error{ Syntax, OutOfMemory }!*Node {
        const base = try self.parsePostfix();
        if (try self.accept(.caret)) {
            const rhs = try self.parsePowOperand();
            return self.mk(.{ .tag = .arith, .op = '^', .a = base, .b = rhs });
        }
        return base;
    }
    fn parsePowOperand(self: *Parser) error{ Syntax, OutOfMemory }!*Node {
        const t = (try self.peek()).t;
        switch (t) {
            .minus => {
                _ = try self.next();
                return self.mk(.{ .tag = .neg, .a = try self.parsePowOperand() });
            },
            .plus => {
                _ = try self.next();
                return self.mk(.{ .tag = .pos, .a = try self.parsePowOperand() });
            },
            .not => {
                _ = try self.next();
                return self.mk(.{ .tag = .not, .a = try self.parsePowOperand() });
            },
            else => return self.parsePow(),
        }
    }
    fn parsePostfix(self: *Parser) !*Node {
        const p = try self.parsePrimary();
        if (isLvalue(p)) {
            const t = (try self.peek()).t;
            if (t == .incr) {
                _ = try self.next();
                return self.mk(.{ .tag = .postinc, .a = p });
            }
            if (t == .decr) {
                _ = try self.next();
                return self.mk(.{ .tag = .postdec, .a = p });
            }
        }
        return p;
    }
    fn parseOptLvalue(self: *Parser) !?*Node {
        const t = (try self.peek()).t;
        if (t == .name or t == .dollar) return try self.parsePrimary();
        return null;
    }
    fn parseArgs(self: *Parser) ![]*Node {
        var args = u.Vec(*Node).init(A);
        try self.expect(.lparen, "'(' expected");
        const old_gt = self.no_gt;
        const old_in = self.no_in;
        self.no_gt = false;
        self.no_in = false;
        defer {
            self.no_gt = old_gt;
            self.no_in = old_in;
        }
        try self.skipNl();
        if (!try self.accept(.rparen)) {
            while (true) {
                try self.skipNl();
                args.push(try self.parseExpr());
                try self.skipNl();
                if (!try self.accept(.comma)) break;
            }
            try self.expect(.rparen, "')' expected");
        }
        return args.items;
    }
    fn parsePrimary(self: *Parser) error{ Syntax, OutOfMemory }!*Node {
        const t = try self.next();
        switch (t.t) {
            .number => return self.mk(.{ .tag = .num, .n = t.n, .text = t.text, .s = self.it.bigLiteral(t.text) }),
            .at => {
                const v = try self.next();
                if (v.t == .slash or v.t == .div_assign) {
                    const src = try self.scanRegex(v);
                    _ = self.it.compileRx(src, false) catch return self.fail("bad regular expression");
                    return self.mk(.{ .tag = .trx, .s = src });
                }
                // @name(args): call the function whose name is in the variable
                if (v.t != .name and v.t != .funcname) return self.fail("unexpected token after @");
                const ref = try self.subscripts(try self.varNode(v.s));
                return self.mk(.{ .tag = .icall, .a = ref, .list = try self.parseArgs() });
            },
            .string => return self.mk(.{ .tag = .str, .s = t.s }),
            .slash, .div_assign => {
                const src = try self.scanRegex(t);
                const rx = self.it.compileRx(src, false) catch return self.fail("bad regular expression");
                return self.mk(.{ .tag = .regex, .rx = rx, .s = src });
            },
            .lparen => {
                const old_gt = self.no_gt;
                const old_in = self.no_in;
                self.no_gt = false;
                self.no_in = false;
                defer {
                    self.no_gt = old_gt;
                    self.no_in = old_in;
                }
                try self.skipNl();
                const first = try self.parseExpr();
                try self.skipNl();
                if ((try self.peek()).t == .comma) {
                    var subs = u.Vec(*Node).init(A);
                    subs.push(first);
                    while (try self.accept(.comma)) {
                        try self.skipNl();
                        subs.push(try self.parseExpr());
                        try self.skipNl();
                    }
                    try self.expect(.rparen, "')' expected");
                    if (!try self.accept(.kw_in)) return self.fail("'in' expected after (list)");
                    return self.mk(.{ .tag = .in_, .a = try self.arrayRef(), .list = subs.items });
                }
                try self.expect(.rparen, "')' expected");
                return self.mk(.{ .tag = .group, .a = first });
            },
            .dollar => {
                const nt = try self.peek();
                var operand: *Node = undefined;
                if (nt.t == .incr or nt.t == .decr) {
                    _ = try self.next();
                    const lv = try self.parsePrimary();
                    if (!isLvalue(lv)) return self.fail("++/-- needs an lvalue");
                    operand = try self.mk(.{ .tag = if (nt.t == .incr) .preinc else .predec, .a = lv });
                } else if (nt.t == .minus) {
                    _ = try self.next();
                    operand = try self.mk(.{ .tag = .neg, .a = try self.parsePrimary() });
                } else operand = try self.parsePrimary();
                return self.mk(.{ .tag = .field, .a = operand });
            },
            .incr, .decr => {
                const lv = try self.parsePrimary();
                if (!isLvalue(lv)) return self.fail("++/-- needs an lvalue");
                return self.mk(.{ .tag = if (t.t == .incr) .preinc else .predec, .a = lv });
            },
            .name => return self.subscripts(try self.varNode(t.s)),
            .funcname => {
                const args = try self.parseArgs();
                if (std.meta.stringToEnum(E, t.s)) |x| if (self.it.ext_loaded[@intFromEnum(x)]) return self.mk(.{ .tag = .ext, .i = @intFromEnum(x), .list = args, .s = t.s });
                const full = self.resolve(t.s);
                return self.mk(.{ .tag = .call, .i = self.it.funcIndex(full), .list = args, .s = full });
            },
            .builtin => {
                var args: []*Node = &.{};
                if ((try self.peek()).t == .lparen) args = try self.parseArgs() else if (t.b != .length) return self.fail("'(' expected after function name");
                const n = arity(t.b);
                if (args.len < n[0] or args.len > n[1]) return self.fail(u.allocPrint(A, "{d} is invalid as number of arguments for {s}", .{ args.len, t.s }) catch "wrong number of arguments");
                if (t.b == .dcngettext and args[0].tag == .str and args[1].tag == .str) self.it.messages.push(.{ args[0].s, args[1].s });
                if (t.b == .dcgettext and args[0].tag == .str) self.it.messages.push(.{ args[0].s, "" });
                return self.mk(.{ .tag = .builtin, .i = @intFromEnum(t.b), .list = args, .s = t.s });
            },
            .kw_getline => {
                const lv = try self.parseOptLvalue();
                if ((try self.peek()).t == .lt) {
                    _ = try self.next();
                    const file = try self.parseGetlineFile();
                    return self.mk(.{ .tag = .getline, .op = '<', .a = lv, .b = file });
                }
                return self.mk(.{ .tag = .getline, .op = 0, .a = lv });
            },
            else => return self.fail("unexpected token in expression"),
        }
    }
    fn parseGetlineFile(self: *Parser) !*Node {
        // a primary expression without concatenation
        return self.parsePostfix();
    }
};

// ---------------------------------------------------------------- I/O
const Reader = struct {
    fd: i32,
    buf: []u8 = &.{},
    start: usize = 0,
    end: usize = 0,
    eof: bool = false,
    fp: ?*c.FILE = null,
    /// Give up after so many milliseconds (PROCINFO[name, "READ_TIMEOUT"]).
    timeout: i32 = -1,
    /// The error that ended the last read.
    failed: c_int = 0,
    fn fill(self: *Reader) bool {
        if (self.eof) return false;
        self.failed = 0;
        if (self.start > 0 and self.start == self.end) {
            self.start = 0;
            self.end = 0;
        }
        if (self.end == self.buf.len) {
            if (self.start > 0 and self.start >= self.buf.len / 2) {
                u.move(u8, self.buf[0 .. self.end - self.start], self.buf[self.start..self.end]);
                self.end -= self.start;
                self.start = 0;
            } else {
                const ncap = if (self.buf.len == 0) 65536 else self.buf.len *| 2;
                const nb = A.alloc(u8, ncap) catch return false;
                @memcpy(nb[0 .. self.end - self.start], self.buf[self.start..self.end]);
                if (self.buf.len > 0) A.free(self.buf);
                self.end -= self.start;
                self.start = 0;
                self.buf = nb;
            }
        }
        while (true) {
            if (self.timeout > 0) {
                var pf = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&pf, 1, self.timeout) == 0) {
                    self.failed = @intFromEnum(linux.E.TIMEDOUT);
                    return false;
                }
            }
            const rc = linux.read(self.fd, self.buf.ptr + self.end, self.buf.len - self.end);
            switch (u.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) {
                        self.eof = true;
                        return false;
                    }
                    self.end += rc;
                    return true;
                },
                .INTR => continue,
                else => |e| {
                    self.failed = @intFromEnum(e);
                    self.eof = true;
                    return false;
                },
            }
        }
    }
};
const Out = struct { name: []const u8, fp: *c.FILE, pipe: bool, buf: []u8 = &.{} };
/// musl gives a stream 1 KiB: one write(2) per kilobyte of output.
const file_buf = 16 << 10;
var stdout_buf: [64 << 10]u8 = undefined;

/// A bigger buffer for a new stream; give it back after closing the stream.
fn bigBuffer(fp: *c.FILE) []u8 {
    const b = A.alloc(u8, file_buf) catch return &.{};
    if (c.setvbuf(fp, b.ptr, c._IOFBF, b.len) != 0) {
        A.free(b);
        return &.{};
    }
    return b;
}
const In = struct { name: []const u8, reader: *Reader, pipe: bool };
/// A coprocess or a socket (`|&`): written to and read from.
const Co = struct { name: []const u8, out: ?*c.FILE, in: ?*Reader, pid: c.pid_t = 0 };
const FieldMode = enum { fs, fpat, widths, csv };

// ---------------------------------------------------------------- interpreter
pub const Interp = struct {
    globals: []Cell = &.{},
    gnames: std.StringHashMapUnmanaged(usize) = .empty,
    nglobals: usize = 0,
    funcs: u.Vec(Func) = u.Vec(Func).init(A),
    fnames: std.StringHashMapUnmanaged(usize) = .empty,
    rules: u.Vec(Rule) = u.Vec(Rule).init(A),
    frame: []Cell = &.{},
    rxcache: std.StringHashMapUnmanaged(*Rx) = .empty,
    arena: u.Arena = u.Arena.init(A),
    retired: u.Vec([]const u8) = u.Vec([]const u8).init(A),
    zscratch: []u8 = &.{},
    utf8: bool = false,

    // special variables (native copies)
    nf: usize = 0,
    nr: f64 = 0,
    fnr: f64 = 0,
    fs: []const u8 = " ",
    ofs: []const u8 = " ",
    ors: []const u8 = "\n",
    rs: []const u8 = "\n",
    subsep: []const u8 = "\x1c",
    convfmt: []const u8 = "%.6g",
    ofmt: []const u8 = "%.6g",
    ignorecase: bool = false,
    // -M
    mp: bool = false,
    prec: usize = 53,
    rounding: u8 = 'N',
    // options and what the program brought along
    posix: bool = false,
    sandbox: bool = false,
    nondecimal: bool = false,
    no_assign: bool = false,
    thousands: bool = false,
    ext_loaded: [@typeInfo(E).@"enum".fields.len]bool = @splat(false),
    messages: u.Vec([2][]const u8) = u.Vec([2][]const u8).init(A),
    included: u.Vec([]const u8) = u.Vec([]const u8).init(A),
    has_beginfile: bool = false,
    // -i inplace
    inplace: bool = false,
    in_name: []const u8 = "",
    in_tmp: [:0]const u8 = "",
    in_saved: c_int = -1,
    // record state
    rec: []const u8 = "",
    rec_valid: bool = true,
    rec_fs: []const u8 = " ",
    fpat: []const u8 = "[^[:space:]]+",
    widths: []const u8 = "",
    mode: FieldMode = .fs,
    rec_mode: FieldMode = .fs,
    rec_spec: []const u8 = "",
    fields_owned: bool = false,
    depth: usize = 0,
    fields: u.Vec([]const u8) = u.Vec([]const u8).init(A),
    fields_valid: bool = true,
    retval: Val = .{},
    exit_code: u8 = 0,
    in_end: bool = false,
    // io
    stdout_fp: *c.FILE = undefined,
    stderr_fp: *c.FILE = undefined,
    outs: u.Vec(Out) = u.Vec(Out).init(A),
    ins: u.Vec(In) = u.Vec(In).init(A),
    cos: u.Vec(Co) = u.Vec(Co).init(A),
    main_reader: ?*Reader = null,
    argi: usize = 1,
    used_file: bool = false,
    interactive: bool = false,
    rng_state: [64]u32 = undefined,
    rng_f: usize = 1,
    rng_r: usize = 0,
    seed: f64 = 1,
    prev_seed: f64 = 0,
    rng_init: bool = false,

    fn tmp(self: *Interp) std.mem.Allocator {
        return self.arena.allocator();
    }
    fn fatal(self: *Interp, comptime fmt: []const u8, args: anytype) Err {
        _ = self;
        _ = c.fflush(null);
        say("fatal: " ++ fmt ++ "\n", args);
        return error.Fatal;
    }
    fn globalSlot(self: *Interp, name: []const u8) usize {
        if (self.gnames.get(name)) |i| return i;
        const i = self.nglobals;
        self.nglobals += 1;
        self.gnames.put(A, A.dupe(u8, name) catch @panic("oom"), i) catch @panic("oom");
        return i;
    }
    fn funcIndex(self: *Interp, name: []const u8) usize {
        if (self.fnames.get(name)) |i| return i;
        const i = self.funcs.items.len;
        self.funcs.push(.{ .name = A.dupe(u8, name) catch @panic("oom") });
        self.fnames.put(A, self.funcs.items[i].name, i) catch @panic("oom");
        return i;
    }
    fn retire(self: *Interp, s: []const u8) void {
        if (s.len > 0) self.retired.push(s);
    }
    fn endCycle(self: *Interp) void {
        for (self.retired.items) |s| A.free(s);
        self.retired.items.len = 0;
        _ = self.arena.reset(.retain_capacity);
    }
    fn persist(self: *Interp, v: Val) Val {
        _ = self;
        if (v.s.len == 0) return v;
        var r = v;
        r.s = A.dupe(u8, v.s) catch @panic("oom");
        r.cap = 0;
        return r;
    }
    fn dupeP(self: *Interp, s: []const u8) []const u8 {
        _ = self;
        if (s.len == 0) return "";
        return A.dupe(u8, s) catch @panic("oom");
    }

    // ---- conversions
    fn numStr(self: *Interp, n: f64, fmt: []const u8) []const u8 {
        if (std.math.isNan(n)) return if (std.math.signbit(n)) "-nan" else "+nan";
        if (std.math.isInf(n)) return if (n < 0) "-inf" else "+inf";
        if (n == @trunc(n)) {
            if (@abs(n) < 1e18) {
                const i: i64 = @intFromFloat(n);
                return u.allocPrint(self.tmp(), "{d}", .{i}) catch @panic("oom");
            }
            return self.cformat("%.0f", n);
        }
        if (!std.mem.eql(u8, fmt, "%.6g")) {
            const args = [_]Val{ Val.str(fmt), Val.num(n) };
            if (self.sprintf(&args)) |r| return r else |_| {}
        }
        return self.cformat(fmt, n);
    }
    fn cformat(self: *Interp, fmt: []const u8, n: f64) []const u8 {
        const z = u.zstr(fmt);
        defer A.free(z);
        var buf: [512]u8 = undefined;
        const len = c.snprintf(&buf, buf.len, z.ptr, n);
        if (len < 0) return "";
        const l: usize = @intCast(len);
        if (l < buf.len) return self.tmp().dupe(u8, buf[0..l]) catch @panic("oom");
        const long = self.tmp().alloc(u8, l + 1) catch @panic("oom");
        _ = c.snprintf(long.ptr, long.len, z.ptr, n);
        return long[0..l];
    }
    fn toStr(self: *Interp, v: Val) []const u8 {
        return switch (v.kind) {
            .uninit, .arr => "",
            .str, .strnum, .rx => v.s,
            .num => if (v.s.len > 0) self.bigStr(v, self.convfmt) else self.numStr(v.n, self.convfmt),
        };
    }
    fn toOut(self: *Interp, v: Val) []const u8 {
        return switch (v.kind) {
            .uninit, .arr => "",
            .str, .strnum, .rx => v.s,
            .num => if (v.s.len > 0) self.bigStr(v, self.ofmt) else self.numStr(v.n, self.ofmt),
        };
    }
    fn toNum(self: *Interp, v: Val) f64 {
        return switch (v.kind) {
            .uninit, .arr => 0,
            .num, .strnum => v.n,
            .str, .rx => blk: {
                if (self.nondecimal) if (otherBase(std.mem.trim(u8, v.s, " \t\n"))) |n| break :blk n;
                break :blk strToNum(v.s);
            },
        };
    }
    fn toBool(self: *Interp, v: Val) bool {
        _ = self;
        return switch (v.kind) {
            .uninit, .arr => false,
            .num, .strnum => v.n != 0,
            .str, .rx => v.s.len > 0,
        };
    }
    fn compare(self: *Interp, a: Val, b: Val) i32 {
        const an = a.kind != .str and a.kind != .rx;
        const bn = b.kind != .str and b.kind != .rx;
        if (an and bn) {
            if (self.mp) {
                const p = self.numOf(a);
                const q = self.numOf(b);
                if (p.s.len + q.s.len > 0) return switch (self.bx().order(self.bigOf(p), self.bigOf(q))) {
                    .lt => -1,
                    .eq => 0,
                    .gt => 1,
                };
            }
            const x = a.n;
            const y = b.n;
            if (std.math.isNan(x) or std.math.isNan(y)) {
                if (std.math.isNan(x) and std.math.isNan(y)) return 0;
                return if (std.math.isNan(x)) 1 else -1;
            }
            return if (x < y) -1 else if (x > y) 1 else 0;
        }
        const x = self.toStr(a);
        const y = self.toStr(b);
        if (self.ignorecase) {
            const n = @min(x.len, y.len);
            for (0..n) |i| {
                const p = std.ascii.toLower(x[i]);
                const q = std.ascii.toLower(y[i]);
                if (p != q) return if (p < q) -1 else 1;
            }
            return if (x.len < y.len) -1 else if (x.len > y.len) 1 else 0;
        }
        return switch (std.mem.order(u8, x, y)) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        };
    }

    // ---- numbers of any size (-M)
    // A number that a double holds exactly is kept as one; `s` has the rest (awkbig.zig).
    fn bx(self: *Interp) big.Ctx {
        return .{ .al = self.tmp(), .prec = self.prec, .mode = self.rounding };
    }
    fn native(self: *Interp) bool {
        return self.prec == 53 and self.rounding == 'N';
    }
    fn bigOf(self: *Interp, v: Val) big.Big {
        const x = self.bx();
        switch (v.kind) {
            .uninit, .arr => return x.fromFloat(0),
            .num => return if (v.s.len > 0) x.unpack(v.s) else x.fromFloat(v.n),
            .str, .strnum, .rx => {
                if (self.nondecimal and v.kind == .strnum and v.n != strToNum(v.s)) return x.fromFloat(v.n);
                const text = std.mem.trimStart(u8, v.s[0..numPrefix(v.s).len], " \t\n");
                return x.parse(text);
            },
        }
    }
    fn valOf(self: *Interp, b: big.Big) Val {
        const n = self.bx().toFloat(b);
        if (b.int) {
            if (b.m.bitCountAbs() <= 53 and b.e == 0) return Val.num(n);
        } else if (self.native() and (n == 0 or (@abs(n) > 1e-300 and @abs(n) < 1e300))) return Val.num(n);
        return .{ .kind = .num, .n = n, .s = self.bx().pack(b) };
    }
    /// The number a value stands for.
    fn numOf(self: *Interp, v: Val) Val {
        if (v.kind == .num) return v;
        const n = self.toNum(v);
        if (!self.mp or !std.math.isFinite(n)) return Val.num(n);
        if (v.s.len < 16 and n == @trunc(n)) return Val.num(n);
        return self.valOf(self.bigOf(v));
    }
    fn bigStr(self: *Interp, v: Val, fmt: []const u8) []const u8 {
        const x = self.bx();
        const b = x.unpack(v.s);
        const whole = x.trunc(b);
        if (b.int or x.order(whole, b) == .eq) return x.intText(whole.m);
        const args = [_]Val{ Val.str(fmt), v };
        return self.sprintf(&args) catch "";
    }
    fn bigLiteral(self: *Interp, text: []const u8) []const u8 {
        if (!self.mp) return "";
        const octal = text.len > 1 and text[0] == '0' and std.mem.indexOfAny(u8, text, ".eExX89") == null;
        if (octal) return "";
        return self.dupeP(self.valOf(self.bx().parse(text)).s);
    }
    fn arithV(self: *Interp, op: u8, a: Val, b: Val) Err!Val {
        if (!self.mp) return Val.num(try self.arith(op, self.toNum(a), self.toNum(b)));
        const p = self.numOf(a);
        const q = self.numOf(b);
        if (p.s.len + q.s.len == 0) {
            const lim = 9007199254740992;
            const ints = p.n == @trunc(p.n) and q.n == @trunc(q.n) and @abs(p.n) < lim and @abs(q.n) < lim;
            if (!std.math.isFinite(p.n) or !std.math.isFinite(q.n) or q.n == 0 or (self.native() and !ints)) return Val.num(try self.arith(op, p.n, q.n));
            if (ints) {
                const r = try self.arith(op, p.n, q.n);
                if (@abs(r) < lim and r == @trunc(r)) switch (op) {
                    '+', '-', '*', '%' => return Val.num(r),
                    '/' => if (@rem(p.n, q.n) == 0) return Val.num(r),
                    else => if (q.n > 0) return Val.num(r),
                };
                if (self.native() and op == '/') return Val.num(r);
            }
        }
        const x = self.bx();
        const m = self.bigOf(p);
        const n = self.bigOf(q);
        if (n.m.eqlZero() and (op == '/' or op == '%')) return Val.num(try self.arith(op, p.n, 0));
        return self.valOf(switch (op) {
            '+' => x.add(m, n, false),
            '-' => x.add(m, n, true),
            '*' => x.mul(m, n),
            '/' => x.div(m, n),
            '%' => x.rem(m, n),
            else => blk: {
                const whole = x.order(x.trunc(n), n) == .eq;
                if (m.m.eqlZero() or (!m.m.isPositive() and !whole) or @log2(@abs(p.n)) * @abs(q.n) > 1 << 28) return Val.num(std.math.pow(f64, p.n, q.n));
                break :blk x.pow(m, n);
            },
        });
    }
    /// A function of one number: with a double, or with PREC bits.
    fn elementary(self: *Interp, id: B, arg: Val) Val {
        const v = self.numOf(arg);
        if (self.mp and (!self.native() or v.s.len > 0) and std.math.isFinite(v.n)) {
            const x = self.bx();
            const b = self.bigOf(v);
            const positive = b.m.isPositive() and !b.m.eqlZero();
            switch (id) {
                .sin, .cos => return self.valOf(x.sin(b, id == .cos)),
                .exp => if (@abs(v.n) < 700) return self.valOf(x.exp(b)),
                .log => if (positive) return self.valOf(x.log(b)),
                .sqrt => if (positive) return self.valOf(x.sqrt(b)),
                else => {},
            }
        }
        return Val.num(switch (id) {
            .sin => @sin(v.n),
            .cos => @cos(v.n),
            .exp => @exp(v.n),
            .log => @log(v.n),
            else => @sqrt(v.n),
        });
    }

    // ---- utf-8 helpers
    fn charCount(self: *Interp, s: []const u8) usize {
        if (!self.utf8) return s.len;
        return mem.utf8Chars(s);
    }
    /// byte offset of character index `ci` (0-based); clamps to len.
    fn byteOff(self: *Interp, s: []const u8, ci: usize) usize {
        if (!self.utf8) return @min(ci, s.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] & 0xc0 != 0x80) {
                if (n == ci) return i;
                n += 1;
            }
            i += 1;
        }
        return s.len;
    }

    // ---- regex
    fn compileRx(self: *Interp, src: []const u8, icase: bool) !*Rx {
        var key = u.Vec(u8).init(self.tmp());
        key.push(if (icase) 'i' else 'c');
        key.pushSlice(src);
        if (self.rxcache.get(key.items)) |rx| return rx;
        const rx = try A.create(Rx);
        const text = try translateRegex(src);
        rx.empty = text.len == 0;
        rx.nsub = 0;
        rx.literal = if (!icase and regex.isLiteral(src)) try A.dupe(u8, src) else null;
        if (!rx.empty) {
            const z = u.zstr(text);
            defer A.free(z);
            const flags: c_int = @as(c_int, c.REG_EXTENDED) | (if (icase) @as(c_int, c.REG_ICASE) else 0);
            const rc = c.regcomp(&rx.re, z.ptr, flags);
            if (rc != 0) {
                var msg: [256]u8 = undefined;
                _ = c.regerror(rc, &rx.re, &msg, msg.len);
                say("regular expression /{s}/: {s}\n", .{ src, std.mem.sliceTo(&msg, 0) });
                return error.Syntax;
            }
            rx.nsub = rx.re.re_nsub;
            rx.filter = .{ .pattern = A.dupe(u8, text) catch @panic("oom"), .ere = true, .icase = icase };
        }
        try self.rxcache.put(A, try A.dupe(u8, key.items), rx);
        return rx;
    }
    fn zcopy(self: *Interp, s: []const u8) [*:0]const u8 {
        if (self.zscratch.len < s.len + 1) {
            if (self.zscratch.len > 0) A.free(self.zscratch);
            self.zscratch = A.alloc(u8, @max(s.len + 1, 4096) * 2) catch @panic("oom");
        }
        @memcpy(self.zscratch[0..s.len], s);
        self.zscratch[s.len] = 0;
        return @ptrCast(self.zscratch.ptr);
    }
    /// Search `z` (NUL terminated, total length `len`) from byte `from`. Offsets in `pm` are absolute.
    fn rxFindZ(self: *Interp, rx: *Rx, z: [*:0]const u8, len: usize, from: usize, pm: []c.regmatch_t) bool {
        _ = self;
        if (from > len) return false;
        if (rx.empty) {
            pm[0].rm_so = @intCast(from);
            pm[0].rm_eo = @intCast(from);
            for (pm[1..]) |*m| {
                m.rm_so = -1;
                m.rm_eo = -1;
            }
            return true;
        }
        if (rx.literal) |text| {
            const at = mem.find(z[0..len], from, text) orelse return false;
            pm[0].rm_so = @intCast(at);
            pm[0].rm_eo = @intCast(at + text.len);
            for (pm[1..]) |*m| {
                m.rm_so = -1;
                m.rm_eo = -1;
            }
            return true;
        }
        if (rx.nsub == 0 or pm.len == 1) {
            var start: usize = undefined;
            var end: usize = undefined;
            switch (rx.filter.find(z[0..len], from, &start, &end)) {
                .no => return false,
                .yes => {
                    @memset(pm, .{ .rm_so = -1, .rm_eo = -1 });
                    pm[0] = .{ .rm_so = @intCast(start), .rm_eo = @intCast(end) };
                    return true;
                },
                .unknown => {},
            }
        } else if (from == 0 and rx.filter.run(z[0..len]) == .no) return false;
        const n = @min(pm.len, rx.nsub + 1);
        const flags: c_int = if (from > 0) c.REG_NOTBOL else 0;
        if (c.regexec(&rx.re, z + from, n, pm.ptr, flags) != 0) return false;
        for (pm[0..n]) |*m| {
            if (m.rm_so >= 0) {
                m.rm_so += @intCast(from);
                m.rm_eo += @intCast(from);
            }
        }
        for (pm[n..]) |*m| {
            m.rm_so = -1;
            m.rm_eo = -1;
        }
        return true;
    }
    fn rxMatches(self: *Interp, rx: *Rx, s: []const u8) bool {
        if (rx.empty) return true;
        if (rx.literal) |text| return mem.find(s, 0, text) != null;
        switch (rx.filter.run(s)) {
            .yes => return true,
            .no => return false,
            .unknown => {},
        }
        const z = self.zcopy(s);
        var pm: [1]c.regmatch_t = undefined;
        return self.rxFindZ(rx, z, s.len, 0, &pm);
    }
    fn rxLit(self: *Interp, n: *Node) *Rx {
        if (self.ignorecase) return self.compileRx(n.s, true) catch return n.rx.?;
        return n.rx.?;
    }
    fn rxFromNode(self: *Interp, n: *Node) Err!*Rx {
        if (n.tag == .regex) return self.rxLit(n);
        const v = try self.eval(n);
        return self.compileRx(self.toStr(v), self.ignorecase) catch error.Fatal;
    }

    // ---- fields and records
    fn setRecord(self: *Interp, s: []const u8) void {
        self.retire(self.rec);
        self.rec = s;
        self.rec_valid = true;
        self.fields_valid = false;
        self.rec_fs = self.fs;
        self.rec_mode = self.mode;
        self.rec_spec = switch (self.mode) {
            .fpat => self.fpat,
            .widths => self.widths,
            else => "",
        };
    }
    fn getRecord(self: *Interp) []const u8 {
        if (!self.rec_valid) self.rebuildRecord();
        return self.rec;
    }
    fn rebuildRecord(self: *Interp) void {
        var out = u.Vec(u8).init(A);
        for (self.fields.items, 0..) |f, i| {
            if (i > 0) out.pushSlice(self.ofs);
            out.pushSlice(f);
        }
        self.retire(self.rec);
        self.rec = out.items;
        self.rec_valid = true;
    }
    fn dropFields(self: *Interp) void {
        if (self.fields_owned) for (self.fields.items) |f| self.retire(f);
        self.fields_owned = false;
        self.fields.items.len = 0;
    }
    fn ownFields(self: *Interp) void {
        if (self.fields_owned) return;
        for (self.fields.items) |*f| f.* = self.dupeP(f.*);
        self.fields_owned = true;
    }
    fn ensureSplit(self: *Interp) void {
        if (self.fields_valid) return;
        self.dropFields();
        const rec = self.rec;
        switch (self.rec_mode) {
            .fs => self.splitInto(rec, self.rec_fs, true, &self.fields, null),
            .fpat => self.splitFpat(rec, self.rec_spec, &self.fields, null),
            .widths => self.splitWidths(rec, self.rec_spec, &self.fields),
            .csv => {
                splitCsv(A, rec, &self.fields);
                self.fields_owned = true;
            },
        }
        self.nf = self.fields.items.len;
        self.fields_valid = true;
    }
    /// Split `s` according to field separator `fs`. Pieces are slices of `s`.
    fn splitInto(self: *Interp, s: []const u8, fs: []const u8, is_record: bool, out: *u.Vec([]const u8), seps: ?*u.Vec([]const u8)) void {
        const para = is_record and std.mem.eql(u8, self.rs, "");
        if (s.len == 0) return;
        if (std.mem.eql(u8, fs, " ")) return splitBlanks(s, out);
        if (fs.len == 0) {
            var i: usize = 0;
            while (i < s.len) {
                var l: usize = 1;
                if (self.utf8) {
                    while (i + l < s.len and s[i + l] & 0xc0 == 0x80) l += 1;
                }
                out.push(s[i .. i + l]);
                i += l;
            }
            return;
        }
        if (fs.len == 1 and fs[0] != '\\' or std.mem.eql(u8, fs, "\\")) {
            const sep = fs[0];
            var st: usize = 0;
            if (!para) {
                while (std.mem.indexOfScalarPos(u8, s, st, sep)) |at| {
                    out.push(s[st..at]);
                    if (seps) |sp| sp.push(s[at .. at + 1]);
                    st = at + 1;
                }
                out.push(s[st..]);
                return;
            }
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                if (s[i] == sep or (para and s[i] == '\n')) {
                    out.push(s[st..i]);
                    if (seps) |sp| sp.push(s[i .. i + 1]);
                    st = i + 1;
                }
            }
            out.push(s[st..]);
            return;
        }
        // regular expression separator
        var pat: []const u8 = fs;
        if (para) pat = u.allocPrint(self.tmp(), "({s})|\n", .{fs}) catch @panic("oom");
        const rx = self.compileRx(pat, self.ignorecase) catch {
            out.push(s);
            return;
        };
        const z = self.zcopy(s);
        var pm: [1]c.regmatch_t = undefined;
        var st: usize = 0;
        var pos: usize = 0;
        while (pos <= s.len and self.rxFindZ(rx, z, s.len, pos, &pm)) {
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (me == ms) {
                // empty match never separates
                pos = ms + 1;
                continue;
            }
            out.push(s[st..ms]);
            if (seps) |sp| sp.push(s[ms..me]);
            st = me;
            pos = me;
        }
        out.push(s[st..]);
    }
    /// FIELDWIDTHS: "width", "skip:width" and at the end "*" for the rest.
    fn splitWidths(self: *Interp, s: []const u8, spec: []const u8, out: *u.Vec([]const u8)) void {
        var pos: usize = 0;
        var it = std.mem.tokenizeAny(u8, spec, " \t\n");
        while (it.next()) |w| {
            var width = w;
            if (std.mem.indexOfScalar(u8, w, ':')) |at| {
                pos += self.byteOff(s[pos..], std.fmt.parseInt(usize, w[0..at], 10) catch 0);
                width = w[at + 1 ..];
            }
            if (pos >= s.len) return;
            const n = if (std.mem.eql(u8, width, "*")) s.len - pos else self.byteOff(s[pos..], std.fmt.parseInt(usize, width, 10) catch 0);
            out.push(s[pos .. pos + n]);
            pos += n;
        }
    }
    /// --csv: fields may be in double quotes, and "" is a quote in there.  The pieces are new strings.
    fn splitCsv(al: std.mem.Allocator, s: []const u8, out: *u.Vec([]const u8)) void {
        if (s.len == 0) return;
        var i: usize = 0;
        while (true) {
            var f = u.Vec(u8).init(al);
            if (i < s.len and s[i] == '"') {
                i += 1;
                while (i < s.len) : (i += 1) {
                    if (s[i] == '"') {
                        if (i + 1 < s.len and s[i + 1] == '"') i += 1 else {
                            i += 1;
                            break;
                        }
                    }
                    f.push(s[i]);
                }
            }
            while (i < s.len and s[i] != ',') : (i += 1) f.push(s[i]);
            out.push(if (f.items.len == 0) "" else al.dupe(u8, f.items) catch @panic("oom"));
            if (i >= s.len) return;
            i += 1;
        }
    }
    fn setMode(self: *Interp, m: FieldMode) void {
        if (self.mode == .csv or self.mode == m) return;
        self.mode = m;
        const name: []const u8 = switch (m) {
            .fpat => "FPAT",
            .widths => "FIELDWIDTHS",
            else => "FS",
        };
        if (self.procinfo()) |pi| self.elemPtr(pi, "FS").* = self.persist(Val.str(name));
    }
    fn procinfo(self: *Interp) ?*Array {
        if (self.globals.len <= SLOT_PROCINFO) return null;
        return switch (self.globals[SLOT_PROCINFO]) {
            .arr => |a| a,
            else => null,
        };
    }
    /// PROCINFO[name, key], or PROCINFO[key] for every file.
    fn procOption(self: *Interp, name: []const u8, key: []const u8) ?Val {
        const pi = self.procinfo() orelse return null;
        const k = u.allocPrint(self.tmp(), "{s}{s}{s}", .{ name, self.subsep, key }) catch return null;
        return pi.map.get(k) orelse pi.map.get(key);
    }
    fn setErrno(self: *Interp, code: c_int) void {
        const text: []const u8 = if (code == 0) "" else std.mem.sliceTo(c.strerror(code), 0);
        const old = self.globals[SLOT_ERRNO];
        if (old == .val) {
            if (std.mem.eql(u8, old.val.s, text)) return;
            self.retire(old.val.s);
        }
        self.globals[SLOT_ERRNO] = .{ .val = self.persist(Val.str(text)) };
        if (self.procinfo()) |pi| self.elemPtr(pi, "errno").* = Val.num(@floatFromInt(code));
    }
    /// gawk FPAT splitting: fields are the matches; the text between them is the separator.
    fn splitFpat(self: *Interp, s: []const u8, pat: []const u8, out: *u.Vec([]const u8), seps: ?*u.Vec([]const u8)) void {
        if (s.len == 0) return;
        const rx = self.compileRx(pat, self.ignorecase) catch return;
        const z = self.zcopy(s);
        var pm: [1]c.regmatch_t = undefined;
        var pos: usize = 0;
        var last_end: usize = 0;
        while (pos <= s.len and self.rxFindZ(rx, z, s.len, pos, &pm)) {
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (seps) |sp| sp.push(s[last_end..ms]);
            out.push(s[ms..me]);
            last_end = me;
            pos = me + 1;
        }
        if (seps) |sp| sp.push(s[@min(last_end, s.len)..]);
    }
    /// A field or another piece of input: a number if it looks like one.
    fn userInput(self: *Interp, s: []const u8) Val {
        const v = mkStrnum(s);
        if (!self.nondecimal) return v;
        const n = otherBase(std.mem.trim(u8, s, " \t\n")) orelse return v;
        return .{ .kind = .strnum, .n = n, .s = s };
    }
    fn getField(self: *Interp, i: i64) Err!Val {
        if (i < 0) return self.fatal("attempt to access field {d}", .{i});
        if (i == 0) return self.userInput(self.getRecord());
        self.ensureSplit();
        const idx: usize = @intCast(i);
        if (idx > self.nf) return Val.str("");
        return self.userInput(self.fields.items[idx - 1]);
    }
    fn setField(self: *Interp, i: i64, s: []const u8) Err!void {
        if (i < 0) return self.fatal("attempt to access field {d}", .{i});
        if (i == 0) {
            self.setRecord(self.dupeP(s));
            return;
        }
        self.ensureSplit();
        self.ownFields();
        const idx: usize = @intCast(i);
        while (self.fields.items.len < idx) self.fields.push("");
        self.nf = self.fields.items.len;
        self.retire(self.fields.items[idx - 1]);
        self.fields.items[idx - 1] = self.dupeP(s);
        self.rec_valid = false;
    }
    fn setNF(self: *Interp, n: i64) Err!void {
        if (n < 0) return self.fatal("NF set to negative value", .{});
        self.ensureSplit();
        self.ownFields();
        const want: usize = @intCast(n);
        while (self.fields.items.len < want) self.fields.push("");
        if (want < self.fields.items.len) {
            for (self.fields.items[want..]) |f| self.retire(f);
            self.fields.items.len = want;
        }
        self.nf = want;
        self.rec_valid = false;
    }

    // ---- variables
    fn syncSpecial(self: *Interp, slot: usize, v: Val) void {
        const s = self.dupeP(self.toStr(v));
        switch (slot) {
            SLOT_FS => {
                self.fs = s;
                self.setMode(.fs);
            },
            SLOT_FPAT => {
                self.fpat = s;
                self.setMode(.fpat);
            },
            SLOT_OFS => self.ofs = s,
            SLOT_ORS => self.ors = s,
            SLOT_RS => self.rs = s,
            SLOT_SUBSEP => self.subsep = s,
            SLOT_CONVFMT => self.convfmt = s,
            SLOT_OFMT => self.ofmt = s,
            SLOT_IGNORECASE => self.ignorecase = self.toBool(v),
            SLOT_FIELDWIDTHS => {
                self.widths = s;
                self.setMode(.widths);
            },
            SLOT_PREC => {
                const names = [_]struct { []const u8, usize }{ .{ "half", 11 }, .{ "single", 24 }, .{ "double", 53 }, .{ "quad", 113 }, .{ "oct", 237 } };
                for (names) |e| {
                    if (std.ascii.eqlIgnoreCase(s, e[0])) self.prec = e[1];
                }
                const n = self.toNum(v);
                if (n >= 2 and n < 1e7) self.prec = @intFromFloat(n);
            },
            SLOT_ROUNDMODE => if (s.len > 0) {
                self.rounding = std.ascii.toUpper(s[0]);
            },
            else => {},
        }
    }
    fn loadG(self: *Interp, i: usize) Err!Val {
        switch (i) {
            SLOT_NF => {
                self.ensureSplit();
                return Val.num(@floatFromInt(self.nf));
            },
            SLOT_NR => return Val.num(self.nr),
            SLOT_FNR => return Val.num(self.fnr),
            else => {},
        }
        return switch (self.globals[i]) {
            .unset => .{},
            .val => |v| v,
            .arr => self.fatal("attempt to use array `{s}' in a scalar context", .{self.nameOf(i)}),
        };
    }
    fn nameOf(self: *Interp, slot: usize) []const u8 {
        var it = self.gnames.iterator();
        while (it.next()) |e| if (e.value_ptr.* == slot) return e.key_ptr.*;
        return "?";
    }
    fn storeG(self: *Interp, i: usize, v: Val) Err!void {
        switch (i) {
            SLOT_NF => return self.setNF(@intFromFloat(self.toNum(v))),
            SLOT_NR => {
                self.nr = self.toNum(v);
                return;
            },
            SLOT_FNR => {
                self.fnr = self.toNum(v);
                return;
            },
            else => {},
        }
        switch (self.globals[i]) {
            .arr => return self.fatal("attempt to use array `{s}' in a scalar context", .{self.nameOf(i)}),
            .val => |old| self.retire(old.s),
            .unset => {},
        }
        const pv = self.persist(v);
        self.globals[i] = .{ .val = pv };
        if (i <= SLOT_LAST_SYNCED) self.syncSpecial(i, pv);
    }
    fn cellOf(self: *Interp, n: *Node) *Cell {
        return switch (n.tag) {
            .gvar => &self.globals[n.i],
            .lvar => &self.frame[n.i],
            else => unreachable,
        };
    }
    fn newArray() *Array {
        const a = A.create(Array) catch @panic("oom");
        a.* = .{};
        return a;
    }
    /// The variable SYMTAB[key] stands for.
    fn symCell(self: *Interp, n: *Node) Err!usize {
        const key = try self.subKey(n.list);
        return self.gnames.get(key) orelse self.fatal("cannot assign to arbitrary elements of SYMTAB", .{});
    }
    /// The array `n` names; it is made if there is none yet.
    fn arrayOf(self: *Interp, n: *Node) Err!*Array {
        if (n.tag == .group) return self.arrayOf(n.a.?);
        if (n.tag == .index) {
            const parent = try self.arrayOf(n.a.?);
            const e = self.elemPtr(parent, try self.subKey(n.list));
            if (e.kind == .arr) return e.sub();
            if (e.kind != .uninit) return self.fatal("attempt to use scalar `{s}[...]' as an array", .{n.s});
            const a = newArray();
            e.* = Val.array(a);
            return a;
        }
        const cell = switch (n.tag) {
            .gvar, .lvar => self.cellOf(n),
            .symelem => &self.globals[try self.symCell(n)],
            else => return self.fatal("attempt to use a scalar value as array", .{}),
        };
        switch (cell.*) {
            .arr => |a| return a,
            .unset => {
                const a = newArray();
                cell.* = .{ .arr = a };
                return a;
            },
            .val => return self.fatal("attempt to use scalar `{s}' as an array", .{n.s}),
        }
    }
    /// The array `n` names, if it is one already.
    fn arrayIf(self: *Interp, n: *Node) Err!?*Array {
        switch (n.tag) {
            .group => return self.arrayIf(n.a.?),
            .gvar, .lvar => return switch (self.cellOf(n).*) {
                .arr => |a| a,
                else => null,
            },
            .symelem => return switch (self.globals[try self.symCell(n)]) {
                .arr => |a| a,
                else => null,
            },
            .index => {
                const parent = try self.arrayOf(n.a.?);
                const e = parent.map.get(try self.subKey(n.list)) orelse return null;
                return if (e.kind == .arr) e.sub() else null;
            },
            else => return null,
        }
    }
    fn subKey(self: *Interp, subs: []*Node) Err![]const u8 {
        if (subs.len == 1) return self.toStr(try self.eval(subs[0]));
        var out = u.Vec(u8).init(self.tmp());
        for (subs, 0..) |s, i| {
            if (i > 0) out.pushSlice(self.subsep);
            out.pushSlice(self.toStr(try self.eval(s)));
        }
        return out.items;
    }
    fn elemPtr(self: *Interp, arr: *Array, key: []const u8) *Val {
        _ = self;
        const gop = arr.map.getOrPut(A, key) catch @panic("oom");
        if (!gop.found_existing) {
            gop.key_ptr.* = A.dupe(u8, key) catch @panic("oom");
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    const LRef = union(enum) { g: usize, l: usize, fld: i64, elem: struct { arr: *Array, key: []const u8 } };
    fn lref(self: *Interp, n: *Node) Err!LRef {
        return switch (n.tag) {
            .gvar => .{ .g = n.i },
            .lvar => .{ .l = n.i },
            .field => blk: {
                const idx = self.toNum(try self.eval(n.a.?));
                break :blk .{ .fld = @intFromFloat(idx) };
            },
            .index => blk: {
                const arr = try self.arrayOf(n.a.?);
                const key = try self.subKey(n.list);
                break :blk .{ .elem = .{ .arr = arr, .key = key } };
            },
            .group => try self.lref(n.a.?),
            .symelem => .{ .g = try self.symCell(n) },
            else => self.fatal("invalid lvalue", .{}),
        };
    }
    fn lload(self: *Interp, r: LRef) Err!Val {
        return switch (r) {
            .g => |i| try self.loadG(i),
            .l => |i| switch (self.frame[i]) {
                .unset => Val{},
                .val => |v| v,
                .arr => self.fatal("attempt to use array in a scalar context", .{}),
            },
            .fld => |i| try self.getField(i),
            .elem => |e| self.scalar(self.elemPtr(e.arr, e.key).*),
        };
    }
    fn scalar(self: *Interp, v: Val) Err!Val {
        if (v.kind == .arr) return self.fatal("attempt to use an array in a scalar context", .{});
        return v;
    }
    fn lstore(self: *Interp, r: LRef, v: Val) Err!void {
        switch (r) {
            .g => |i| try self.storeG(i, v),
            .l => |i| {
                if (self.frame[i] == .arr) return self.fatal("attempt to use array in a scalar context", .{});
                self.frame[i] = .{ .val = if (v.s.len == 0) v else Val{ .kind = v.kind, .n = v.n, .s = if (v.s.len > 0) self.tmp().dupe(u8, v.s) catch @panic("oom") else "" } };
            },
            .fld => |i| try self.setField(i, self.toStr(v)),
            .elem => |e| {
                const p = self.elemPtr(e.arr, e.key);
                if (p.kind == .arr) return self.fatal("attempt to use an array in a scalar context", .{});
                self.retire(p.s);
                p.* = self.persist(v);
            },
        }
    }

    fn setNum(self: *Interp, p: *Val, v: Val) void {
        self.retire(p.s);
        p.* = self.persist(v);
    }

    // ---- evaluation
    fn evalBool(self: *Interp, n: *Node) Err!bool {
        if (n.tag == .regex) return self.rxMatches(self.rxLit(n), self.getRecord());
        return self.toBool(try self.eval(n));
    }
    fn eval(self: *Interp, n: *Node) Err!Val {
        switch (n.tag) {
            .num => return .{ .kind = .num, .n = n.n, .s = n.s },
            .str => return Val.str(n.s),
            .trx => return .{ .kind = .rx, .s = n.s },
            .symelem => return self.loadG(self.gnames.get(try self.subKey(n.list)) orelse return .{}),
            .icall => return self.callIndirect(n),
            .ext => return self.extension(n),
            .regex => return Val.num(if (self.rxMatches(self.rxLit(n), self.getRecord())) 1 else 0),
            .group => return self.eval(n.a.?),
            .gvar => return self.loadG(n.i),
            .lvar => return switch (self.frame[n.i]) {
                .unset => Val{},
                .val => |v| v,
                .arr => self.fatal("attempt to use array `{s}' in a scalar context", .{n.s}),
            },
            .field => {
                const v = try self.eval(n.a.?);
                return self.getField(@intFromFloat(self.toNum(v)));
            },
            .index => {
                const arr = try self.arrayOf(n.a.?);
                const key = try self.subKey(n.list);
                const v = self.elemPtr(arr, key).*;
                return if (v.kind == .arr) self.scalar(v) else v;
            },
            .assign => {
                if (n.op == 0 and n.a.?.tag == .gvar and n.a.?.i > SLOT_LAST_SYNCED) {
                    const rhs = n.b.?;
                    if (rhs.tag == .concat and rhs.a.?.tag == .gvar and rhs.a.?.i == n.a.?.i) return self.appendVar(n.a.?.i, rhs.b.?);
                }
                const r = try self.lref(n.a.?);
                var v: Val = undefined;
                if (n.op == 0) {
                    v = try self.eval(n.b.?);
                    if (v.kind == .uninit) v = .{};
                } else {
                    const rhs = try self.eval(n.b.?);
                    if (r == .elem) {
                        const p = self.elemPtr(r.elem.arr, r.elem.key);
                        v = try self.arithV(n.op, try self.scalar(p.*), rhs);
                        self.setNum(p, v);
                        return v;
                    }
                    v = try self.arithV(n.op, try self.lload(r), rhs);
                }
                try self.lstore(r, v);
                return v;
            },
            .cond => return if (try self.evalBool(n.a.?)) self.eval(n.b.?) else self.eval(n.c.?),
            .lor => return Val.num(if (try self.evalBool(n.a.?) or try self.evalBool(n.b.?)) 1 else 0),
            .land => return Val.num(if (try self.evalBool(n.a.?) and try self.evalBool(n.b.?)) 1 else 0),
            .in_ => {
                const arr = try self.arrayOf(n.a.?);
                const key = try self.subKey(n.list);
                return Val.num(if (arr.map.contains(key)) 1 else 0);
            },
            .match, .nmatch => {
                const s = self.toStr(try self.eval(n.a.?));
                const rx = try self.rxFromNode(n.b.?);
                const m = self.rxMatches(rx, s);
                return Val.num(if (m == (n.tag == .match)) 1 else 0);
            },
            .cmp => {
                const a = try self.eval(n.a.?);
                const b = try self.eval(n.b.?);
                const r = self.compare(a, b);
                const t = switch (n.op) {
                    '<' => r < 0,
                    'l' => r <= 0,
                    '>' => r > 0,
                    'g' => r >= 0,
                    '=' => r == 0,
                    else => r != 0,
                };
                return Val.num(if (t) 1 else 0);
            },
            .concat => {
                const a = self.toStr(try self.eval(n.a.?));
                const b = self.toStr(try self.eval(n.b.?));
                const buf = self.tmp().alloc(u8, a.len + b.len) catch @panic("oom");
                @memcpy(buf[0..a.len], a);
                @memcpy(buf[a.len..], b);
                return Val.str(buf);
            },
            .arith => {
                const a = try self.eval(n.a.?);
                const b = try self.eval(n.b.?);
                return self.arithV(n.op, a, b);
            },
            .neg => {
                const v = self.numOf(try self.eval(n.a.?));
                if (v.s.len > 0) return self.valOf(self.bx().neg(self.bigOf(v)));
                return Val.num(-v.n);
            },
            .pos => return self.numOf(try self.eval(n.a.?)),
            .not => return Val.num(if (try self.evalBool(n.a.?)) 0 else 1),
            .preinc, .predec, .postinc, .postdec => {
                const r = try self.lref(n.a.?);
                const delta: f64 = if (n.tag == .preinc or n.tag == .postinc) 1 else -1;
                if (self.mp) {
                    const before = self.numOf(try self.lload(r));
                    const after = try self.arithV('+', before, Val.num(delta));
                    try self.lstore(r, after);
                    return if (n.tag == .preinc or n.tag == .predec) after else before;
                }
                var old: f64 = undefined;
                if (r == .elem) {
                    const p = self.elemPtr(r.elem.arr, r.elem.key);
                    old = self.toNum(try self.scalar(p.*));
                    self.setNum(p, Val.num(old + delta));
                } else {
                    old = self.toNum(try self.lload(r));
                    try self.lstore(r, Val.num(old + delta));
                }
                return Val.num(if (n.tag == .preinc or n.tag == .predec) old + delta else old);
            },
            .builtin => return self.builtin(n),
            .call => return self.callUser(n),
            .getline => return self.getline(n),
            else => unreachable,
        }
    }
    /// `x = x expr` appends in place with amortised growth.
    fn appendVar(self: *Interp, slot: usize, rhs: *Node) Err!Val {
        const add = self.toStr(try self.eval(rhs));
        const cell = &self.globals[slot];
        var cur: Val = switch (cell.*) {
            .val => |v| v,
            .unset => Val{},
            .arr => return self.fatal("attempt to use array `{s}' in a scalar context", .{self.nameOf(slot)}),
        };
        if (cur.kind == .num or cur.kind == .uninit) {
            cur = self.persist(Val.str(self.dupeP(self.toStr(cur))));
        } else if (cur.kind != .str) cur.kind = .str;
        const need = cur.s.len + add.len;
        if (cur.cap >= need and cur.cap > 0) {
            const buf: [*]u8 = @constCast(cur.s.ptr);
            @memcpy(buf[cur.s.len..need], add);
            cur.s = buf[0..need];
        } else {
            const ncap = @max(need * 2, 32);
            const nb = A.alloc(u8, ncap) catch @panic("oom");
            @memcpy(nb[0..cur.s.len], cur.s);
            @memcpy(nb[cur.s.len..need], add);
            self.retire(cur.s);
            cur.s = nb[0..need];
            cur.cap = ncap;
        }
        cur.n = 0;
        cell.* = .{ .val = cur };
        return cur;
    }
    fn arith(self: *Interp, op: u8, a: f64, b: f64) Err!f64 {
        return switch (op) {
            '+' => a + b,
            '-' => a - b,
            '*' => a * b,
            '/' => if (b == 0) self.fatal("division by zero attempted", .{}) else a / b,
            '%' => if (b == 0) self.fatal("division by zero attempted in `%'", .{}) else @rem(a, b),
            '^' => std.math.pow(f64, a, b),
            else => unreachable,
        };
    }

    // ---- user functions
    fn callUser(self: *Interp, n: *Node) Err!Val {
        return self.callFn(n.i, n.list);
    }
    /// @name(args)
    fn callIndirect(self: *Interp, n: *Node) Err!Val {
        const raw = self.toStr(try self.eval(n.a.?));
        const name = if (std.mem.startsWith(u8, raw, "awk::")) raw[5..] else raw;
        if (self.fnames.get(name)) |i| if (self.funcs.items[i].defined) return self.callFn(i, n.list);
        if (std.meta.stringToEnum(B, name)) |b| {
            const k = arity(b);
            if (n.list.len < k[0] or n.list.len > k[1]) return self.fatal("function `{s}' called with wrong number of arguments", .{name});
            var node = Node{ .tag = .builtin, .i = @intFromEnum(b), .list = n.list, .s = name };
            return self.builtin(&node);
        }
        return self.fatal("function called indirectly through `{s}' does not exist", .{n.a.?.s});
    }
    fn callFn(self: *Interp, index: usize, args: []*Node) Err!Val {
        const f = &self.funcs.items[index];
        if (!f.defined) return self.fatal("function `{s}' not defined", .{f.name});
        if (args.len > f.nparams) return self.fatal("function `{s}' called with more arguments than declared", .{f.name});
        const locals = self.tmp().alloc(Cell, f.nparams) catch @panic("oom");
        for (locals) |*l| l.* = .unset;
        // an argument without a value may become an array in the function
        const Untyped = union(enum) { none, cell: *Cell, elem: struct { arr: *Array, key: []const u8 } };
        var writeback: [32]Untyped = @splat(.none);
        for (args, 0..) |arg, i| {
            if (arg.tag == .gvar or arg.tag == .lvar) {
                if (arg.tag == .gvar and arg.i <= SLOT_NF + 2) {
                    locals[i] = .{ .val = try self.eval(arg) };
                    continue;
                }
                const cell = self.cellOf(arg);
                switch (cell.*) {
                    .arr => |a| locals[i] = .{ .arr = a },
                    .unset => if (i < writeback.len) {
                        writeback[i] = .{ .cell = cell };
                    },
                    .val => |v| locals[i] = .{ .val = v },
                }
            } else if (arg.tag == .index) {
                const arr = try self.arrayOf(arg.a.?);
                const key = try self.subKey(arg.list);
                const v = self.elemPtr(arr, key).*;
                if (v.kind == .arr) locals[i] = .{ .arr = v.sub() } else if (v.kind != .uninit) locals[i] = .{ .val = v } else if (i < writeback.len) writeback[i] = .{ .elem = .{ .arr = arr, .key = key } };
            } else if (arg.tag == .symelem) {
                locals[i] = self.globals[try self.symCell(arg)];
            } else locals[i] = .{ .val = try self.eval(arg) };
        }
        const rv = try self.invoke(index, locals);
        for (0..@min(args.len, writeback.len)) |i| {
            if (locals[i] != .arr) continue;
            switch (writeback[i]) {
                .none => {},
                .cell => |cell| if (cell.* == .unset) {
                    cell.* = locals[i];
                },
                .elem => |e| {
                    const p = self.elemPtr(e.arr, e.key);
                    if (p.kind == .uninit) p.* = Val.array(locals[i].arr);
                },
            }
        }
        for (locals[args.len..]) |l| if (l == .arr) {
            self.clearArray(l.arr);
            l.arr.map.deinit(A);
            A.destroy(l.arr);
        };
        return rv;
    }
    fn invoke(self: *Interp, index: usize, locals: []Cell) Err!Val {
        const f = &self.funcs.items[index];
        const saved = self.frame;
        self.frame = locals;
        self.retval = .{};
        self.depth += 1;
        f.count +%= 1;
        const flow = self.exec(f.body.?);
        self.depth -= 1;
        self.frame = saved;
        _ = try flow;
        const rv = self.retval;
        self.retval = .{};
        return rv;
    }
    fn copyArray(self: *Interp, from: *Array) *Array {
        const to = newArray();
        for (from.map.keys(), from.map.values()) |k, v| self.elemPtr(to, k).* = if (v.kind == .arr) Val.array(self.copyArray(v.sub())) else self.persist(v);
        return to;
    }

    // ---- order of arrays
    const Pair = struct { key: []const u8, val: Val };
    const Order = struct { by: enum { none, ind_str, ind_num, val_type, val_str, val_num, func } = .none, desc: bool = false, func: usize = 0 };
    fn orderNamed(self: *Interp, name: []const u8) Err!Order {
        if (name.len == 0 or std.mem.eql(u8, name, "@unsorted")) return .{};
        if (name[0] == '@') {
            const table = [_][]const u8{ "@ind_str_", "@ind_num_", "@val_type_", "@val_str_", "@val_num_" };
            for (table, 1..) |t, i| if (std.mem.startsWith(u8, name, t)) {
                const dir = name[t.len..];
                if (std.mem.eql(u8, dir, "asc") or std.mem.eql(u8, dir, "desc")) return .{ .by = @enumFromInt(i), .desc = dir[0] == 'd' };
            };
            return self.fatal("`{s}' is invalid as a function name", .{name});
        }
        if (self.fnames.get(name)) |i| if (self.funcs.items[i].defined) return .{ .by = .func, .func = i };
        return self.fatal("sort comparison function `{s}' is not defined", .{name});
    }
    fn typeRank(v: Val) u8 {
        return switch (v.kind) {
            .uninit, .num, .strnum => 0,
            .str, .rx => 1,
            .arr => 2,
        };
    }
    fn comparePairs(self: *Interp, o: Order, a: Pair, b: Pair) Err!i32 {
        const ix = struct {
            fn cmp(p: []const u8, q: []const u8) i32 {
                return switch (std.mem.order(u8, p, q)) {
                    .lt => -1,
                    .eq => 0,
                    .gt => 1,
                };
            }
        }.cmp;
        var r: i32 = 0;
        const ra = typeRank(a.val);
        const rb = typeRank(b.val);
        switch (o.by) {
            .none => return 0,
            .ind_str => r = ix(a.key, b.key),
            .ind_num => r = self.compare(Val.num(strToNum(a.key)), Val.num(strToNum(b.key))),
            .val_type => r = if (ra != rb) (if (ra < rb) -1 else 1) else if (ra < 2) self.compare(a.val, b.val) else 0,
            .val_str => r = if (ra == 2 or rb == 2) @as(i32, ra / 2) - rb / 2 else self.compare(Val.str(self.toStr(a.val)), Val.str(self.toStr(b.val))),
            .val_num => r = if (ra == 2 or rb == 2) @as(i32, ra / 2) - rb / 2 else self.compare(self.numOf(a.val), self.numOf(b.val)),
            .func => {
                const f = &self.funcs.items[o.func];
                const locals = self.tmp().alloc(Cell, f.nparams) catch @panic("oom");
                for (locals, 0..) |*l, i| l.* = switch (i) {
                    0 => .{ .val = mkStrnum(a.key) },
                    1 => if (a.val.kind == .arr) .{ .arr = a.val.sub() } else .{ .val = a.val },
                    2 => .{ .val = mkStrnum(b.key) },
                    3 => if (b.val.kind == .arr) .{ .arr = b.val.sub() } else .{ .val = b.val },
                    else => .unset,
                };
                const n = self.toNum(try self.invoke(o.func, locals));
                return if (n < 0) -1 else if (n > 0) 1 else 0;
            },
        }
        if (r == 0) r = ix(a.key, b.key);
        return if (o.desc) -r else r;
    }
    /// A merge sort: a comparison function of the program may contradict itself or fail.
    fn sortPairs(self: *Interp, o: Order, items: []Pair) Err!void {
        if (items.len < 2 or o.by == .none) return;
        const half = items.len / 2;
        try self.sortPairs(o, items[0..half]);
        try self.sortPairs(o, items[half..]);
        const left = A.dupe(Pair, items[0..half]) catch @panic("oom");
        defer A.free(left);
        var i: usize = 0;
        var j = half;
        for (items) |*slot| {
            if (i < half and (j >= items.len or try self.comparePairs(o, left[i], items[j]) <= 0)) {
                slot.* = left[i];
                i += 1;
            } else {
                slot.* = items[j];
                j += 1;
            }
        }
    }

    // ---- statements
    fn exec(self: *Interp, n: *Node) Err!Flow {
        n.count +%= 1;
        const f = try self.execInner(n);
        if (self.depth == 0) switch (n.tag) {
            .s_expr, .s_print, .s_printf, .s_delete => self.endCycle(),
            else => {},
        };
        return f;
    }
    fn execInner(self: *Interp, n: *Node) Err!Flow {
        switch (n.tag) {
            .s_block => {
                for (n.list) |s| {
                    const f = try self.exec(s);
                    if (f != .normal) return f;
                }
                return .normal;
            },
            .s_expr => {
                _ = try self.eval(n.a.?);
                return .normal;
            },
            .s_if => {
                if (try self.evalBool(n.a.?)) return self.exec(n.b.?);
                if (n.c) |e| return self.exec(e);
                return .normal;
            },
            .s_while => {
                while (try self.evalBool(n.a.?)) {
                    const f = try self.exec(n.b.?);
                    if (f == .brk) break;
                    if (f == .ret) return f;
                }
                return .normal;
            },
            .s_do => {
                while (true) {
                    const f = try self.exec(n.a.?);
                    if (f == .brk) break;
                    if (f == .ret) return f;
                    if (!try self.evalBool(n.b.?)) break;
                }
                return .normal;
            },
            .s_for => {
                if (n.a) |i| _ = try self.exec(i);
                while (true) {
                    if (n.b) |cnd| if (!try self.evalBool(cnd)) break;
                    const f = try self.exec(n.d.?);
                    if (f == .brk) break;
                    if (f == .ret) return f;
                    if (n.c) |inc| _ = try self.exec(inc);
                }
                return .normal;
            },
            .s_forin => {
                const arr = try self.arrayOf(n.b.?);
                const keys = A.alloc([]const u8, arr.map.count()) catch @panic("oom");
                for (arr.map.keys(), 0..) |k, i| keys[i] = A.dupe(u8, k) catch @panic("oom");
                if (self.procinfo()) |pi| if (pi.map.get("sorted_in")) |how| {
                    const o = try self.orderNamed(self.toStr(how));
                    const pairs = A.alloc(Pair, keys.len) catch @panic("oom");
                    defer A.free(pairs);
                    for (pairs, keys) |*p, k| p.* = .{ .key = k, .val = arr.map.get(k).? };
                    try self.sortPairs(o, pairs);
                    for (pairs, keys) |p, *k| k.* = p.key;
                };
                defer {
                    for (keys) |k| A.free(k);
                    A.free(keys);
                }
                for (keys) |k| {
                    if (!arr.map.contains(k)) continue;
                    const r = try self.lref(n.a.?);
                    try self.lstore(r, Val.str(k));
                    const f = try self.exec(n.c.?);
                    if (f == .brk) break;
                    if (f == .ret) return f;
                }
                return .normal;
            },
            .s_switch => {
                const v = try self.eval(n.a.?);
                var from: ?usize = null;
                for (n.list, 0..) |k, i| {
                    const label = k.a orelse continue;
                    const hit = if (label.tag == .regex) self.rxMatches(self.rxLit(label), self.toStr(v)) else blk: {
                        const w = try self.eval(label);
                        if (w.kind == .rx) break :blk self.rxMatches(self.compileRx(w.s, self.ignorecase) catch return error.Fatal, self.toStr(v));
                        // a number never matches a string constant, nor a string a number
                        if ((v.kind == .str) != (w.kind == .str) and v.kind != .strnum) break :blk false;
                        break :blk self.compare(v, w) == 0;
                    };
                    if (hit) {
                        from = i;
                        break;
                    }
                }
                if (from == null) for (n.list, 0..) |k, i| {
                    if (k.a == null) from = i;
                };
                for (n.list[from orelse return .normal ..]) |k| for (k.list) |st| {
                    const f = try self.exec(st);
                    if (f == .brk) return .normal;
                    if (f != .normal) return f;
                };
                return .normal;
            },
            .s_print => {
                try self.doPrint(n);
                return .normal;
            },
            .s_printf => {
                try self.doPrintf(n);
                return .normal;
            },
            .s_next => return error.Next,
            .s_nextfile => return error.NextFile,
            .s_exit => {
                if (n.a) |e| self.exit_code = @intCast(@as(i64, @intFromFloat(self.toNum(try self.eval(e)))) & 0xff);
                return error.Exit;
            },
            .s_return => {
                self.retval = if (n.a) |e| try self.eval(e) else .{};
                return .ret;
            },
            .s_break => return .brk,
            .s_continue => return .cont,
            .s_delete => {
                const arr = try self.arrayOf(n.a.?);
                if (n.op == 1) self.clearArray(arr) else {
                    const key = try self.subKey(n.list);
                    if (arr.map.fetchOrderedRemove(key)) |kv| {
                        self.retire(kv.key);
                        self.dropVal(kv.value);
                    }
                }
                return .normal;
            },
            else => unreachable,
        }
    }

    // ---- output
    fn outFor(self: *Interp, kind: u8, name: []const u8) Err!?*c.FILE {
        if (self.sandbox) return self.fatal("redirection not allowed in sandbox mode", .{});
        if (kind == '&') {
            const co = try self.coprocess(name) orelse return null;
            return co.out orelse self.fatal("two-way pipe `{s}': its writing end is closed", .{name});
        }
        if (std.mem.eql(u8, name, "/dev/stdout") or std.mem.eql(u8, name, "/dev/fd/1") or (kind != '|' and std.mem.eql(u8, name, "-"))) return self.stdout_fp;
        if (std.mem.eql(u8, name, "/dev/stderr") or std.mem.eql(u8, name, "/dev/fd/2")) return self.stderr_fp;
        for (self.outs.items) |o| if (std.mem.eql(u8, o.name, name)) return o.fp;
        if (name.len == 0) return self.fatal("expression for a redirection has null string value", .{});
        const z = u.zstr(name);
        defer A.free(z);
        var fp: ?*c.FILE = null;
        if (kind == '|') {
            _ = c.fflush(null);
            fp = c.popen(z.ptr, "w");
        } else if (std.mem.startsWith(u8, name, "/dev/fd/")) {
            const fd = std.fmt.parseInt(c_int, name[8..], 10) catch -1;
            fp = c.fdopen(c.dup(fd), "w");
        } else fp = c.fopen(z.ptr, if (kind == 'a') "a" else "w");
        if (fp == null) {
            const code = std.c._errno().*;
            if (self.procOption(name, "NONFATAL") != null) {
                self.setErrno(code);
                return null;
            }
            return self.fatal("cannot redirect to `{s}': {s}", .{ name, std.mem.sliceTo(c.strerror(code), 0) });
        }
        self.outs.push(.{ .name = self.dupeP(name), .fp = fp.?, .pipe = kind == '|', .buf = bigBuffer(fp.?) });
        return fp.?;
    }

    // ---- coprocesses and sockets (`|&`)
    fn coprocess(self: *Interp, name: []const u8) Err!?*Co {
        for (self.cos.items) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        var co = Co{ .name = self.dupeP(name), .out = null, .in = null };
        var rd: c_int = undefined;
        var wr: c_int = undefined;
        _ = c.fflush(null);
        if (std.mem.startsWith(u8, name, "/inet")) {
            rd = openSocket(name) orelse {
                const code = std.c._errno().*;
                self.setErrno(if (code == 0) @intFromEnum(linux.E.CONNREFUSED) else code);
                return null;
            };
            wr = c.dup(rd);
        } else {
            var to: [2]i32 = undefined;
            var from: [2]i32 = undefined;
            if (!u.ok(linux.pipe2(&to, .{ .CLOEXEC = true })) or !u.ok(linux.pipe2(&from, .{ .CLOEXEC = true }))) return self.fatal("cannot create a pipe for `{s}'", .{name});
            const z = u.zstr(name);
            defer A.free(z);
            co.pid = c.fork();
            if (co.pid < 0) return self.fatal("cannot create child process for `{s}'", .{name});
            if (co.pid == 0) {
                _ = c.dup2(to[0], 0);
                _ = c.dup2(from[1], 1);
                _ = c.execl("/bin/sh", "sh", "-c", z.ptr, @as(?*anyopaque, null));
                c._exit(127);
            }
            _ = linux.close(to[0]);
            _ = linux.close(from[1]);
            rd = from[0];
            wr = to[1];
        }
        co.out = c.fdopen(wr, "w");
        const reader = A.create(Reader) catch @panic("oom");
        reader.* = .{ .fd = rd };
        co.in = reader;
        self.cos.push(co);
        return &self.cos.items[self.cos.items.len - 1];
    }
    /// /inet/tcp/LOCAL-PORT/HOST/PORT; host and port 0 wait for a connection.
    fn openSocket(name: []const u8) ?c_int {
        std.c._errno().* = 0;
        var it = std.mem.splitScalar(u8, name[1..], '/');
        const family = it.next() orelse return null;
        const proto = it.next() orelse return null;
        const lport = it.next() orelse return null;
        const host = it.next() orelse return null;
        const port = it.next() orelse return null;
        var hint = std.mem.zeroes(c.struct_addrinfo);
        hint.ai_family = if (std.mem.eql(u8, family, "inet4")) c.AF_INET else if (std.mem.eql(u8, family, "inet6")) c.AF_INET6 else c.AF_UNSPEC;
        const udp = std.mem.eql(u8, proto, "udp");
        if (!udp and !std.mem.eql(u8, proto, "tcp")) return null;
        hint.ai_socktype = if (udp) c.SOCK_DGRAM else c.SOCK_STREAM;
        const server = std.mem.eql(u8, host, "0") and std.mem.eql(u8, port, "0");
        const own = !std.mem.eql(u8, lport, "0");
        const lz = u.zstr(lport);
        var local: ?*c.struct_addrinfo = null;
        if (own) {
            var h = hint;
            h.ai_flags = c.AI_PASSIVE;
            if (h.ai_family == c.AF_UNSPEC) h.ai_family = c.AF_INET;
            if (c.getaddrinfo(null, lz.ptr, &h, &local) != 0) return null;
            hint.ai_family = h.ai_family;
        }
        const one: c_int = 1;
        if (server) {
            const a = local orelse return null;
            const fd = c.socket(a.ai_family, a.ai_socktype | c.SOCK_CLOEXEC, a.ai_protocol);
            if (fd < 0) return null;
            _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
            if (c.bind(fd, @ptrCast(a.ai_addr), a.ai_addrlen) != 0) return null;
            if (udp) {
                // talk to whoever sends first
                var peer: c.struct_sockaddr_storage = undefined;
                var len: c.socklen_t = @sizeOf(c.struct_sockaddr_storage);
                var b: [1]u8 = undefined;
                if (c.recvfrom(fd, &b, 1, c.MSG_PEEK, @ptrCast(&peer), &len) < 0) return null;
                if (c.connect(fd, @ptrCast(&peer), len) != 0) return null;
                return fd;
            }
            if (c.listen(fd, 1) != 0) return null;
            const conn = c.accept(fd, null, null);
            _ = linux.close(fd);
            return if (conn < 0) null else conn;
        }
        const hz = u.zstr(host);
        const pz = u.zstr(port);
        var list: ?*c.struct_addrinfo = null;
        if (c.getaddrinfo(hz.ptr, pz.ptr, &hint, &list) != 0) return null;
        var at = list;
        while (at) |a| : (at = a.ai_next) {
            const fd = c.socket(a.ai_family, a.ai_socktype | c.SOCK_CLOEXEC, a.ai_protocol);
            if (fd < 0) continue;
            if (local) |l| {
                _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
                _ = c.bind(fd, @ptrCast(l.ai_addr), l.ai_addrlen);
            }
            if (c.connect(fd, @ptrCast(a.ai_addr), a.ai_addrlen) == 0) return fd;
            _ = linux.close(fd);
        }
        return null;
    }
    fn closeReader(r: *Reader) void {
        _ = linux.close(r.fd);
        if (r.buf.len > 0) A.free(r.buf);
        A.destroy(r);
    }
    /// Close one end or both; the exit status once both are closed.
    fn closeCo(co: *Co, to: bool, from: bool) f64 {
        if (to) if (co.out) |fp| {
            _ = c.fflush(fp);
            if (co.pid == 0) _ = c.shutdown(c.fileno(fp), c.SHUT_WR);
            _ = c.fclose(fp);
            co.out = null;
        };
        if (from) if (co.in) |rd| {
            closeReader(rd);
            co.in = null;
        };
        if (co.out != null or co.in != null or co.pid == 0) return 0;
        var st: c_int = 0;
        while (c.waitpid(co.pid, &st, 0) < 0) if (std.c._errno().* != @intFromEnum(linux.E.INTR)) return -1;
        return statusOf(st);
    }
    fn write(self: *Interp, fp: *c.FILE, data: []const u8) void {
        if (data.len > 0) _ = c.fwrite(data.ptr, 1, data.len, fp);
        if (fp == self.stderr_fp or (self.interactive and fp == self.stdout_fp)) _ = c.fflush(fp);
    }
    fn doPrint(self: *Interp, n: *Node) Err!void {
        var out = u.Vec(u8).init(self.tmp());
        if (n.list.len == 0) {
            out.pushSlice(self.getRecord());
        } else for (n.list, 0..) |arg, i| {
            if (i > 0) out.pushSlice(self.ofs);
            out.pushSlice(self.toOut(try self.eval(arg)));
        }
        out.pushSlice(self.ors);
        const fp = if (n.op == 0) self.stdout_fp else try self.outFor(n.op, self.toStr(try self.eval(n.a.?))) orelse return;
        self.write(fp, out.items);
    }
    fn doPrintf(self: *Interp, n: *Node) Err!void {
        const args = self.tmp().alloc(Val, n.list.len) catch @panic("oom");
        for (n.list, 0..) |arg, i| args[i] = try self.eval(arg);
        const s = try self.sprintf(args);
        const fp = if (n.op == 0) self.stdout_fp else try self.outFor(n.op, self.toStr(try self.eval(n.a.?))) orelse return;
        self.write(fp, s);
    }

    fn sprintf(self: *Interp, args: []const Val) Err![]const u8 {
        if (args.len == 0) return "";
        const fmt = self.toStr(args[0]);
        var out = u.Vec(u8).init(self.tmp());
        var ai: usize = 1;
        var i: usize = 0;
        while (i < fmt.len) {
            const ch = fmt[i];
            if (ch != '%') {
                out.push(ch);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= fmt.len) {
                out.push('%');
                break;
            }
            if (fmt[i] == '%') {
                out.push('%');
                i += 1;
                continue;
            }
            var flag_buf: [32]u8 = undefined;
            var flags = Flags{ .buf = &flag_buf };
            // %N$...: which argument to print
            const pick = argNumber(fmt, &i);
            var group = false;
            while (i < fmt.len and std.mem.indexOfScalar(u8, "-+ #0'", fmt[i]) != null) : (i += 1) if (fmt[i] != '\'') flags.push(fmt[i]) else {
                group = self.thousands;
            };
            var width: ?i64 = null;
            if (i < fmt.len and fmt[i] == '*') {
                var j = i + 1;
                if (argNumber(fmt, &j)) |k| {
                    if (k >= args.len) return self.fatal("not enough arguments to satisfy format string", .{});
                    width = @intFromFloat(self.toNum(args[k]));
                    i = j;
                }
            }
            if (i < fmt.len and fmt[i] == '*' and width == null) {
                if (ai >= args.len) return self.fatal("not enough arguments to satisfy format string", .{});
                width = @intFromFloat(self.toNum(args[ai]));
                ai += 1;
                i += 1;
            } else {
                var w: i64 = 0;
                var have = false;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                    w = w * 10 + (fmt[i] - '0');
                    have = true;
                }
                if (have) width = w;
            }
            var prec: ?i64 = null;
            if (i < fmt.len and fmt[i] == '.') {
                i += 1;
                if (i < fmt.len and fmt[i] == '*') {
                    if (ai >= args.len) return self.fatal("not enough arguments to satisfy format string", .{});
                    prec = @intFromFloat(self.toNum(args[ai]));
                    ai += 1;
                    i += 1;
                } else {
                    var p: i64 = 0;
                    while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) p = p * 10 + (fmt[i] - '0');
                    prec = p;
                }
            }
            while (i < fmt.len and std.mem.indexOfScalar(u8, "hlLqjzt", fmt[i]) != null) i += 1;
            if (i >= fmt.len) {
                // incomplete spec: emitted literally
                out.push('%');
                break;
            }
            const conv = fmt[i];
            i += 1;
            var left = false;
            for (flags.items()) |f| if (f == '-') {
                left = true;
            };
            if (width) |w| if (w < 0) {
                left = true;
                width = -w;
            };
            if (conv == '%') {
                out.push('%');
                continue;
            }
            switch (conv) {
                'd', 'i', 'o', 'x', 'X', 'u', 'e', 'E', 'f', 'F', 'g', 'G', 'a', 'A', 'c', 's' => {},
                else => {
                    out.push('%');
                    out.pushSlice(flags.items());
                    i -= 0;
                    out.push(conv);
                    continue;
                },
            }
            const at = pick orelse ai;
            if (at >= args.len) return self.fatal("not enough arguments to satisfy format string", .{});
            const arg = args[at];
            if (pick == null) ai += 1;
            if (conv == 's' or conv == 'c') {
                var text: []const u8 = undefined;
                if (conv == 's') {
                    text = self.toOutConv(arg);
                    if (prec) |p| if (p >= 0) {
                        text = text[0..self.byteOff(text, @intCast(p))];
                    };
                } else {
                    if (arg.kind == .num or (arg.kind == .strnum)) {
                        const code: i64 = @intFromFloat(self.toNum(arg));
                        var b = u.Vec(u8).init(self.tmp());
                        if (code >= 0x80 and self.utf8) {
                            var enc: [4]u8 = undefined;
                            const l = std.unicode.utf8Encode(@intCast(@min(code, 0x10ffff)), &enc) catch 0;
                            b.pushSlice(enc[0..l]);
                        } else b.push(@truncate(@as(u64, @bitCast(code))));
                        text = b.items;
                    } else {
                        const s = self.toStr(arg);
                        if (s.len == 0) text = "\x00" else text = s[0..self.byteOff(s, 1)];
                    }
                }
                const pad: usize = if (width) |w| blk: {
                    const len = self.charCount(text);
                    break :blk if (@as(usize, @intCast(w)) > len) @as(usize, @intCast(w)) - len else 0;
                } else 0;
                if (!left) out.pushN(' ', pad);
                out.pushSlice(text);
                if (left) out.pushN(' ', pad);
                continue;
            }
            const nv = self.toNum(arg);
            if (self.mp or group) if (try self.wideNumber(&out, arg, conv, flags.items(), width, prec, group)) continue;
            // the common plain forms ("%d", "%5d", "%.2f", "%-8.3f") without the C library
            const plain = for (flags.items()) |f| {
                if (f != '-') break false;
            } else true;
            if (plain) {
                var nb: [40]u8 = undefined;
                const quick: ?[]const u8 = switch (conv) {
                    'd', 'i' => if (prec == null and @abs(nv) < 9.2e18) intText(nb[0..24], @intFromFloat(nv)) else null,
                    'f', 'F' => fixedText(&nb, nv, if (prec) |p| (if (p >= 0) p else 6) else 6),
                    else => null,
                };
                if (quick) |text| {
                    const pad: usize = if (width) |w| (if (@as(usize, @intCast(w)) > text.len) @as(usize, @intCast(w)) - text.len else 0) else 0;
                    if (!left) out.pushN(' ', pad);
                    out.pushSlice(text);
                    if (left) out.pushN(' ', pad);
                    continue;
                }
            }
            // other numeric conversions through snprintf
            var spec_buf: [96]u8 = undefined;
            var spec = Flags{ .buf = &spec_buf };
            spec.push('%');
            for (flags.items()) |f| spec.push(f);
            var num: [24]u8 = undefined;
            if (width) |w| for (intText(&num, w)) |d| spec.push(d);
            const int_spec = spec.len; // "%-5" before any precision
            if (prec) |p| if (p >= 0) {
                spec.push('.');
                for (intText(&num, p)) |d| spec.push(d);
            };
            switch (conv) {
                'd', 'i' => {
                    if (std.math.isNan(nv) or std.math.isInf(nv) or @abs(nv) >= 9.2e18) {
                        spec.len = int_spec;
                        spec.push('.');
                        spec.push('0');
                        spec.push('f');
                        snpInto(&out, spec.z(), nv);
                    } else {
                        for ("lld") |b| spec.push(b);
                        snpInto(&out, spec.z(), @as(c_longlong, @intFromFloat(nv)));
                    }
                },
                'o', 'x', 'X', 'u' => {
                    var uv: u64 = undefined;
                    if (nv < 0) uv = @bitCast(@as(i64, @intFromFloat(@max(nv, -9.2e18)))) else uv = if (nv >= 1.8e19) std.math.maxInt(u64) else @intFromFloat(nv);
                    spec.push('l');
                    spec.push('l');
                    spec.push(conv);
                    snpInto(&out, spec.z(), @as(c_ulonglong, uv));
                },
                else => {
                    spec.push(conv);
                    snpInto(&out, spec.z(), nv);
                },
            }
        }
        return out.items;
    }
    /// "N$" at `i`: N.
    fn argNumber(fmt: []const u8, i: *usize) ?usize {
        var j = i.*;
        var v: usize = 0;
        while (j < fmt.len and std.ascii.isDigit(fmt[j])) : (j += 1) v = v *| 10 +| (fmt[j] - '0');
        if (j == i.* or j >= fmt.len or fmt[j] != '$' or v == 0) return null;
        i.* = j + 1;
        return v;
    }
    /// Numbers that a double cannot hold, and thousands separators.
    fn wideNumber(self: *Interp, out: *u.Vec(u8), arg: Val, conv: u8, flags: []const u8, width: ?i64, prec: ?i64, group: bool) Err!bool {
        const v = self.numOf(arg);
        if (!std.math.isFinite(v.n) and v.s.len == 0) return false;
        if (v.s.len == 0 and !group) return false;
        const x = self.bx();
        const b = self.bigOf(v);
        var left = false;
        var zero = false;
        var alt = false;
        var sign: []const u8 = "";
        for (flags) |f| switch (f) {
            '-' => left = true,
            '0' => zero = true,
            '#' => alt = true,
            '+' => sign = "+",
            else => if (sign.len == 0) {
                sign = " ";
            },
        };
        if (!b.m.isPositive() and !b.m.eqlZero()) sign = "-";
        var body: []const u8 = undefined;
        switch (conv) {
            'd', 'i', 'u', 'o', 'x', 'X' => {
                var m = x.trunc(b).m;
                m.setSign(true);
                body = m.toString(self.tmp(), switch (conv) {
                    'o' => 2,
                    'x', 'X' => 16,
                    else => 10,
                }, if (conv == 'X') .upper else .lower) catch @panic("oom");
                if (conv == 'o') {
                    // three binary digits each
                    const d = self.tmp().alloc(u8, (body.len + 2) / 3) catch @panic("oom");
                    @memset(d, 0);
                    for (body, 0..) |ch, k| d[d.len - 1 - (body.len - 1 - k) / 3] += (ch - '0') << @intCast((body.len - 1 - k) % 3);
                    for (d) |*ch| ch.* += '0';
                    body = d;
                }
                if (prec) |p| if (p > body.len) {
                    const z = self.tmp().alloc(u8, @intCast(p)) catch @panic("oom");
                    @memset(z, '0');
                    @memcpy(z[z.len - body.len ..], body);
                    body = z;
                };
                if (alt and conv != 'd' and conv != 'i' and conv != 'u') sign = if (conv == 'o') "0" else if (conv == 'x') "0x" else "0X";
                if (prec != null) zero = false;
            },
            'a', 'A' => return false,
            else => body = x.text(conv, b, @intCast(@max(prec orelse 6, 0)), alt),
        }
        if (group and conv != 'o' and conv | 0x20 != 'x') {
            const whole = std.mem.indexOfAny(u8, body, ".e") orelse body.len;
            var g = u.Vec(u8).init(self.tmp());
            for (body, 0..) |ch, i| {
                if (i > 0 and i < whole and (whole - i) % 3 == 0) g.push(',');
                g.push(ch);
            }
            body = g.items;
        }
        const len = sign.len + body.len;
        const pad: usize = if (width) |w| (if (@as(usize, @intCast(w)) > len) @as(usize, @intCast(w)) - len else 0) else 0;
        if (!left and !zero) out.pushN(' ', pad);
        out.pushSlice(sign);
        if (!left and zero) out.pushN('0', pad);
        out.pushSlice(body);
        if (left) out.pushN(' ', pad);
        return true;
    }
    fn toOutConv(self: *Interp, v: Val) []const u8 {
        return switch (v.kind) {
            .num => self.toOut(v),
            else => self.toStr(v),
        };
    }
    // ---- input
    /// Read the next record from `r` according to RS. Returns a slice valid until the next read.
    fn readRecord(self: *Interp, r: *Reader) ?[]const u8 {
        const rs = self.rs;
        if (self.mode == .csv) return self.readCsv(r);
        if (rs.len != 1) self.setRT("");
        if (rs.len == 1) {
            const sep = rs[0];
            var scanned: usize = 0;
            while (true) {
                const hay = r.buf[r.start..r.end];
                if (std.mem.indexOfScalarPos(u8, hay, scanned, sep)) |at| {
                    const rec = hay[0..at];
                    r.start += at + 1;
                    self.setRT(rs);
                    return rec;
                }
                scanned = hay.len;
                const before = r.start;
                if (!r.fill()) {
                    self.setRT("");
                    if (r.start == r.end) return null;
                    const rec = r.buf[r.start..r.end];
                    r.start = r.end;
                    return rec;
                }
                if (r.start != before) scanned = r.end - r.start - 0;
                // fill may have moved data; rescan conservatively
                scanned = 0;
            }
        }
        if (rs.len == 0) {
            // paragraph mode
            while (true) {
                while (r.start < r.end and r.buf[r.start] == '\n') r.start += 1;
                if (r.start < r.end) break;
                if (!r.fill()) return null;
            }
            var scanned: usize = 0;
            while (true) {
                const hay = r.buf[r.start..r.end];
                if (std.mem.indexOfPos(u8, hay, scanned, "\n\n")) |at| {
                    const rec = hay[0..at];
                    var e = r.start + at;
                    // consume the run of newlines
                    while (true) {
                        while (e < r.end and r.buf[e] == '\n') e += 1;
                        if (e < r.end or r.eof) break;
                        const consumed = e - r.start;
                        if (!r.fill()) break;
                        e = r.start + consumed;
                    }
                    const recl = at;
                    const base = r.start;
                    _ = base;
                    const out = r.buf[r.start .. r.start + recl];
                    _ = rec;
                    self.setRT(self.tmp().dupe(u8, r.buf[r.start + recl .. e]) catch "");
                    r.start = e;
                    return out;
                }
                scanned = if (hay.len > 0) hay.len - 1 else 0;
                if (!r.fill()) {
                    var rec = r.buf[r.start..r.end];
                    r.start = r.end;
                    if (rec.len > 0 and rec[rec.len - 1] == '\n') {
                        rec = rec[0 .. rec.len - 1];
                        self.setRT("\n");
                    }
                    return rec;
                }
            }
        }
        // regular expression RS: load everything
        while (r.fill()) {}
        const data = r.buf[r.start..r.end];
        if (data.len == 0) return null;
        const rx = self.compileRx(rs, self.ignorecase) catch return null;
        const z = self.zcopy(data);
        var pm: [1]c.regmatch_t = undefined;
        var pos: usize = 0;
        while (self.rxFindZ(rx, z, data.len, pos, &pm)) {
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (me == ms) {
                pos = ms + 1;
                if (pos > data.len) break;
                continue;
            }
            self.setRT(self.tmp().dupe(u8, data[ms..me]) catch "");
            r.start += me;
            return data[0..ms];
        }
        r.start = r.end;
        var rec = data;
        if (rec.len > 0 and rec[rec.len - 1] == '\n' and false) rec = rec[0 .. rec.len - 1];
        return rec;
    }
    /// --csv: a record ends at a newline that is not inside of double quotes.
    fn readCsv(self: *Interp, r: *Reader) ?[]const u8 {
        var i: usize = 0;
        var quoted = false;
        while (true) {
            while (i < r.end - r.start) : (i += 1) {
                const ch = r.buf[r.start + i];
                if (ch == '"') quoted = !quoted;
                if (ch != '\n' or quoted) continue;
                var rec = r.buf[r.start .. r.start + i];
                r.start += i + 1;
                self.setRT("\n");
                if (rec.len > 0 and rec[rec.len - 1] == '\r') rec = rec[0 .. rec.len - 1];
                return rec;
            }
            if (r.fill()) continue;
            self.setRT("");
            if (r.start == r.end) return null;
            const rec = r.buf[r.start..r.end];
            r.start = r.end;
            return rec;
        }
    }
    fn setRT(self: *Interp, s: []const u8) void {
        const old = self.globals[SLOT_RT];
        // the same separator record after record: nothing to copy
        if (old == .val and old.val.kind == .str and std.mem.eql(u8, old.val.s, s)) return;
        if (old == .val) self.retire(old.val.s);
        self.globals[SLOT_RT] = .{ .val = Val.str(self.dupeP(s)) };
    }
    fn assignCmdline(self: *Interp, arg: []const u8) bool {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return false;
        if (eq == 0) return false;
        var name = arg[0..eq];
        if (std.mem.startsWith(u8, name, "awk::")) name = name[5..];
        var parts = std.mem.splitSequence(u8, name, "::");
        while (parts.next()) |w| {
            if (w.len == 0 or !(std.ascii.isAlphabetic(w[0]) or w[0] == '_')) return false;
            for (w) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
        }
        const slot = self.globalSlot(name);
        self.growGlobals();
        const value = processEscapes(arg[eq + 1 ..]);
        self.storeG(slot, self.userInput(value)) catch {};
        return true;
    }
    fn growGlobals(self: *Interp) void {
        if (self.globals.len >= self.nglobals) return;
        const g = A.alloc(Cell, self.nglobals + 64) catch @panic("oom");
        for (g) |*x| x.* = .unset;
        @memcpy(g[0..self.globals.len], self.globals);
        if (self.globals.len > 0) A.free(self.globals);
        self.globals = g;
    }
    fn openMain(self: *Interp) Err!bool {
        self.inplaceEnd();
        while (true) {
            const argc: usize = @intFromFloat(@max(0, self.toNum(self.globals[SLOT_ARGC].val)));
            if (self.argi >= argc) {
                if (self.used_file) return false;
                self.used_file = true;
                const r = A.create(Reader) catch @panic("oom");
                r.* = .{ .fd = 0 };
                self.main_reader = r;
                self.fnr = 0;
                self.setErrno(0);
                return self.beginFile();
            }
            const argv = self.globals[SLOT_ARGV].arr;
            var kbuf: [32]u8 = undefined;
            const key = u.bufPrint(&kbuf, "{d}", .{self.argi}) catch "";
            self.argi += 1;
            const entry = argv.map.get(key) orelse continue;
            const arg = self.toStr(entry);
            if (arg.len == 0) continue;
            self.globals[SLOT_ARGIND] = .{ .val = Val.num(@floatFromInt(self.argi - 1)) };
            if (!self.no_assign and self.assignCmdline(arg)) continue;
            self.used_file = true;
            const r = A.create(Reader) catch @panic("oom");
            if (std.mem.eql(u8, arg, "-") or std.mem.eql(u8, arg, "/dev/stdin")) r.* = .{ .fd = 0 } else {
                const fd, const code = openRead(arg);
                if (fd < 0) {
                    const dir = code == @intFromEnum(linux.E.ISDIR);
                    if (!self.has_beginfile and dir) {
                        A.destroy(r);
                        say("warning: command line argument `{s}' is a directory: skipped\n", .{arg});
                        continue;
                    }
                    // a BEGINFILE rule may look at ERRNO and skip the file
                    self.setErrno(code);
                    self.fnr = 0;
                    self.storeG(SLOT_FILENAME, Val.str(arg)) catch {};
                    if (self.has_beginfile) {
                        A.destroy(r);
                        self.runRules(.beginfile) catch |e| if (e == error.NextFile) continue else return e;
                        if (dir) continue;
                    }
                    return self.fatal("cannot open file `{s}' for reading: {s}", .{ arg, std.mem.sliceTo(c.strerror(code), 0) });
                }
                r.* = .{ .fd = fd };
            }
            self.main_reader = r;
            r.timeout = self.readTimeout(arg);
            self.fnr = 0;
            self.setErrno(0);
            self.storeG(SLOT_FILENAME, Val.str(arg)) catch {};
            if (self.inplace) self.inplaceBegin(arg);
            if (!try self.beginFile()) continue;
            return true;
        }
    }
    /// The BEGINFILE rules; false if one of them skipped the file.
    fn beginFile(self: *Interp) Err!bool {
        if (!self.has_beginfile) return true;
        self.runRules(.beginfile) catch |e| {
            if (e != error.NextFile) return e;
            try self.runRules(.endfile);
            self.closeMain();
            return false;
        };
        return true;
    }
    /// A descriptor, or -1 and the error.
    fn openRead(name: []const u8) struct { i32, c_int } {
        const z = u.zstr(name);
        defer A.free(z);
        const rc = linux.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const e = u.errno(rc);
        if (e != .SUCCESS) return .{ -1, @intFromEnum(e) };
        const fd: i32 = @intCast(rc);
        if (u.statFd(fd)) |st| if (st.mode & c.S_IFMT == c.S_IFDIR) {
            _ = linux.close(fd);
            return .{ -1, @intFromEnum(linux.E.ISDIR) };
        };
        return .{ fd, 0 };
    }
    fn readTimeout(self: *Interp, name: []const u8) i32 {
        if (self.procOption(name, "READ_TIMEOUT")) |v| return @intFromFloat(std.math.clamp(self.toNum(v), -1, 2e9));
        const e = u.getEnv("GAWK_READ_TIMEOUT") orelse return -1;
        return std.fmt.parseInt(i32, e, 10) catch -1;
    }

    // ---- -i inplace: what goes to the standard output replaces the file
    fn globalText(self: *Interp, name: []const u8) ?[]const u8 {
        const i = self.gnames.get(name) orelse return null;
        return switch (self.globals[i]) {
            .val => |v| self.toStr(v),
            else => null,
        };
    }
    fn inplaceBegin(self: *Interp, name: []const u8) void {
        if (self.globalText("inplace::enable")) |e| if (e.len == 0 or std.mem.eql(u8, e, "0")) return;
        const z = u.zstr(name);
        defer A.free(z);
        const st = u.stat(name, true) orelse return;
        if (st.mode & c.S_IFMT != c.S_IFREG) {
            say("warning: inplace::begin: `{s}' is not a regular file\n", .{name});
            return;
        }
        const dir = if (std.mem.lastIndexOfScalar(u8, name, '/')) |at| name[0 .. at + 1] else "";
        const t = u.allocPrint(A, "{s}gawk.XXXXXX\x00", .{dir}) catch @panic("oom");
        const tz: [:0]u8 = t[0 .. t.len - 1 :0];
        const fd = c.mkstemp(tz.ptr);
        if (fd < 0) {
            say("warning: inplace::begin: cannot create a temporary file next to `{s}'\n", .{name});
            return;
        }
        _ = c.fchown(fd, st.uid, st.gid);
        _ = c.fchmod(fd, @intCast(st.mode & 0o7777));
        _ = c.fflush(self.stdout_fp);
        self.in_saved = c.dup(1);
        _ = c.dup2(fd, 1);
        _ = linux.close(fd);
        self.in_name = self.dupeP(name);
        self.in_tmp = tz;
    }
    fn inplaceEnd(self: *Interp) void {
        if (self.in_saved < 0) return;
        const bad = c.fflush(self.stdout_fp) != 0;
        _ = c.dup2(self.in_saved, 1);
        _ = linux.close(self.in_saved);
        self.in_saved = -1;
        const z = u.zstr(self.in_name);
        defer A.free(z);
        if (bad) {
            say("warning: inplace::end: cannot write `{s}'; it was not changed\n", .{self.in_name});
            _ = c.unlink(self.in_tmp.ptr);
            return;
        }
        var suffix = self.globalText("inplace::suffix") orelse "";
        if (suffix.len == 0) suffix = self.globalText("INPLACE_SUFFIX") orelse "";
        if (suffix.len > 0) {
            const b = u.zstr(u.allocPrint(self.tmp(), "{s}{s}", .{ self.in_name, suffix }) catch @panic("oom"));
            defer A.free(b);
            _ = c.unlink(b.ptr);
            if (c.link(z.ptr, b.ptr) != 0) say("warning: inplace::end: cannot link `{s}' to `{s}'\n", .{ self.in_name, b });
        }
        if (c.rename(self.in_tmp.ptr, z.ptr) != 0) say("warning: inplace::end: cannot rename to `{s}'\n", .{self.in_name});
    }
    /// After an error the file stays as it was.
    fn inplaceAbort(self: *Interp) void {
        if (self.in_saved < 0) return;
        _ = c.fflush(self.stdout_fp);
        _ = c.dup2(self.in_saved, 1);
        _ = linux.close(self.in_saved);
        self.in_saved = -1;
        _ = c.unlink(self.in_tmp.ptr);
    }
    fn closeMain(self: *Interp) void {
        if (self.main_reader) |r| {
            if (r.fd != 0) _ = linux.close(r.fd);
            if (r.buf.len > 0) A.free(r.buf);
            A.destroy(r);
            self.main_reader = null;
        }
    }
    /// The next record of the main input; with `store` it becomes $0.
    fn nextMain(self: *Interp, store: bool) Err!?[]const u8 {
        while (true) {
            if (self.main_reader == null) if (!try self.openMain()) return null;
            const reader = self.main_reader orelse continue;
            if (self.readRecord(reader)) |rec| {
                const copy = self.dupeP(rec);
                if (store) self.setRecord(copy) else self.retire(copy);
                self.nr += 1;
                self.fnr += 1;
                return copy;
            }
            if (reader.failed != 0) {
                self.setErrno(reader.failed);
                say("warning: error reading input: {s}\n", .{std.mem.sliceTo(c.strerror(reader.failed), 0)});
            }
            try self.runRules(.endfile);
            self.closeMain();
        }
    }
    fn skipFile(self: *Interp) Err!void {
        if (self.main_reader != null) try self.runRules(.endfile);
        self.closeMain();
    }

    fn getline(self: *Interp, n: *Node) Err!Val {
        switch (n.op) {
            0 => {
                const rec = try self.nextMain(n.a == null) orelse return Val.num(0);
                if (n.a) |lv| try self.lstore(try self.lref(lv), self.userInput(rec));
                return Val.num(1);
            },
            '&' => {
                if (self.sandbox) return self.fatal("redirection not allowed in sandbox mode", .{});
                const name = self.toStr(try self.eval(n.b.?));
                const co = try self.coprocess(name) orelse return Val.num(-1);
                const rd = co.in orelse return self.fatal("two-way pipe `{s}': its reading end is closed", .{name});
                if (co.out) |fp| _ = c.fflush(fp);
                rd.timeout = self.readTimeout(name);
                return self.takeRecord(n, rd);
            },
            else => {
                if (self.sandbox) return self.fatal("redirection not allowed in sandbox mode", .{});
                const name = self.toStr(try self.eval(n.b.?));
                const is_cmd = n.op == '|';
                var found: ?*In = null;
                for (self.ins.items) |*i| if (std.mem.eql(u8, i.name, name) and i.pipe == is_cmd) {
                    found = i;
                    break;
                };
                if (found == null) {
                    const r = A.create(Reader) catch @panic("oom");
                    if (is_cmd) {
                        _ = c.fflush(null);
                        const z = u.zstr(name);
                        defer A.free(z);
                        const fp = c.popen(z.ptr, "r") orelse return Val.num(-1);
                        r.* = .{ .fd = c.fileno(fp), .fp = fp };
                    } else if (std.mem.eql(u8, name, "-") or std.mem.eql(u8, name, "/dev/stdin")) {
                        r.* = .{ .fd = 0 };
                    } else {
                        const fd, const code = openRead(name);
                        if (fd < 0) {
                            A.destroy(r);
                            self.setErrno(code);
                            return Val.num(-1);
                        }
                        r.* = .{ .fd = fd };
                    }
                    self.ins.push(.{ .name = self.dupeP(name), .reader = r, .pipe = is_cmd });
                    found = &self.ins.items[self.ins.items.len - 1];
                }
                found.?.reader.timeout = self.readTimeout(name);
                return self.takeRecord(n, found.?.reader);
            },
        }
    }
    fn takeRecord(self: *Interp, n: *Node, reader: *Reader) Err!Val {
        const rec = self.readRecord(reader) orelse {
            if (reader.failed == 0) return Val.num(0);
            self.setErrno(reader.failed);
            return Val.num(-1);
        };
        const copy = self.dupeP(rec);
        if (n.a) |lv| {
            const r = try self.lref(lv);
            try self.lstore(r, self.userInput(copy));
            self.retire(copy);
        } else self.setRecord(copy);
        return Val.num(1);
    }

    // ---- builtins
    fn argStr(self: *Interp, n: *Node, i: usize) Err![]const u8 {
        return self.toStr(try self.eval(n.list[i]));
    }
    fn argNum(self: *Interp, n: *Node, i: usize) Err!f64 {
        return self.toNum(try self.eval(n.list[i]));
    }
    fn needArgs(self: *Interp, n: *Node, name: []const u8, min: usize, max: usize) Err!void {
        if (n.list.len < min or n.list.len > max) return self.fatal("function `{s}' called with wrong number of arguments", .{name});
    }
    fn builtin(self: *Interp, n: *Node) Err!Val {
        const id: B = @enumFromInt(n.i);
        const nargs = n.list.len;
        switch (id) {
            .length => {
                if (nargs == 0) return Val.num(@floatFromInt(self.charCount(self.getRecord())));
                const a = n.list[0];
                if (try self.arrayIf(a)) |arr| return Val.num(@floatFromInt(arr.map.count()));
                return Val.num(@floatFromInt(self.charCount(self.toStr(try self.eval(a)))));
            },
            .substr => {
                try self.needArgs(n, "substr", 2, 3);
                const s = try self.argStr(n, 0);
                const total = self.charCount(s);
                var start = try self.argNum(n, 1);
                if (std.math.isNan(start)) return Val.str("");
                start = @trunc(start);
                var len: f64 = if (nargs == 3) @trunc(try self.argNum(n, 2)) else @as(f64, @floatFromInt(total));
                if (std.math.isNan(len)) return Val.str("");
                if (start < 1) start = 1;
                if (len <= 0) return Val.str("");
                const ts: f64 = @floatFromInt(total);
                if (start > ts) return Val.str("");
                if (start - 1 + len > ts) len = ts - (start - 1);
                const b0 = self.byteOff(s, @intFromFloat(start - 1));
                const b1 = self.byteOff(s, @intFromFloat(start - 1 + len));
                return Val.str(s[b0..b1]);
            },
            .index => {
                try self.needArgs(n, "index", 2, 2);
                const s = try self.argStr(n, 0);
                const t = try self.argStr(n, 1);
                const at = (if (self.ignorecase) std.ascii.indexOfIgnoreCase(s, t) else std.mem.indexOf(u8, s, t)) orelse return Val.num(0);
                return Val.num(@floatFromInt(self.charCount(s[0..at]) + 1));
            },
            .split => return self.biSplit(n),
            .patsplit => {
                try self.needArgs(n, "patsplit", 2, 4);
                const str = try self.argStr(n, 0);
                var pieces = u.Vec([]const u8).init(self.tmp());
                var seps = u.Vec([]const u8).init(self.tmp());
                const pat = if (n.list.len >= 3) try self.argStr(n, 2) else self.fpat;
                if (n.list.len >= 3 and n.list[2].tag == .regex) self.splitFpat(str, n.list[2].s, &pieces, &seps) else self.splitFpat(str, pat, &pieces, &seps);
                const r = try self.finishSplit(n, &pieces, &seps);
                if (n.list.len == 4) {
                    const sarr = try self.arrayOf(n.list[3]);
                    self.clearArray(sarr);
                    var kb: [24]u8 = undefined;
                    for (seps.items, 0..) |sp, k| self.elemPtr(sarr, u.bufPrint(&kb, "{d}", .{k}) catch "").* = self.persist(Val.str(sp));
                }
                return r;
            },
            .sub, .gsub => return self.biSub(n, id == .gsub),
            .gensub => return self.biGensub(n),
            .match => return self.biMatch(n),
            .sprintf => {
                if (nargs == 0) return self.fatal("sprintf: no format", .{});
                const args = self.tmp().alloc(Val, nargs) catch @panic("oom");
                for (n.list, 0..) |a, i| args[i] = try self.eval(a);
                return Val.str(try self.sprintf(args));
            },
            .sin, .cos, .exp, .log, .sqrt => return self.elementary(id, try self.eval(n.list[0])),
            .atan2 => if (self.mp and !self.native()) {
                const y = try self.eval(n.list[0]);
                const x = try self.eval(n.list[1]);
                return self.valOf(self.bx().atan2(self.bigOf(self.numOf(y)), self.bigOf(self.numOf(x))));
            } else return Val.num(std.math.atan2(try self.argNum(n, 0), try self.argNum(n, 1))),
            .int => {
                const v = self.numOf(try self.eval(n.list[0]));
                if (v.s.len > 0) return self.valOf(self.bx().trunc(self.bigOf(v)));
                return Val.num(@trunc(v.n));
            },
            .rand => return Val.num(self.random()),
            .srand => {
                const prev = self.seed;
                const seed: f64 = if (nargs > 0) try self.argNum(n, 0) else @floatFromInt(u.nowSecs());
                self.srandom(@as(u32, @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(@trunc(@max(@min(seed, 9e18), -9e18)))))))));
                self.seed = seed;
                return Val.num(prev);
            },
            .tolower, .toupper => {
                const s = try self.argStr(n, 0);
                const out = self.tmp().dupe(u8, s) catch @panic("oom");
                for (out) |*b| b.* = if (id == .tolower) std.ascii.toLower(b.*) else std.ascii.toUpper(b.*);
                if (self.utf8) return Val.str(self.utf8Case(out, id == .toupper));
                return Val.str(out);
            },
            .system => {
                if (self.sandbox) return self.fatal("'system' function not allowed in sandbox mode", .{});
                _ = c.fflush(null);
                const z = u.zstr(try self.argStr(n, 0));
                defer A.free(z);
                const rc = c.system(z.ptr);
                if (rc < 0) return Val.num(-1);
                const st: u32 = @intCast(rc);
                if (st & 0x7f == 0) return Val.num(@floatFromInt((st >> 8) & 0xff));
                return Val.num(@floatFromInt(256 + (st & 0x7f)));
            },
            .close => return self.biClose(try self.argStr(n, 0), if (n.list.len > 1) try self.argStr(n, 1) else ""),
            .fflush => {
                _ = c.fflush(null);
                return Val.num(0);
            },
            .systime => return Val.num(@floatFromInt(u.nowSecs())),
            .strftime => return self.biStrftime(n),
            .mktime => {
                const s = try self.argStr(n, 0);
                var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
                var vals: [7]i32 = .{ 0, 0, 0, 0, 0, 0, -1 };
                var it = std.mem.tokenizeAny(u8, s, " \t\n");
                var k: usize = 0;
                while (it.next()) |tok| : (k += 1) {
                    if (k >= 7) break;
                    vals[k] = std.fmt.parseInt(i32, tok, 10) catch return Val.num(-1);
                }
                if (k < 6) return Val.num(-1);
                tm.tm_year = vals[0] - 1900;
                tm.tm_mon = vals[1] - 1;
                tm.tm_mday = vals[2];
                tm.tm_hour = vals[3];
                tm.tm_min = vals[4];
                tm.tm_sec = vals[5];
                tm.tm_isdst = vals[6];
                const utc = n.list.len > 1 and self.toBool(try self.eval(n.list[1]));
                const t = if (utc) c.timegm(&tm) else c.mktime(&tm);
                return Val.num(@floatFromInt(t));
            },
            .asort, .asorti => return self.biAsort(n, id == .asorti),
            .@"and", .@"or", .xor => {
                if (nargs < 2) return self.fatal("function called with too few arguments", .{});
                if (self.mp) {
                    var b = self.bigOf(try self.eval(n.list[0]));
                    for (n.list[1..]) |a| b = self.bx().bits2(switch (id) {
                        .@"and" => '&',
                        .@"or" => '|',
                        else => '^',
                    }, b, self.bigOf(try self.eval(a)));
                    return self.valOf(b);
                }
                var acc: u64 = @intFromFloat(@max(0, try self.argNum(n, 0)));
                for (1..nargs) |i| {
                    const v: u64 = @intFromFloat(@max(0, try self.argNum(n, i)));
                    acc = switch (id) {
                        .@"and" => acc & v,
                        .@"or" => acc | v,
                        else => acc ^ v,
                    };
                }
                return Val.num(@floatFromInt(acc));
            },
            .lshift, .rshift => {
                if (self.mp) {
                    const v = self.bigOf(try self.eval(n.list[0]));
                    const k: i64 = @intFromFloat(std.math.clamp(try self.argNum(n, 1), 0, 1 << 28));
                    return self.valOf(self.bx().shift(v, if (id == .lshift) k else -k));
                }
                const a: u64 = @intFromFloat(@max(0, try self.argNum(n, 0)));
                const b: u6 = @intCast(@min(63, @as(u64, @intFromFloat(@max(0, try self.argNum(n, 1))))));
                return Val.num(@floatFromInt(if (id == .lshift) a << b else a >> b));
            },
            .compl => {
                if (self.mp) return self.arithV('-', self.numOf(Val.num(-1)), self.valOf(self.bx().trunc(self.bigOf(try self.eval(n.list[0])))));
                const a: u64 = @intFromFloat(@max(0, try self.argNum(n, 0)));
                return Val.num(@floatFromInt(~a & ((@as(u64, 1) << 53) - 1)));
            },
            .strtonum => {
                const v = try self.eval(n.list[0]);
                if (v.kind == .num or v.kind == .strnum) return self.numOf(v);
                const s = std.mem.trim(u8, v.s, " \t\n");
                if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
                    return Val.num(@floatFromInt(std.fmt.parseInt(u64, s[2..], 16) catch {
                        if (self.mp) return self.valOf(self.bx().parse(s));
                        return Val.num(otherBase(s) orelse 0);
                    }));
                }
                if (s.len > 1 and s[0] == '0' and std.ascii.isDigit(s[1])) {
                    return Val.num(@floatFromInt(std.fmt.parseInt(u64, s[1..], 8) catch return Val.num(strToNum(s))));
                }
                return self.numOf(v);
            },
            .isarray => return Val.num(if (try self.arrayIf(n.list[0]) != null) 1 else 0),
            .typeof => {
                const a = n.list[0];
                if (try self.arrayIf(a) != null) return Val.str("array");
                if (n.list.len > 1) self.clearArray(try self.arrayOf(n.list[1]));
                switch (a.tag) {
                    .field => {
                        const i = self.toNum(try self.eval(a.a.?));
                        self.ensureSplit();
                        if (i > @as(f64, @floatFromInt(self.nf))) return Val.str("unassigned");
                    },
                    .gvar, .lvar => if (self.cellOf(a).* == .unset) return Val.str("untyped"),
                    .index => {
                        const e = (try self.arrayOf(a.a.?)).map.get(try self.subKey(a.list)) orelse return Val.str("untyped");
                        if (e.kind == .uninit) return Val.str("untyped");
                    },
                    else => {},
                }
                const v = try self.eval(a);
                return Val.str(switch (v.kind) {
                    .uninit => "unassigned",
                    .num => if (v.s.len == 0 and v.cap == 1) "number|bool" else "number",
                    .str => "string",
                    .strnum => "strnum",
                    .rx => "regexp",
                    .arr => "array",
                });
            },
            .mkbool => return .{ .kind = .num, .n = if (self.toBool(try self.eval(n.list[0]))) 1 else 0, .cap = 1 },
            // there are no message catalogs: the texts stay as they are
            .dcgettext, .bindtextdomain => return Val.str(try self.argStr(n, 0)),
            .dcngettext => return Val.str(try self.argStr(n, if (try self.argNum(n, 2) == 1) 0 else 1)),
        }
    }
    fn loadExt(self: *Interp, name: []const u8) bool {
        if (self.sandbox) {
            say("extensions are not allowed in sandbox mode\n", .{});
            return false;
        }
        for (extensions) |x| if (std.mem.eql(u8, x[0], name)) {
            for (x[1]) |f| self.ext_loaded[@intFromEnum(f)] = true;
            if (std.mem.eql(u8, name, "fnmatch")) {
                const slot = self.globalSlot("FNM");
                self.growGlobals();
                const arr = newArray();
                self.globals[slot] = .{ .arr = arr };
                const flags = [_]struct { []const u8, f64 }{ .{ "PATHNAME", 1 }, .{ "FILE_NAME", 1 }, .{ "NOESCAPE", 2 }, .{ "PERIOD", 4 }, .{ "LEADING_DIR", 8 }, .{ "CASEFOLD", 16 } };
                for (flags) |f| self.elemPtr(arr, f[0]).* = Val.num(f[1]);
            }
            return true;
        };
        if (std.mem.eql(u8, name, "inplace")) {
            self.inplace = true;
            return true;
        }
        say("fatal: cannot open shared library `{s}' for reading: No such file or directory\n", .{name});
        return false;
    }
    /// The functions of the loadable extensions.
    fn extension(self: *Interp, n: *Node) Err!Val {
        const id: E = @enumFromInt(n.i);
        const need: usize = switch (id) {
            .gettimeofday, .fork, .wait => 0,
            .ord, .chr, .sleep, .chdir, .readfile, .waitpid => 1,
            .stat => 2,
            .fnmatch, .intdiv => 3,
        };
        if (n.list.len < need) return self.fatal("{s}: called with too few arguments", .{n.s});
        const failed = Val.num(-1);
        switch (id) {
            .ord => {
                const s = try self.argStr(n, 0);
                return Val.num(if (s.len == 0) 0 else @floatFromInt(s[0]));
            },
            .chr => {
                const args = [_]Val{ Val.str("%c"), Val.num(try self.argNum(n, 0)) };
                return Val.str(try self.sprintf(&args));
            },
            .gettimeofday => {
                var ts: linux.timespec = undefined;
                _ = linux.clock_gettime(.REALTIME, &ts);
                return Val.num(@as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(@divTrunc(ts.nsec, 1000))) / 1e6);
            },
            .sleep => {
                const t = try self.argNum(n, 0);
                if (!(t >= 0)) return self.fatal("sleep: argument is negative", .{});
                const ts = linux.timespec{ .sec = @intFromFloat(@min(t, 1e9)), .nsec = @intFromFloat((t - @trunc(t)) * 1e9) };
                return Val.num(if (u.ok(linux.nanosleep(&ts, null))) 0 else -1);
            },
            .chdir => {
                const z = u.zstr(try self.argStr(n, 0));
                defer A.free(z);
                if (c.chdir(z.ptr) == 0) return Val.num(0);
                self.setErrno(std.c._errno().*);
                return failed;
            },
            .readfile => {
                const name = try self.argStr(n, 0);
                const fd, const code = openRead(name);
                if (fd < 0) {
                    self.setErrno(code);
                    return Val.str("");
                }
                var r = Reader{ .fd = fd };
                while (r.fill()) {}
                _ = linux.close(fd);
                return Val.str(self.tmp().dupe(u8, r.buf[r.start..r.end]) catch @panic("oom"));
            },
            .fnmatch => {
                const p = u.zstr(try self.argStr(n, 0));
                defer A.free(p);
                const t = u.zstr(try self.argStr(n, 1));
                defer A.free(t);
                return Val.num(@floatFromInt(c.fnmatch(p.ptr, t.ptr, @intFromFloat(try self.argNum(n, 2)))));
            },
            .fork => {
                _ = c.fflush(null);
                const pid = c.fork();
                if (pid == 0) if (self.procinfo()) |pi| {
                    self.elemPtr(pi, "pid").* = Val.num(@floatFromInt(linux.getpid()));
                    self.elemPtr(pi, "ppid").* = Val.num(@floatFromInt(linux.getppid()));
                };
                return Val.num(@floatFromInt(pid));
            },
            .wait, .waitpid => {
                var st: c_int = 0;
                return Val.num(@floatFromInt(c.waitpid(if (id == .wait) -1 else @intFromFloat(try self.argNum(n, 0)), &st, 0)));
            },
            .intdiv => {
                const a = self.numOf(try self.eval(n.list[0]));
                const b = self.numOf(try self.eval(n.list[1]));
                const x = self.bx();
                const p = x.trunc(self.bigOf(a));
                const q = x.trunc(self.bigOf(b));
                if (q.m.eqlZero()) return self.fatal("intdiv: division by zero attempted", .{});
                const rest = x.rem(p, q);
                const quot = self.persist(self.valOf(x.div(x.add(p, rest, true), q)));
                const arr = try self.arrayOf(n.list[2]);
                self.clearArray(arr);
                self.elemPtr(arr, "quotient").* = quot;
                self.elemPtr(arr, "remainder").* = self.persist(self.valOf(rest));
                return Val.num(0);
            },
            .stat => {
                const name = try self.argStr(n, 0);
                const z = u.zstr(name);
                defer A.free(z);
                const arr = try self.arrayOf(n.list[1]);
                self.clearArray(arr);
                const st = u.stat(name, n.list.len > 2) orelse {
                    var b: [1]u8 = undefined;
                    std.c._errno().* = 0;
                    if (c.readlink(z.ptr, &b, 1) < 0) self.setErrno(std.c._errno().*);
                    return failed;
                };
                const nums = [_]struct { []const u8, f64 }{
                    .{ "dev", @floatFromInt(st.dev) },       .{ "ino", @floatFromInt(st.ino) },
                    .{ "mode", @floatFromInt(st.mode) },     .{ "nlink", @floatFromInt(st.nlink) },
                    .{ "uid", @floatFromInt(st.uid) },       .{ "gid", @floatFromInt(st.gid) },
                    .{ "size", @floatFromInt(st.size) },     .{ "blocks", @floatFromInt(st.blocks) },
                    .{ "blksize", @floatFromInt(st.blksize) }, .{ "atime", @floatFromInt(st.atime) },
                    .{ "mtime", @floatFromInt(st.mtime) }, .{ "ctime", @floatFromInt(st.ctime) },
                    .{ "devbsize", 512 },
                };
                self.elemPtr(arr, "name").* = self.persist(Val.str(name));
                for (nums) |e| self.elemPtr(arr, e[0]).* = Val.num(e[1]);
                const kinds = [_]struct { c_uint, []const u8, u8 }{
                    .{ c.S_IFREG, "file", '-' },    .{ c.S_IFDIR, "directory", 'd' }, .{ c.S_IFLNK, "symlink", 'l' },
                    .{ c.S_IFBLK, "blockdev", 'b' }, .{ c.S_IFCHR, "chardev", 'c' },   .{ c.S_IFIFO, "fifo", 'p' },
                    .{ c.S_IFSOCK, "socket", 's' },
                };
                var text = "----------".*;
                for (kinds) |k| if (st.mode & c.S_IFMT == k[0]) {
                    self.elemPtr(arr, "type").* = self.persist(Val.str(k[1]));
                    text[0] = k[2];
                };
                for (text[1..], 0..) |*ch, i| if (st.mode >> @intCast(8 - i) & 1 != 0) {
                    ch.* = "rwx"[i % 3];
                };
                if (st.mode & 0o4000 != 0) text[3] = if (text[3] == 'x') 's' else 'S';
                if (st.mode & 0o2000 != 0) text[6] = if (text[6] == 'x') 's' else 'S';
                if (st.mode & 0o1000 != 0) text[9] = if (text[9] == 'x') 't' else 'T';
                self.elemPtr(arr, "pmode").* = self.persist(Val.str(&text));
                if (text[0] == 'l') {
                    var buf: [4096]u8 = undefined;
                    const l = c.readlink(z.ptr, &buf, buf.len);
                    if (l > 0) self.elemPtr(arr, "linkval").* = self.persist(Val.str(buf[0..@intCast(l)]));
                }
                return Val.num(0);
            },
        }
    }
    fn utf8Case(self: *Interp, s: []const u8, upper: bool) []const u8 {
        // Map the common Latin-1 supplement / Greek / Cyrillic ranges; leave the rest unchanged.
        var out = u.Vec(u8).init(self.tmp());
        var i: usize = 0;
        while (i < s.len) {
            const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            if (l == 1 or i + l > s.len) {
                out.push(s[i]);
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(s[i .. i + l]) catch {
                out.push(s[i]);
                i += 1;
                continue;
            };
            var m: u21 = cp;
            if (upper) {
                if ((cp >= 0xe0 and cp <= 0xfe and cp != 0xf7) or (cp >= 0x3b1 and cp <= 0x3c9 and cp != 0x3c2) or (cp >= 0x430 and cp <= 0x44f)) m = cp - 32 else if (cp >= 0x450 and cp <= 0x45f) m = cp - 80;
            } else {
                if ((cp >= 0xc0 and cp <= 0xde and cp != 0xd7) or (cp >= 0x391 and cp <= 0x3a9) or (cp >= 0x410 and cp <= 0x42f)) m = cp + 32 else if (cp >= 0x400 and cp <= 0x40f) m = cp + 80;
            }
            var enc: [4]u8 = undefined;
            const el = std.unicode.utf8Encode(m, &enc) catch 0;
            out.pushSlice(enc[0..el]);
            i += l;
        }
        return out.items;
    }
    fn biClose(self: *Interp, name: []const u8, how: []const u8) Err!Val {
        var result: f64 = -1;
        const to = how.len == 0 or how[0] == 't' or how[0] == 'T';
        const from = how.len == 0 or how[0] == 'f' or how[0] == 'F';
        if (!to and !from) return self.fatal("close: second argument `{s}' must be `to' or `from'", .{how});
        for (self.cos.items, 0..) |*co, k| if (std.mem.eql(u8, co.name, name)) {
            result = closeCo(co, to, from);
            if (co.out == null and co.in == null) {
                u.move(Co, self.cos.items[k .. self.cos.items.len - 1], self.cos.items[k + 1 ..]);
                self.cos.items.len -= 1;
            }
            return Val.num(result);
        };
        var idx: usize = 0;
        while (idx < self.outs.items.len) {
            const o = self.outs.items[idx];
            if (std.mem.eql(u8, o.name, name)) {
                _ = c.fflush(null);
                if (o.pipe) {
                    const st = c.pclose(o.fp);
                    result = statusOf(st);
                } else result = @floatFromInt(c.fclose(o.fp));
                if (o.buf.len > 0) A.free(o.buf);
                u.move(Out, self.outs.items[idx .. self.outs.items.len - 1], self.outs.items[idx + 1 ..]);
                self.outs.items.len -= 1;
                continue;
            }
            idx += 1;
        }
        idx = 0;
        while (idx < self.ins.items.len) {
            const i = self.ins.items[idx];
            if (std.mem.eql(u8, i.name, name)) {
                if (i.reader.fp) |fp| result = statusOf(c.pclose(fp)) else {
                    _ = linux.close(i.reader.fd);
                    result = 0;
                }
                if (i.reader.buf.len > 0) A.free(i.reader.buf);
                A.destroy(i.reader);
                u.move(In, self.ins.items[idx .. self.ins.items.len - 1], self.ins.items[idx + 1 ..]);
                self.ins.items.len -= 1;
                continue;
            }
            idx += 1;
        }
        return Val.num(result);
    }
    fn statusOf(st: c_int) f64 {
        if (st < 0) return -1;
        const s: u32 = @intCast(st);
        if (s & 0x7f == 0) return @floatFromInt((s >> 8) & 0xff);
        return @floatFromInt(256 + (s & 0x7f));
    }
    fn dropVal(self: *Interp, v: Val) void {
        if (v.kind == .arr) {
            // the Array itself stays: a function may still have it as a parameter
            self.clearArray(v.sub());
            v.sub().map.deinit(A);
            v.sub().map = .empty;
        } else self.retire(v.s);
    }
    fn clearArray(self: *Interp, arr: *Array) void {
        for (arr.map.keys()) |k| self.retire(k);
        for (arr.map.values()) |v| self.dropVal(v);
        arr.map.clearRetainingCapacity();
    }
    fn biSplit(self: *Interp, n: *Node) Err!Val {
        try self.needArgs(n, "split", 2, 4);
        const s = try self.argStr(n, 0);
        var fs = self.fs;
        var pieces = u.Vec([]const u8).init(self.tmp());
        var seps = u.Vec([]const u8).init(self.tmp());
        // evaluate the string and separator before touching the array (it may alias)
        if (nargs3(n)) {
            const fnode = n.list[2];
            if (fnode.tag == .regex) {
                const rx = self.rxLit(fnode);
                self.splitRx(s, rx, &pieces, &seps);
                return self.finishSplit(n, &pieces, &seps);
            }
            fs = self.toStr(try self.eval(fnode));
        }
        if (self.mode == .csv and (!nargs3(n) or fs.len == 0)) splitCsv(self.tmp(), s, &pieces) else self.splitInto(s, fs, false, &pieces, &seps);
        return self.finishSplit(n, &pieces, &seps);
    }
    fn nargs3(n: *Node) bool {
        return n.list.len >= 3;
    }
    fn splitRx(self: *Interp, s: []const u8, rx: *Rx, out: *u.Vec([]const u8), seps: *u.Vec([]const u8)) void {
        if (s.len == 0) return;
        const z = self.zcopy(s);
        var pm: [1]c.regmatch_t = undefined;
        var st: usize = 0;
        var pos: usize = 0;
        while (pos <= s.len and self.rxFindZ(rx, z, s.len, pos, &pm)) {
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (me == ms) {
                pos = ms + 1;
                continue;
            }
            out.push(s[st..ms]);
            seps.push(s[ms..me]);
            st = me;
            pos = me;
        }
        out.push(s[st..]);
    }
    fn finishSplit(self: *Interp, n: *Node, pieces: *u.Vec([]const u8), seps: *u.Vec([]const u8)) Err!Val {
        const arr = try self.arrayOf(n.list[1]);
        self.clearArray(arr);
        var kbuf: [24]u8 = undefined;
        for (pieces.items, 0..) |p, i| {
            const key = u.bufPrint(&kbuf, "{d}", .{i + 1}) catch "";
            const e = self.elemPtr(arr, key);
            e.* = self.persist(self.userInput(p));
        }
        if (n.list.len == 4 and n.i == @intFromEnum(B.split)) {
            const sarr = try self.arrayOf(n.list[3]);
            self.clearArray(sarr);
            for (seps.items, 0..) |p, i| {
                const key = u.bufPrint(&kbuf, "{d}", .{i + 1}) catch "";
                self.elemPtr(sarr, key).* = self.persist(Val.str(p));
            }
        }
        return Val.num(@floatFromInt(pieces.items.len));
    }
    /// Append the replacement template with & and \\ handling.
    fn expandRepl(self: *Interp, out: *u.Vec(u8), tmpl: []const u8, s: []const u8, pm: []const c.regmatch_t, gensub_mode: bool) void {
        _ = self;
        var i: usize = 0;
        while (i < tmpl.len) : (i += 1) {
            const ch = tmpl[i];
            if (ch == '\\' and i + 1 < tmpl.len) {
                const e = tmpl[i + 1];
                if (gensub_mode) {
                    if (e >= '0' and e <= '9') {
                        const g = e - '0';
                        if (g < pm.len and pm[g].rm_so >= 0) out.pushSlice(s[@intCast(pm[g].rm_so)..@intCast(pm[g].rm_eo)]);
                        i += 1;
                        continue;
                    }
                    if (e == '&') {
                        out.push('&');
                        i += 1;
                        continue;
                    }
                    if (e == '\\') {
                        out.push('\\');
                        i += 1;
                        continue;
                    }
                } else {
                    if (e == '&') {
                        out.push('&');
                        i += 1;
                        continue;
                    }
                    if (e == '\\') {
                        out.push('\\');
                        i += 1;
                        continue;
                    }
                }
                out.push('\\');
                continue;
            }
            if (ch == '&') {
                out.pushSlice(s[@intCast(pm[0].rm_so)..@intCast(pm[0].rm_eo)]);
                continue;
            }
            out.push(ch);
        }
    }
    fn biSub(self: *Interp, n: *Node, global: bool) Err!Val {
        try self.needArgs(n, if (global) "gsub" else "sub", 2, 3);
        const rx = try self.rxFromNode(n.list[0]);
        const repl = self.tmp().dupe(u8, try self.argStr(n, 1)) catch @panic("oom");
        var target_ref: ?LRef = null;
        var s: []const u8 = undefined;
        if (n.list.len == 3) {
            var t = n.list[2];
            while (t.tag == .group) t = t.a.?;
            if (Parser.isLvalue(t)) {
                target_ref = try self.lref(t);
                s = self.toStr(try self.lload(target_ref.?));
            } else s = self.toStr(try self.eval(t));
        } else {
            target_ref = .{ .fld = 0 };
            s = self.getRecord();
        }
        s = self.tmp().dupe(u8, s) catch @panic("oom");
        const z = self.zcopy(s);
        var out = u.Vec(u8).init(self.tmp());
        var pm: [10]c.regmatch_t = undefined;
        var pos: usize = 0;
        var copied: usize = 0;
        var count: usize = 0;
        var prev_end: ?usize = null;
        while (pos <= s.len) {
            // zcopy's buffer is clobbered by nested regex calls only via expandRepl (which does none)
            if (!self.rxFindZ(rx, z, s.len, pos, &pm)) break;
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (me == ms and prev_end != null and prev_end.? == ms) {
                pos = ms + 1;
                prev_end = null;
                continue;
            }
            out.pushSlice(s[copied..ms]);
            self.expandRepl(&out, repl, s, &pm, false);
            copied = me;
            count += 1;
            if (!global) break;
            if (me == ms) {
                pos = ms + 1;
                prev_end = null;
            } else {
                pos = me;
                prev_end = me;
            }
        }
        if (count > 0) {
            out.pushSlice(s[copied..]);
            if (target_ref) |r| try self.lstore(r, Val.str(out.items));
        }
        return Val.num(@floatFromInt(count));
    }
    fn biGensub(self: *Interp, n: *Node) Err!Val {
        try self.needArgs(n, "gensub", 3, 4);
        const rx = try self.rxFromNode(n.list[0]);
        const repl = self.tmp().dupe(u8, try self.argStr(n, 1)) catch @panic("oom");
        const how = try self.argStr(n, 2);
        var global = false;
        var which: usize = 1;
        if (how.len > 0 and (how[0] == 'g' or how[0] == 'G')) global = true else {
            const hv = strToNum(how);
            which = if (hv >= 1) @intFromFloat(hv) else 1;
        }
        const s = self.tmp().dupe(u8, if (n.list.len == 4) try self.argStr(n, 3) else self.getRecord()) catch @panic("oom");
        const z = self.zcopy(s);
        var out = u.Vec(u8).init(self.tmp());
        var pm: [10]c.regmatch_t = undefined;
        var pos: usize = 0;
        var copied: usize = 0;
        var seen: usize = 0;
        var prev_end: ?usize = null;
        while (pos <= s.len) {
            if (!self.rxFindZ(rx, z, s.len, pos, &pm)) break;
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            if (me == ms and prev_end != null and prev_end.? == ms) {
                pos = ms + 1;
                prev_end = null;
                continue;
            }
            seen += 1;
            if (global or seen == which) {
                out.pushSlice(s[copied..ms]);
                self.expandRepl(&out, repl, s, &pm, true);
                copied = me;
                if (!global) break;
            }
            if (me == ms) {
                pos = ms + 1;
                prev_end = null;
            } else {
                pos = me;
                prev_end = me;
            }
        }
        out.pushSlice(s[copied..]);
        return Val.str(out.items);
    }
    fn biMatch(self: *Interp, n: *Node) Err!Val {
        try self.needArgs(n, "match", 2, 3);
        const s = self.tmp().dupe(u8, try self.argStr(n, 0)) catch @panic("oom");
        const rx = try self.rxFromNode(n.list[1]);
        const z = self.zcopy(s);
        var pm: [10]c.regmatch_t = undefined;
        var start: f64 = 0;
        var length: f64 = -1;
        const found = self.rxFindZ(rx, z, s.len, 0, &pm);
        if (found) {
            const ms: usize = @intCast(pm[0].rm_so);
            const me: usize = @intCast(pm[0].rm_eo);
            start = @floatFromInt(self.charCount(s[0..ms]) + 1);
            length = @floatFromInt(self.charCount(s[ms..me]));
        }
        try self.storeG(SLOT_RSTART, Val.num(start));
        try self.storeG(SLOT_RLENGTH, Val.num(length));
        if (n.list.len == 3) {
            const arr = try self.arrayOf(n.list[2]);
            self.clearArray(arr);
            if (found) {
                var kb: [48]u8 = undefined;
                for (pm[0..@min(10, rx.nsub + 1)], 0..) |m, i| {
                    if (m.rm_so < 0) continue;
                    const text = s[@intCast(m.rm_so)..@intCast(m.rm_eo)];
                    const key = u.bufPrint(&kb, "{d}", .{i}) catch "";
                    self.elemPtr(arr, key).* = self.persist(self.userInput(text));
                    const ks = u.bufPrint(&kb, "{d}{s}start", .{ i, self.subsep }) catch "";
                    self.elemPtr(arr, ks).* = Val.num(@floatFromInt(self.charCount(s[0..@intCast(m.rm_so)]) + 1));
                    const kl = u.bufPrint(&kb, "{d}{s}length", .{ i, self.subsep }) catch "";
                    self.elemPtr(arr, kl).* = Val.num(@floatFromInt(self.charCount(text)));
                }
            }
        }
        return Val.num(start);
    }
    fn biStrftime(self: *Interp, n: *Node) Err!Val {
        const fmt = if (n.list.len >= 1) try self.argStr(n, 0) else "%a %b %e %H:%M:%S %Z %Y";
        const ts: c.time_t = if (n.list.len >= 2) @intFromFloat(try self.argNum(n, 1)) else @intCast(u.nowSecs());
        const utc = n.list.len >= 3 and self.toBool(try self.eval(n.list[2]));
        var tm: c.struct_tm = undefined;
        if (utc) _ = c.gmtime_r(&ts, &tm) else _ = c.localtime_r(&ts, &tm);
        const z = u.zstr(fmt);
        defer A.free(z);
        var buf: [4096]u8 = undefined;
        const l = c.strftime(&buf, buf.len, z.ptr, &tm);
        return Val.str(self.tmp().dupe(u8, buf[0..l]) catch @panic("oom"));
    }
    fn biAsort(self: *Interp, n: *Node, by_index: bool) Err!Val {
                const src = try self.arrayOf(n.list[0]);
        const dst = if (n.list.len >= 2) try self.arrayOf(n.list[1]) else src;
        const count = src.map.count();
        const items = A.alloc(Pair, count) catch @panic("oom");
        defer A.free(items);
        for (src.map.keys(), src.map.values(), items) |k, v, *item| item.* = .{ .key = k, .val = v };
        const o: Order = if (n.list.len == 3) try self.orderNamed(try self.argStr(n, 2)) else .{ .by = if (by_index) .ind_str else .val_type };
        if (o.by == .func or o.by == .none) try self.sortPairs(o, items) else {
            const Ctx = struct {
                it: *Interp,
                o: Order,
                fn less(ctx: @This(), a: Pair, b: Pair) bool {
                    return (ctx.it.comparePairs(ctx.o, a, b) catch 0) < 0;
                }
            };
            u.sort(Pair, items, Ctx{ .it = self, .o = o }, Ctx.less);
        }
        // the source may be the destination, so make the new values first
        const vals = A.alloc(Val, count) catch @panic("oom");
        defer A.free(vals);
        for (items, vals) |p, *v| v.* = if (by_index) self.persist(Val.str(p.key)) else if (p.val.kind == .arr) Val.array(self.copyArray(p.val.sub())) else self.persist(p.val);
        self.clearArray(dst);
        var kb: [24]u8 = undefined;
        for (vals, 0..) |v, i| self.elemPtr(dst, u.bufPrint(&kb, "{d}", .{i + 1}) catch "").* = v;
        return Val.num(@floatFromInt(count));
    }

    // ---- random numbers: BSD/glibc random() TYPE_4 as used by gawk, for identical sequences
    fn srandom(self: *Interp, seed_in: u32) void {
        const deg = 63;
        var seed = seed_in;
        if (seed == 0) seed = 1;
        self.rng_state[0] = seed;
        var word: i64 = @intCast(@as(i32, @bitCast(seed)));
        for (1..deg) |i| {
            const hi = @divTrunc(word, 127773);
            const lo = @rem(word, 127773);
            word = 16807 * lo - 2836 * hi;
            if (word < 0) word += 2147483647;
            self.rng_state[i] = @bitCast(@as(i32, @intCast(word)));
        }
        self.rng_f = 1;
        self.rng_r = 0;
        self.rng_init = true;
        for (0..deg * 10) |_| _ = self.randomRaw();
    }
    fn randomRaw(self: *Interp) u32 {
        const deg = 63;
        self.rng_state[self.rng_f] +%= self.rng_state[self.rng_r];
        const result = (self.rng_state[self.rng_f] >> 1) & 0x7fffffff;
        self.rng_f += 1;
        if (self.rng_f >= deg) {
            self.rng_f = 0;
            self.rng_r += 1;
        } else {
            self.rng_r += 1;
            if (self.rng_r >= deg) self.rng_r = 0;
        }
        return result;
    }
    fn random(self: *Interp) f64 {
        if (!self.rng_init) self.srandom(1);
        const div: f64 = 2147483648.0;
        while (true) {
            const d1: f64 = @floatFromInt(self.randomRaw());
            const d2: f64 = @floatFromInt(self.randomRaw());
            var t = 0.5 + ((d1 / div + d2) / div);
            t -= 0.5;
            if (t != 1.0) return t;
        }
    }

    // ---- program execution
    fn runRules(self: *Interp, kind: RuleKind) Err!void {
        for (self.rules.items) |*r| if (r.kind == kind) {
            _ = self.exec(r.action.?) catch |e| switch (e) {
                error.NextFile => if (kind == .beginfile) return e else return self.fatal("`nextfile' used in a special rule", .{}),
                error.Next => return self.fatal("`next' used in a special rule", .{}),
                else => return e,
            };
        };
    }
    fn runMain(self: *Interp, has_main: bool) Err!void {
        _ = has_main;
        while (try self.nextMain(true)) |_| {
            for (self.rules.items) |*r| {
                if (r.kind != .main) continue;
                r.tested +%= 1;
                var go = false;
                if (r.p1 == null) go = true else if (r.p2 == null) go = try self.evalBool(r.p1.?) else {
                    if (!r.in_range) {
                        if (try self.evalBool(r.p1.?)) {
                            r.in_range = true;
                            go = true;
                            if (try self.evalBool(r.p2.?)) r.in_range = false;
                        }
                    } else {
                        go = true;
                        if (try self.evalBool(r.p2.?)) r.in_range = false;
                    }
                }
                if (!go) continue;
                r.ran +%= 1;
                if (r.action) |act| {
                    _ = self.exec(act) catch |e| switch (e) {
                        error.Next => break,
                        error.NextFile => {
                            try self.skipFile();
                            break;
                        },
                        else => return e,
                    };
                } else {
                    const rec = self.getRecord();
                    var out = u.Vec(u8).init(self.tmp());
                    out.pushSlice(rec);
                    out.pushSlice(self.ors);
                    self.write(self.stdout_fp, out.items);
                }
            }
            self.endCycle();
        }
    }
    fn closeAll(self: *Interp) void {
        for (self.outs.items) |o| {
            if (o.pipe) _ = c.pclose(o.fp) else _ = c.fclose(o.fp);
            if (o.buf.len > 0) A.free(o.buf);
        }
        self.outs.items.len = 0;
        for (self.ins.items) |i| if (i.reader.fp) |fp| {
            _ = c.pclose(fp);
        };
        self.ins.items.len = 0;
        for (self.cos.items) |*co| _ = closeCo(co, true, true);
        self.cos.items.len = 0;
        self.inplaceEnd();
        if (c.fflush(self.stdout_fp) != 0) {
            say("warning: error writing standard output: {s}\n", .{std.mem.sliceTo(c.strerror(std.c._errno().*), 0)});
            if (self.exit_code == 0) self.exit_code = 1;
        }
        _ = c.fflush(null);
    }
};

fn processEscapes(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out = u.Vec(u8).init(A);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            out.push(s[i]);
            i += 1;
            continue;
        }
        const e = s[i + 1];
        if (numericEscape(s, i + 1)) |ne| {
            out.push(ne.byte);
            i += 1 + ne.len;
            continue;
        }
        if (unicodeEscape(s, i + 1)) |ue| {
            out.pushSlice(ue.bytes[0..ue.n]);
            i += 1 + ue.len;
            continue;
        }
        if (simpleEscape(e)) |b| out.push(b) else if (e == '\\') out.push('\\') else {
            out.push(e);
        }
        i += 2;
    }
    return out.items;
}

/// A few bytes on the stack (flags of a conversion, a format for snprintf).
const Flags = struct {
    buf: []u8,
    len: usize = 0,
    fn push(self: *Flags, b: u8) void {
        // room is kept for the terminating zero; past that the bytes are dropped
        if (self.len + 1 < self.buf.len) {
            self.buf[self.len] = b;
            self.len += 1;
        }
    }
    fn items(self: *const Flags) []const u8 {
        return self.buf[0..self.len];
    }
    fn z(self: *Flags) [*:0]const u8 {
        self.buf[self.len] = 0;
        return @ptrCast(self.buf.ptr);
    }
};

/// snprintf straight into the end of `out`.
fn snpInto(out: *u.Vec(u8), spec: [*:0]const u8, v: anytype) void {
    out.reserve(64);
    const n = out.items.len;
    const room = out.cap - n;
    const len = c.snprintf(out.items.ptr + n, room, spec, v);
    if (len < 0) return;
    const l: usize = @intCast(len);
    if (l >= room) {
        out.reserve(l + 1);
        _ = c.snprintf(out.items.ptr + n, l + 1, spec, v);
    }
    out.items = out.items.ptr[0 .. n + l];
}

fn intText(buf: *[24]u8, v: i64) []const u8 {
    var m: u64 = @abs(v);
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + m % 10);
        m /= 10;
        if (m == 0) break;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..];
}

/// "%.<prec>f" exactly as printf rounds it (to nearest, ties to even, from the exact binary
/// value), for values small enough to scale in 128 bits; null for the rest.
fn fixedText(buf: *[40]u8, v: f64, prec: i64) ?[]const u8 {
    if (prec > 9 or !std.math.isFinite(v)) return null;
    const bits: u64 = @bitCast(v);
    const neg = bits >> 63 != 0;
    const exp_bits: i32 = @intCast(bits >> 52 & 0x7ff);
    var mant: u64 = bits & ((1 << 52) - 1);
    var e: i32 = undefined;
    if (exp_bits == 0) {
        e = -1074;
    } else {
        mant |= 1 << 52;
        e = exp_bits - 1075;
    }
    // value = mant * 2^e
    const p: u7 = @intCast(prec);
    const scale = std.math.pow(u64, 10, p);
    var q: u128 = undefined; // value * 10^prec, rounded
    if (e >= 0) {
        if (e > 10) return null; // 2^63 and up
        q = (@as(u128, mant) << @intCast(e)) * scale;
    } else {
        const k: u32 = @intCast(-e);
        const scaled = @as(u128, mant) * scale; // below 2^83
        if (k >= 100) {
            q = 0; // far under half a unit of the last place
        } else {
            const sh: u7 = @intCast(k);
            q = scaled >> sh;
            const r = scaled & ((@as(u128, 1) << sh) - 1);
            const half = @as(u128, 1) << (sh - 1);
            if (r > half or (r == half and q & 1 == 1)) q += 1;
        }
    }
    const whole: u64 = @intCast(q / scale);
    var frac: u64 = @intCast(q % scale);
    var i: usize = buf.len;
    if (p > 0) {
        for (0..p) |_| {
            i -= 1;
            buf[i] = @intCast('0' + frac % 10);
            frac /= 10;
        }
        i -= 1;
        buf[i] = '.';
    }
    var w = whole;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + w % 10);
        w /= 10;
        if (w == 0) break;
    }
    if (neg) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..];
}

const help_text =
    "Usage: awk [POSIX or GNU style options] -f progfile [--] file ...\n" ++
    "Usage: awk [POSIX or GNU style options] [--] 'program' file ...\n" ++
    "POSIX options:\t\tGNU long options: (standard)\n" ++
    "\t-f progfile\t\t--file=progfile\n" ++
    "\t-F fs\t\t\t--field-separator=fs\n" ++
    "\t-v var=val\t\t--assign=var=val\n" ++
    "Short options:\t\tGNU long options: (extensions)\n" ++
    "\t-b\t\t\t--characters-as-bytes\n" ++
    "\t-c\t\t\t--traditional\n" ++
    "\t-C\t\t\t--copyright\n" ++
    "\t-d[file]\t\t--dump-variables[=file]\n" ++
    "\t-e 'program-text'\t--source='program-text'\n" ++
    "\t-E file\t\t\t--exec=file\n" ++
    "\t-g\t\t\t--gen-pot\n" ++
    "\t-h\t\t\t--help\n" ++
    "\t-i includefile\t\t--include=includefile\n" ++
    "\t-k\t\t\t--csv\n" ++
    "\t-l library\t\t--load=library\n" ++
    "\t-L[fatal|invalid|no-ext]\t--lint[=fatal|invalid|no-ext]\n" ++
    "\t-M\t\t\t--bignum\n" ++
    "\t-N\t\t\t--use-lc-numeric\n" ++
    "\t-n\t\t\t--non-decimal-data\n" ++
    "\t-o[file]\t\t--pretty-print[=file]\n" ++
    "\t-O\t\t\t--optimize\n" ++
    "\t-p[file]\t\t--profile[=file]\n" ++
    "\t-P\t\t\t--posix\n" ++
    "\t-r\t\t\t--re-interval\n" ++
    "\t-s\t\t\t--no-optimize\n" ++
    "\t-S\t\t\t--sandbox\n" ++
    "\t-t\t\t\t--lint-old\n" ++
    "\t-V\t\t\t--version\n" ++
    "\n" ++
    "awk is a pattern scanning and processing language.\n" ++
    "By default it reads standard input and writes standard output.\n" ++
    "\n" ++
    "Examples:\n" ++
    "\tawk '{ sum += $1 }; END { print sum }' file\n" ++
    "\tawk -F: '{ print $1 }' /etc/passwd\n";
const Source = struct { path: []const u8, data: []const u8 };
/// A program file: as it is named, along AWKPATH, with ".awk" added, or one that is built in.
fn findSource(name: []const u8) ?Source {
    const tries = [_][]const u8{ name, u.allocPrint(A, "{s}.awk", .{name}) catch return null };
    if (std.mem.eql(u8, name, "-") or std.mem.eql(u8, name, "/dev/stdin")) return .{ .path = name, .data = @import("input.zig").read("-", false) orelse return null };
    for (tries) |t| {
        if (std.mem.indexOfScalar(u8, t, '/') != null) {
            if (readSource(t)) |d| return .{ .path = t, .data = d };
            continue;
        }
        var it = std.mem.splitScalar(u8, u.getEnv("AWKPATH") orelse ".:/usr/share/awk", ':');
        while (it.next()) |dir| {
            const path = if (dir.len == 0 or std.mem.eql(u8, dir, ".")) t else u.allocPrint(A, "{s}/{s}", .{ dir, t }) catch return null;
            if (readSource(path)) |d| return .{ .path = path, .data = d };
        }
    }
    for (@import("awklib.zig").files) |f| if (std.mem.eql(u8, f[0], name) or std.mem.eql(u8, f[0], if (std.mem.endsWith(u8, name, ".awk")) name[0 .. name.len - 4] else name)) return .{ .path = tries[1], .data = f[1] };
    return null;
}
fn readSource(path: []const u8) ?[]const u8 {
    const fd, _ = Interp.openRead(path);
    if (fd < 0) return null;
    defer _ = linux.close(fd);
    var r = Reader{ .fd = fd };
    while (r.fill()) {}
    return r.buf[r.start..r.end];
}
fn writeTo(name: []const u8, data: []const u8) void {
    const z = u.zstr(name);
    const to_stdout = std.mem.eql(u8, name, "-") or std.mem.eql(u8, name, "/dev/stdout");
    const fp = if (to_stdout) c.fdopen(c.dup(1), "w") else if (std.mem.eql(u8, name, "/dev/stderr")) c.fdopen(c.dup(2), "w") else c.fopen(z.ptr, "w");
    if (fp == null) {
        say("warning: cannot open `{s}' for writing: {s}\n", .{ name, std.mem.sliceTo(c.strerror(std.c._errno().*), 0) });
        return;
    }
    _ = c.fwrite(data.ptr, 1, data.len, fp);
    _ = c.fclose(fp);
}
/// --dump-variables
fn dumpVariables(it: *Interp, out: *u.Vec(u8)) void {
    var names = u.Vec([]const u8).init(A);
    var keys = it.gnames.keyIterator();
    while (keys.next()) |k| names.push(k.*);
    u.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |name| {
        const slot = it.gnames.get(name).?;
        out.pushSlice(name);
        out.pushSlice(": ");
        const cell: Cell = switch (slot) {
            SLOT_NF, SLOT_NR, SLOT_FNR => .{ .val = it.loadG(slot) catch .{} },
            else => it.globals[slot],
        };
        switch (cell) {
            .unset => out.pushSlice("untyped variable"),
            .arr => |a| out.pushSlice(u.allocPrint(A, "array, {d} elements", .{a.map.count()}) catch ""),
            .val => |v| switch (v.kind) {
                .uninit => out.pushSlice("untyped variable"),
                .num => out.pushSlice(it.toOut(v)),
                else => @import("awkfmt.zig").quote(out, v.s),
            },
        }
        out.push('\n');
    }
}

fn usage() u8 {
    u.err("usage: awk [-F fs][-v var=value][prog | -f progfile][file ...]\n");
    return 1;
}

/// Deeply recursive awk functions need far more than the default 8 MiB stack:
/// raise the limit and re-exec once so the new limit shapes the stack mapping.
fn ensureBigStack() void {
    // Only functions recurse, so without one (or a program file that may hold one) the default
    // stack is plenty, and the second exec (most of the start-up time) is skipped.
    const needed = for (if (u.raw_argv.len > 1) u.raw_argv[1..] else &.{}) |p| {
        const a = std.mem.sliceTo(p, 0);
        if (std.mem.indexOf(u8, a, "func") != null) break true;
        if (a.len > 1 and a[0] == '-' and std.mem.indexOfAny(u8, a, "fEi") != null) break true;
        if (std.mem.indexOfScalar(u8, a, '@') != null) break true;
    } else false;
    if (!needed) return;
    const want: u64 = 1 << 30;
    var lim: linux.rlimit = undefined;
    if (!u.ok(linux.getrlimit(.STACK, &lim))) return;
    if (lim.cur >= want or lim.cur == std.math.maxInt(@TypeOf(lim.cur))) return;
    const target = @min(want, lim.max);
    if (target <= lim.cur) return;
    lim.cur = target;
    if (!u.ok(linux.setrlimit(.STACK, &lim))) return;
    var argv = u.Vec([:0]const u8).init(A);
    for (u.raw_argv) |p| argv.push(std.mem.sliceTo(p, 0));
    _ = linux.execve("/proc/self/exe", u.argvp(argv.items), u.envp(&.{}));
}

pub fn run(args: []const []const u8) u8 {
    ensureBigStack();
    var it = Interp{};
    it.stdout_fp = c.fdopen(1, "w") orelse return 2;
    it.stderr_fp = c.fdopen(2, "w") orelse return 2;
    _ = c.setvbuf(it.stderr_fp, null, c._IONBF, 0);
    it.interactive = c.isatty(1) != 0;
    if (!it.interactive) _ = c.setvbuf(it.stdout_fp, &stdout_buf, c._IOFBF, stdout_buf.len);
    var loc: []const u8 = "";
    var lc_num: []const u8 = "";
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |v| if (loc.len == 0) {
        loc = u.getEnv(v) orelse "";
    };
    for ([_][]const u8{ "LC_ALL", "LC_NUMERIC", "LANG" }) |v| if (lc_num.len == 0) {
        lc_num = u.getEnv(v) orelse "";
    };
    it.utf8 = std.ascii.indexOfIgnoreCase(loc, "utf-8") != null or std.ascii.indexOfIgnoreCase(loc, "utf8") != null;
    for ([_][]const u8{ "en_", "ja_", "zh_", "ko_" }) |l| if (std.mem.startsWith(u8, lc_num, l)) {
        it.thousands = true;
    };

    // predefine special variables
    for (special_names) |name| _ = it.globalSlot(name);
    var program = u.Vec(u8).init(A);
    var have_prog = false;
    var prog_file: []const u8 = "";
    var assigns = u.Vec([]const u8).init(A);
    var includes = u.Vec(u8).init(A);
    var fs_opt: ?[]const u8 = null;
    var csv = false;
    var gen_pot = false;
    var dump: ?[]const u8 = null;
    var pretty: ?[]const u8 = null;
    var profile: ?[]const u8 = null;
    const g = @import("getopt.zig");
    const opts = [_]g.Opt{
        .{ .name = "file", .key = 'f', .arg = .req },            .{ .name = "field-separator", .key = 'F', .arg = .req },
        .{ .name = "assign", .key = 'v', .arg = .req },          .{ .name = "characters-as-bytes", .key = 'b' },
        .{ .name = "traditional", .key = 'c' },                  .{ .name = "copyright", .key = 'C' },
        .{ .name = "dump-variables", .key = 'd', .arg = .opt },  .{ .name = "debug", .key = 'D', .arg = .opt },
        .{ .name = "source", .key = 'e', .arg = .req },          .{ .name = "exec", .key = 'E', .arg = .req },
        .{ .name = "gen-pot", .key = 'g' },                      .{ .name = "help", .key = 'h' },
        .{ .name = "include", .key = 'i', .arg = .req },         .{ .name = "trace", .key = 'I' },
        .{ .name = "csv", .key = 'k' },                          .{ .name = "load", .key = 'l', .arg = .req },
        .{ .name = "lint", .key = 'L', .arg = .opt },            .{ .name = "bignum", .key = 'M' },
        .{ .name = "use-lc-numeric", .key = 'N' },               .{ .name = "non-decimal-data", .key = 'n' },
        .{ .name = "pretty-print", .key = 'o', .arg = .opt },    .{ .name = "optimize", .key = 'O' },
        .{ .name = "profile", .key = 'p', .arg = .opt },         .{ .name = "posix", .key = 'P' },
        .{ .name = "re-interval", .key = 'r' },                  .{ .name = "no-optimize", .key = 's' },
        .{ .name = "sandbox", .key = 'S' },                      .{ .name = "lint-old", .key = 't' },
        .{ .name = "version", .key = 'V' },                      .{ .name = "usage", .key = 'h' },
        .{ .name = "compat", .key = 'c' },
        .{ .name = "persist", .key = 200, .arg = .opt },
    };
    var o = g.Parser.init(u.applet_name, args, &opts);
    o.stop_at_operand = true;
    o.no_hint = true;
    // -W name is an old way to write --name
    const argv2 = A.alloc([]const u8, args.len) catch return 2;
    var w: usize = 0;
    var ai: usize = 0;
    while (ai < args.len and args[ai].len > 1 and args[ai][0] == '-') : (ai += 1) {
        const split = std.mem.eql(u8, args[ai], "-W") and ai + 1 < args.len;
        if (!split and !std.mem.startsWith(u8, args[ai], "-W")) break;
        if (split) ai += 1;
        argv2[w] = u.allocPrint(A, "--{s}", .{if (split) args[ai] else args[ai][2..]}) catch return 2;
        w += 1;
    }
    for (args[ai..]) |a| {
        argv2[w] = a;
        w += 1;
    }
    o.args = argv2[0..w];
    while (o.next() catch {
        return usage();
    }) |item| {
        const v = item.val orelse "";
        switch (item.key) {
            'F' => fs_opt = v,
            'v' => assigns.push(v),
            'f', 'E' => {
                const f = findSource(v) orelse {
                    say("fatal: cannot open source file `{s}' for reading: No such file or directory\n", .{v});
                    return 2;
                };
                if (have_prog) program.push('\n');
                program.pushSlice(f.data);
                prog_file = if (have_prog) "" else v;
                have_prog = true;
                it.included.push(f.path);
                if (item.key == 'E') {
                    it.no_assign = true;
                    break;
                }
            },
            'e' => {
                if (have_prog) program.push('\n');
                program.pushSlice(v);
                have_prog = true;
                prog_file = "";
            },
            'i', 'l' => {
                // the same as a directive at the beginning of the program
                includes.pushSlice(if (item.key == 'i') "@include " else "@load ");
                @import("awkfmt.zig").quote(&includes, v);
                includes.push('\n');
            },
            'V' => {
                u.out("GNU Awk 5.3.2 compatible (cmdbox awk)\n");
                return 0;
            },
            'h' => {
                u.out(help_text);
                return 0;
            },
            'C' => {
                u.out("Copyright (C) 2026 Yuichiro Nakada / Project Berry Linux\nThis awk is part of cmdbox, under the Mozilla Public License, version 2.0.\n");
                return 0;
            },
            'b' => it.utf8 = false,
            'c', 'P' => it.posix = true,
            'S' => it.sandbox = true,
            'n' => it.nondecimal = true,
            'M' => it.mp = true,
            'k' => csv = true,
            'g' => gen_pot = true,
            'd' => dump = item.val orelse "awkvars.out",
            'o' => pretty = item.val orelse "awkprof.out",
            'p' => profile = item.val orelse "awkprof.out",
            'D' => {
                say("the debugger is not supported\n", .{});
                return 1;
            },
            else => {}, // checks and optimizations that change nothing here
        }
    }
    var rest = o.rest();
    if (!have_prog) {
        if (rest.len == 0) {
            _ = usage();
            return 1;
        }
        program.pushSlice(rest[0]);
        rest = rest[1..];
    }
    const files = rest;

    it.growGlobals();
    for (assigns.items) |a| {
        // the precision matters for the constants of the program
        if (std.mem.startsWith(u8, a, "PREC=") or std.mem.startsWith(u8, a, "ROUNDMODE=")) _ = it.assignCmdline(a);
    }
    if (includes.items.len > 0) {
        var pre = Parser{ .it = &it, .src = includes.items };
        pre.parseProgram() catch return 1;
    }
    var parser = Parser{ .it = &it, .src = program.items, .file = prog_file };
    parser.parseProgram() catch return 1;
    it.growGlobals();
    if (gen_pot) {
        var out = u.Vec(u8).init(A);
        for (it.messages.items) |m| {
            out.pushSlice("msgid ");
            @import("awkfmt.zig").quote(&out, m[0]);
            if (m[1].len > 0) {
                out.pushSlice("\nmsgid_plural ");
                @import("awkfmt.zig").quote(&out, m[1]);
                out.pushSlice("\nmsgstr[0] \"\"\nmsgstr[1] \"\"\n\n");
            } else out.pushSlice("\nmsgstr \"\"\n\n");
        }
        u.out(out.items);
        return 0;
    }
    if (pretty) |f| {
        var out = u.Vec(u8).init(A);
        @import("awkfmt.zig").program(&it, &out, false, "");
        writeTo(f, out.items);
        return 0;
    }
    // function references must all be defined
    for (it.funcs.items) |f| if (!f.defined) {
        say("fatal: function `{s}' not defined\n", .{f.name});
        return 2;
    };
    for (it.rules.items) |r| if (r.kind == .beginfile) {
        it.has_beginfile = true;
    };

    // ARGV / ENVIRON
    const argv = A.create(Array) catch return 2;
    argv.* = .{};
    it.globals[SLOT_ARGV] = .{ .arr = argv };
    it.elemPtr(argv, "0").* = it.persist(Val.str(u.applet_name));
    for (files, 0..) |f, k| {
        var kb: [24]u8 = undefined;
        it.elemPtr(argv, u.bufPrint(&kb, "{d}", .{k + 1}) catch "").* = it.persist(it.userInput(f));
    }
    it.globals[SLOT_ARGC] = .{ .val = Val.num(@floatFromInt(files.len + 1)) };
    const env = A.create(Array) catch return 2;
    env.* = .{};
    it.globals[SLOT_ENVIRON] = .{ .arr = env };
    for (u.raw_env) |kv| {
        const e = kv orelse continue;
        const s = std.mem.sliceTo(e, 0);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        it.elemPtr(env, s[0..eq]).* = it.persist(mkStrnum(s[eq + 1 ..]));
    }
    const init_strs = [_]struct { usize, []const u8 }{
        .{ SLOT_FS, " " },    .{ SLOT_OFS, " " },      .{ SLOT_ORS, "\n" },       .{ SLOT_RS, "\n" },
        .{ SLOT_SUBSEP, "\x1c" }, .{ SLOT_CONVFMT, "%.6g" }, .{ SLOT_OFMT, "%.6g" }, .{ SLOT_FILENAME, "" },
        .{ SLOT_RT, "" },     .{ SLOT_FPAT, "[^[:space:]]+" }, .{ SLOT_FIELDWIDTHS, "" }, .{ SLOT_ROUNDMODE, "N" },
        .{ SLOT_ERRNO, "" },  .{ SLOT_TEXTDOMAIN, "messages" },
    };
    for (init_strs) |e| it.globals[e[0]] = .{ .val = it.persist(Val.str(e[1])) };
    it.globals[SLOT_RSTART] = .{ .val = Val.num(0) };
    it.globals[SLOT_RLENGTH] = .{ .val = Val.num(-1) };
    for ([_]usize{ SLOT_IGNORECASE, SLOT_LINT, SLOT_BINMODE, SLOT_ARGIND }) |k| it.globals[k] = .{ .val = Val.num(0) };
    it.globals[SLOT_PREC] = .{ .val = Val.num(53) };
    {
        const pi = Interp.newArray();
        it.globals[SLOT_PROCINFO] = .{ .arr = pi };
        const strs = [_]struct { []const u8, []const u8 }{ .{ "version", "5.3.2" }, .{ "platform", "posix" }, .{ "FS", "FS" }, .{ "strftime", "%a %b %e %H:%M:%S %Z %Y" } };
        for (strs) |e| it.elemPtr(pi, e[0]).* = it.persist(Val.str(e[1]));
        const nums = [_]struct { []const u8, f64 }{
            .{ "pid", @floatFromInt(linux.getpid()) },   .{ "ppid", @floatFromInt(linux.getppid()) },
            .{ "uid", @floatFromInt(linux.getuid()) },   .{ "euid", @floatFromInt(linux.geteuid()) },
            .{ "gid", @floatFromInt(linux.getgid()) },   .{ "egid", @floatFromInt(linux.getegid()) },
        };
        for (nums) |e| it.elemPtr(pi, e[0]).* = Val.num(e[1]);
        it.elemPtr(pi, "pgrpid").* = Val.num(@floatFromInt(c.getpgrp()));
        var groups: [256]c.gid_t = undefined;
        const ng = c.getgroups(groups.len, &groups);
        for (groups[0..@intCast(@max(ng, 0))], 1..) |gid, k| {
            var kb: [24]u8 = undefined;
            it.elemPtr(pi, u.bufPrint(&kb, "group{d}", .{k}) catch "").* = Val.num(@floatFromInt(gid));
        }
        const av = Interp.newArray();
        it.elemPtr(pi, "argv").* = Val.array(av);
        for (u.raw_argv, 0..) |a, k| {
            var kb: [24]u8 = undefined;
            it.elemPtr(av, u.bufPrint(&kb, "{d}", .{k}) catch "").* = it.persist(Val.str(std.mem.sliceTo(a, 0)));
        }
        if (it.mp) {
            it.elemPtr(pi, "prec_min").* = Val.num(1);
            it.elemPtr(pi, "prec_max").* = Val.num(9999999);
        }
        if (csv) {
            it.elemPtr(pi, "CSV").* = Val.num(1);
            it.mode = .csv;
        }
    }
    {
        // the names in SYMTAB and FUNCTAB; the values of SYMTAB are looked up when they are used
        const syms = Interp.newArray();
        const fns = Interp.newArray();
        var names = it.gnames.keyIterator();
        while (names.next()) |k| _ = it.elemPtr(syms, k.*);
        for (it.funcs.items) |f| it.elemPtr(fns, f.name).* = it.persist(Val.str(f.name));
        for (std.enums.values(B)) |b| it.elemPtr(fns, @tagName(b)).* = it.persist(Val.str(@tagName(b)));
        it.globals[SLOT_SYMTAB] = .{ .arr = syms };
        it.globals[SLOT_FUNCTAB] = .{ .arr = fns };
    }
    if (fs_opt) |f| {
        const v = processEscapes(f);
        it.storeG(SLOT_FS, Val.str(v)) catch {};
    }
    for (assigns.items) |a| if (!it.assignCmdline(a)) {
        say("fatal: `{s}' argument to `-v' not in `var=value' form\n", .{a});
        return 2;
    };

    var has_main = false;
    var has_end = false;
    for (it.rules.items) |r| {
        if (r.kind != .begin and r.kind != .end) has_main = true;
        if (r.kind == .end) has_end = true;
    }

    var fatal = false;
    var exited = false;
    it.runRules(.begin) catch |e| switch (e) {
        error.Exit => exited = true,
        else => fatal = true,
    };
    if (!fatal and !exited and (has_main or has_end)) {
        it.runMain(has_main) catch |e| switch (e) {
            error.Exit => exited = true,
            else => fatal = true,
        };
    }
    if (fatal) it.inplaceAbort() else {
        it.inplaceEnd();
        it.in_end = true;
        it.runRules(.end) catch |e| switch (e) {
            error.Exit => {},
            else => fatal = true,
        };
    }
    it.closeAll();
    if (dump) |f| {
        var out = u.Vec(u8).init(A);
        dumpVariables(&it, &out);
        writeTo(f, out.items);
    }
    if (profile) |f| {
        var out = u.Vec(u8).init(A);
        const now: c.time_t = @intCast(u.nowSecs());
        var tm: c.struct_tm = undefined;
        _ = c.localtime_r(&now, &tm);
        var b: [64]u8 = undefined;
        const l = c.strftime(&b, b.len, "%a %b %e %H:%M:%S %Y", &tm);
        @import("awkfmt.zig").program(&it, &out, true, b[0..l]);
        writeTo(f, out.items);
    }
    if (fatal) return 2;
    return it.exit_code;
}

