// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zsh.zig - what is different when the shell runs as zsh: options, parameters, arithmetic
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const Lex = @import("sh_zlex.zig");
const S = @import("sh.zig");
const G = @import("sh_glob.zig");
const C = @import("sh_zcmd.zig");
const X = @import("sh_zcomp.zig");
const L = @import("sh_zle.zig");
const c = @cImport({
    @cInclude("math.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
    @cInclude("pwd.h");
});
const Allocator = std.mem.Allocator;
const ShErr = S.ShErr;
const same = u.same;

pub const version = "5.9";

// ===================== options =====================
pub const Opt = enum {
    aliases, allexport, alwayslastprompt, alwaystoend, appendcreate, appendhistory, autocd, autocontinue, autolist, automenu,
    autonamedirs, autoparamkeys, autoparamslash, autopushd, autoremoveslash, autoresume, badpattern, banghist, bareglobqual,
    bashautolist, bashrematch, beep, bgnice, braceccl, bsdecho, caseglob, casematch, casepaths, cbases, cdablevars, cdsilent,
    chasedots, chaselinks, checkjobs, checkrunningjobs, clobber, clobberempty, combiningchars, completealiases, completeinword,
    continueonerror, correct, correctall, cprecedences, cshjunkiehistory, cshjunkieloops, cshjunkiequotes, cshnullcmd, cshnullglob,
    debugbeforecmd, dvorak, emacs, equals, errexit, errreturn, evallineno, exec, extendedglob, extendedhistory, flowcontrol,
    forcefloat, functionargzero, glob, globalexport, globalrcs, globassign, globcomplete, globdots, globstarshort, globsubst, hashcmds,
    hashdirs, hashexecutablesonly, hashlistall, histallowclobber, histbeep, histexpiredupsfirst, histfcntllock, histfindnodups,
    histignorealldups, histignoredups, histignorespace, histlexwords, histnofunctions, histnostore, histreduceblanks, histsavebycopy,
    histsavenodups, histsubstpattern, histverify, hup, ignorebraces, ignoreclosebraces, ignoreeof, incappendhistory,
    incappendhistorytime, interactive, interactivecomments, ksharrays, kshautoload, kshglob, kshoptionprint, kshtypeset,
    kshzerosubscript, listambiguous, listbeep, listpacked, listrowsfirst, listtypes, localloops, localoptions, localpatterns,
    localtraps, login, longlistjobs, magicequalsubst, mailwarning, markdirs, menucomplete, monitor, multibyte, multifuncdef, multios,
    nomatch, notify, nullglob, numericglobsort, octalzeroes, overstrike, pathdirs, pathscript, pipefail, posixaliases, posixargzero,
    posixbuiltins, posixcd, posixidentifiers, posixjobs, posixstrings, posixtraps, printeightbit, printexitvalue, privileged,
    promptbang, promptcr, promptpercent, promptsp, promptsubst, pushdignoredups, pushdminus, pushdsilent, pushdtohome, rcexpandparam,
    rcquotes, rcs, recexact, rematchpcre, restricted, rmstarsilent, rmstarwait, sharehistory, shfileexpansion, shglob, shinstdin,
    shnullcmd, shoptionletters, shortloops, shortrepeat, shwordsplit, singlecommand, singlelinezle, sourcetrace, sunkeyboardhack,
    transientrprompt, trapsasync, typesetsilent, typesettounset, unset, verbose, vi, warncreateglobal, warnnestedvar, xtrace, zle,
};
const by_default = [_]Opt{
    .aliases, .alwayslastprompt, .appendhistory, .autolist, .automenu, .autoparamkeys, .autoparamslash, .autoremoveslash, .badpattern,
    .banghist, .bareglobqual, .beep, .bgnice, .caseglob, .casematch, .checkjobs, .checkrunningjobs, .clobber, .debugbeforecmd,
    .equals, .evallineno, .exec, .flowcontrol, .functionargzero, .glob, .globalexport, .globalrcs, .hashcmds, .hashdirs, .hashlistall,
    .histbeep, .histsavebycopy, .hup, .listambiguous, .listbeep, .listtypes, .multibyte, .multifuncdef, .multios, .nomatch, .notify,
    .promptcr, .promptpercent, .promptsp, .rcs, .shortloops, .unset,
};
const opt_n = @typeInfo(Opt).@"enum".fields.len;
pub var on: [opt_n]bool = defaults();
fn defaults() [opt_n]bool {
    var r: [opt_n]bool = @splat(false);
    for (by_default) |o| r[@intFromEnum(o)] = true;
    return r;
}
pub fn isDefault(o: Opt) bool {
    return comptime_defaults[@intFromEnum(o)];
}
const comptime_defaults = defaults();
pub inline fn opt(o: Opt) bool {
    return on[@intFromEnum(o)];
}
/// Copies what the engine keeps in variables of its own.
pub fn syncOptions() void {
    S.opt_e = opt(.errexit);
    S.opt_u = !opt(.unset);
    S.opt_f = !opt(.glob);
    S.opt_x = opt(.xtrace);
    S.opt_v = opt(.verbose);
    S.opt_n = !opt(.exec);
    S.opt_C = !opt(.clobber);
    S.opt_a = opt(.allexport);
    S.opt_B = !opt(.ignorebraces);
    S.opt_pipefail = opt(.pipefail);
    S.opt_ignoreeof = opt(.ignoreeof);
    S.opt_m = opt(.monitor);
    S.opt_H = opt(.banghist) and S.interactive;
    S.sh_dotglob = opt(.globdots);
}
pub fn setOpt(o: Opt, value: bool) void {
    on[@intFromEnum(o)] = value;
    syncOptions();
}
const Named = struct { opt: Opt, value: bool };
/// NO_Glob_Dots and the like.
pub fn findOption(name: []const u8) ?Named {
    var buf: [40]u8 = undefined;
    var n: usize = 0;
    for (name) |ch| if (ch != '_') {
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(ch);
        n += 1;
    };
    var t: []const u8 = buf[0..n];
    // names that other shells use
    const others = [_]struct { []const u8, Named }{
        .{ "braceexpand", .{ .opt = .ignorebraces, .value = false } }, .{ "dotglob", .{ .opt = .globdots, .value = true } },
        .{ "hashall", .{ .opt = .hashcmds, .value = true } },          .{ "histappend", .{ .opt = .appendhistory, .value = true } },
        .{ "histexpand", .{ .opt = .banghist, .value = true } },       .{ "log", .{ .opt = .histnofunctions, .value = false } },
        .{ "mailwarn", .{ .opt = .mailwarning, .value = true } },      .{ "onecmd", .{ .opt = .singlecommand, .value = true } },
        .{ "physical", .{ .opt = .chaselinks, .value = true } },       .{ "promptvars", .{ .opt = .promptsubst, .value = true } },
        .{ "stdin", .{ .opt = .shinstdin, .value = true } },           .{ "trackall", .{ .opt = .hashcmds, .value = true } },
    };
    var value = true;
    for (0..2) |_| {
        if (std.meta.stringToEnum(Opt, t)) |o| return .{ .opt = o, .value = value };
        for (others) |x| if (same(x[0], t)) return .{ .opt = x[1].opt, .value = x[1].value == value };
        if (t.len < 3 or !std.mem.startsWith(u8, t, "no")) return null;
        t = t[2..];
        value = false;
    }
    return null;
}
const letters = [_]struct { u8, Opt, bool }{
    .{ '0', .correct, true },         .{ '1', .printexitvalue, true },  .{ '2', .badpattern, false }, .{ '3', .nomatch, false },
    .{ '4', .globdots, true },        .{ '5', .notify, true },          .{ '6', .bgnice, true },      .{ '7', .ignoreeof, true },
    .{ '8', .markdirs, true },        .{ '9', .autolist, true },        .{ 'B', .beep, false },       .{ 'C', .clobber, false },
    .{ 'D', .pushdtohome, true },     .{ 'E', .pushdsilent, true },     .{ 'F', .glob, false },       .{ 'G', .nullglob, true },
    .{ 'H', .rmstarsilent, true },    .{ 'I', .ignorebraces, true },    .{ 'J', .autocd, true },      .{ 'K', .banghist, false },
    .{ 'L', .sunkeyboardhack, true }, .{ 'M', .singlelinezle, true },   .{ 'N', .autopushd, true },   .{ 'O', .correctall, true },
    .{ 'P', .rcexpandparam, true },   .{ 'Q', .pathdirs, true },        .{ 'R', .longlistjobs, true }, .{ 'S', .recexact, true },
    .{ 'T', .cdablevars, true },      .{ 'U', .mailwarning, true },     .{ 'V', .promptcr, false },   .{ 'W', .autoresume, true },
    .{ 'X', .listtypes, true },       .{ 'Y', .menucomplete, true },    .{ 'Z', .zle, true },         .{ 'a', .allexport, true },
    .{ 'd', .globalrcs, false },      .{ 'e', .errexit, true },         .{ 'f', .rcs, false },        .{ 'g', .histignorespace, true },
    .{ 'h', .histignoredups, true },  .{ 'i', .interactive, true },     .{ 'k', .interactivecomments, true }, .{ 'l', .login, true },
    .{ 'm', .monitor, true },         .{ 'n', .exec, false },           .{ 'p', .privileged, true },  .{ 's', .shinstdin, true },
    .{ 't', .singlecommand, true },   .{ 'u', .unset, false },          .{ 'v', .verbose, true },     .{ 'w', .chaselinks, true },
    .{ 'x', .xtrace, true },          .{ 'y', .shwordsplit, true },
};
pub fn optionLetter(ch: u8) ?Named {
    for (letters) |l| if (l[0] == ch) return .{ .opt = l[1], .value = l[2] };
    return null;
}
/// $-
pub fn optionString(a: Allocator) []const u8 {
    var o = u.Vec(u8).init(a);
    for (letters) |l| if (opt(l[1]) == l[2]) o.push(l[0]);
    return o.items;
}
/// emulate zsh|sh|ksh|csh
pub fn emulate(mode: []const u8, all: bool) void {
    const keep = [_]Opt{ .interactive, .login, .shinstdin, .monitor, .zle, .rcs, .globalrcs, .privileged, .restricted, .emacs, .vi, .exec, .promptsp };
    const old = on;
    on = defaults();
    for (keep) |o| on[@intFromEnum(o)] = old[@intFromEnum(o)];
    if (!all) for ([_]Opt{ .xtrace, .verbose, .errexit, .allexport, .aliases, .banghist, .clobber, .pipefail, .localoptions, .localtraps }) |o| {
        on[@intFromEnum(o)] = old[@intFromEnum(o)];
    };
    emulation = "zsh";
    if (mode.len > 0 and (mode[0] == 's' or mode[0] == 'k' or mode[0] == 'b')) {
        emulation = if (mode[0] == 'k') "ksh" else "sh";
        for ([_]Opt{ .shwordsplit, .globsubst, .rmstarsilent, .interactivecomments, .octalzeroes, .shfileexpansion, .shnullcmd, .posixbuiltins, .appendcreate, .cprecedences, .kshoptionprint, .kshtypeset, .promptsubst, .shoptionletters, .posixidentifiers }) |o| on[@intFromEnum(o)] = true;
        for ([_]Opt{ .badpattern, .banghist, .bareglobqual, .equals, .functionargzero, .globalexport, .hup, .multios, .nomatch, .notify, .promptpercent, .shortloops, .multifuncdef }) |o| on[@intFromEnum(o)] = false;
        if (mode[0] == 'k') for ([_]Opt{ .ksharrays, .kshglob, .localoptions, .localtraps, .singlelinezle }) |o| {
            on[@intFromEnum(o)] = true;
        };
    }
    syncOptions();
}
pub var emulation: []const u8 = "zsh";

pub var csh_nomatch = false;

// ===================== values =====================
/// A parameter or what expansions made of it.
pub const Val = struct {
    set: bool = true,
    arr: bool = false,
    each: bool = false, // [@] or (@): stays a list inside of double quotes
    soft: bool = false, // split in quotes: empty parts in the middle are no words
    s: []const u8 = "",
    list: []const []const u8 = &.{},
    keys: ?[]const []const u8 = null, // of an associative array
    vals: ?[]const []const u8 = null, // what belongs to the keys that a search has found
    found: bool = false,
    by_name: bool = false, // ${(P)x} of an associative array

    fn str(s: []const u8) Val {
        return .{ .s = s };
    }
    fn of(list: []const []const u8) Val {
        return .{ .arr = true, .list = list };
    }
    fn empty(v: Val) bool {
        return if (v.arr) v.list.len == 0 else v.s.len == 0;
    }
};
const unset = Val{ .set = false };
/// A function, because `v = .{ .arr = true, .list = f(v) }` would change v before f sees it.
fn asList(each: bool, list: []const []const u8) Val {
    return .{ .arr = true, .each = each, .list = list };
}

pub fn joined(a: Allocator, v: Val) []const u8 {
    if (!v.arr) return v.s;
    return joinWith(a, v.list, ifsFirst());
}
pub fn joinWith(a: Allocator, list: []const []const u8, sep: []const u8) []const u8 {
    if (list.len == 1) return list[0];
    return std.mem.join(a, sep, list) catch @panic("oom");
}
fn ifsFirst() []const u8 {
    const set = S.getVar("IFS") orelse " ";
    return if (set.len == 0) "" else set[0..S.charLen(set, 0, S.isWide(set))];
}

/// An associative array with its keys in the order in which zsh keeps them (Src/hashtable.c).
/// Not needed for one element: `rest` is what follows the name.
fn inOrder(a: Allocator, name: []const u8, v: Val, rest: []const u8) Val {
    const keys = v.keys orelse return v;
    if (keys.len < 2 or keys.len != v.list.len or !S.vars.contains(S.resolveRef(name))) return v;
    if (rest.len > 1 and rest[0] == '[' and rest[1] != '(' and !std.mem.startsWith(u8, rest, "[@]") and !std.mem.startsWith(u8, rest, "[*]")) return v;
    const hashes = a.alloc(u32, keys.len) catch return v;
    const next = a.alloc(u32, keys.len) catch return v;
    for (keys, hashes) |k, *h| {
        h.* = 0;
        for (k) |ch| h.* = if (ch >= 0x83 and ch <= 0xa2) (h.* *% 33 +% 0x83) *% 33 +% (ch ^ 32) else h.* *% 33 +% ch;
    }
    const none = std.math.maxInt(u32);
    var size: usize = 17;
    var heads = a.alloc(u32, size) catch return v;
    @memset(heads, none);
    var count: usize = 0;
    for (0..keys.len) |k| {
        const at = hashes[k] % size;
        next[k] = heads[at];
        heads[at] = @intCast(k);
        count += 1;
        if (count < size * 2) continue;
        const old = heads;
        size *= 4;
        heads = a.alloc(u32, size) catch return v;
        @memset(heads, none);
        for (old) |first| {
            var n = first;
            while (n != none) {
                const after = next[n];
                const to = hashes[n] % size;
                next[n] = heads[to];
                heads[to] = n;
                n = after;
            }
        }
    }
    const l = a.alloc([]const u8, keys.len) catch return v;
    const ks = a.alloc([]const u8, keys.len) catch return v;
    var o: usize = 0;
    for (heads) |first| {
        var n = first;
        while (n != none) : (n = next[n]) {
            ks[o] = keys[n];
            l[o] = v.list[n];
            o += 1;
        }
    }
    var r = v;
    r.keys = ks;
    r.list = l;
    return r;
}

pub fn fetch(a: Allocator, name0: []const u8) Val {
    const name = S.resolveRef(name0);
    if (name.len == 1 and (name[0] == '@' or name[0] == '*') or same(name, "argv")) return .{ .arr = true, .each = name[0] == '@', .list = S.pos_args.items };
    if (X.stale and same(name, "compstate")) X.freshen();
    if (S.vars.get(name)) |v| {
        const ar = v.arr orelse return .str(v.val);
        return .{ .arr = true, .list = ar.vals.items, .keys = if (ar.assoc) ar.keys.items else null };
    }
    if (name.len > 3) if (C.special(a, name)) |v| return v;
    return .str(S.lookup(a, name) orelse return unset);
}

/// A subscript as text: like in double quotes, but quotes are ordinary characters.
/// The end of ${...} or $(...) if one starts at `i`.
fn substitution(a: Allocator, s: []const u8, i: usize) ?usize {
    if (s[i] != '$' or i + 1 >= s.len or s[i + 1] != '{' and s[i + 1] != '(') return null;
    return P.closing(a, s, i + 1, true);
}
fn keyText(a: Allocator, sub: []const u8) ShErr![]const u8 {
    if (std.mem.indexOfAny(u8, sub, "$`\\") == null) return sub;
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < sub.len) : (i += 1) {
        if (substitution(a, sub, i)) |end| {
            o.pushSlice(sub[i..end]);
            i = end - 1;
            continue;
        }
        if (sub[i] == '\\' and i + 1 < sub.len) {
            i += 1;
            // it stays, but for the characters that need it
            if (std.mem.indexOfScalar(u8, "[]", sub[i]) == null) o.pushSlice(if (std.mem.indexOfScalar(u8, "$`\\", sub[i]) != null) "\\" else "\\\\");
        }
        o.push(sub[i]);
    }
    return S.quotedOrFail(a, o.items);
}

/// The pattern of a[(r)...]: quotes are characters here, and what is in a parameter is a pattern too.
fn subPattern(a: Allocator, sub: []const u8) ShErr![]const u8 {
    if (std.mem.indexOfAny(u8, sub, "$`") == null and std.mem.indexOf(u8, sub, "\\\\") == null) return sub;
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < sub.len) : (i += 1) {
        if (substitution(a, sub, i)) |end| {
            o.pushSlice(sub[i..end]);
            i = end - 1;
            continue;
        }
        if (sub[i] == '\\' and i + 1 < sub.len) {
            i += 1;
            // \\\\ becomes \\ before it is a pattern
            o.pushSlice(switch (sub[i]) {
                '\\' => "\\",
                '$', '`' => "\\\\\\",
                else => "\\\\",
            });
        }
        o.push(sub[i]);
    }
    return S.quotedOrFail(a, o.items);
}

pub fn number(a: Allocator, text: []const u8) ShErr!i64 {
    return (try calc(a, try S.quotedOrFail(a, text))).int();
}

const SubFlags = struct {
    find: u8 = 0, // r R i I k K
    exact: bool = false,
    words: ?[]const u8 = null, // (w), (s:x:) and (f)
    n: i64 = 1,
    begin: ?i64 = null,

    fn parse(a: Allocator, sub: *[]const u8) ShErr!SubFlags {
        var f = SubFlags{};
        const s = sub.*;
        if (s.len < 2 or s[0] != '(') return f;
        var i: usize = 1;
        var print = false;
        while (i < s.len and s[i] != ')') : (i += 1) switch (s[i]) {
            'r', 'R', 'i', 'I', 'k', 'K' => f.find = s[i],
            'e' => f.exact = true,
            'w' => if (f.words == null) {
                f.words = "";
            },
            'f' => f.words = "\n",
            'p' => print = true,
            's', 'n', 'b' => {
                if (i + 1 >= s.len) return f;
                const e = std.mem.indexOfScalarPos(u8, s, i + 2, closer(s[i + 1])) orelse return f;
                const text = s[i + 2 .. e];
                switch (s[i]) {
                    's' => f.words = if (print) S.ansiText(a, text) else text,
                    'n' => f.n = try number(a, text),
                    else => f.begin = try number(a, text),
                }
                i = e;
            },
            else => return .{}, // an expression in parentheses
        };
        if (i >= s.len) return .{};
        sub.* = s[i + 1 ..];
        return f;
    }
};
fn closer(ch: u8) u8 {
    return switch (ch) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '<' => '>',
        else => ch,
    };
}
fn commaAt(s: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        '\\' => i += 1,
        ',' => if (depth == 0) return i,
        else => {},
    };
    return null;
}

/// Position (from 1) of the element that a pattern subscript finds; 0 or n + 1 if there is none.
fn search(a: Allocator, f: SubFlags, list: []const []const u8, text: []const u8) ShErr!i64 {
    const pat = if (f.exact) try keyText(a, text) else try subPattern(a, text);
    var p = if (f.exact) G.Pattern{ .root = undefined, .plain = pat, .caps = 0, .backrefs = false, .whole = false } else G.Pattern.init(a, pat);
    const n: i64 = @intCast(list.len);
    var left = f.n;
    const back = f.find == 'R' or f.find == 'I';
    var k: i64 = if (back) n else 1;
    if (f.begin) |b| k = if (b < 0) n + b + 1 else @max(b, 1);
    while (k >= 1 and k <= n) : (k += if (back) -1 else 1) if (p.matches(list[@intCast(k - 1)])) {
        left -= 1;
        if (left <= 0) return k;
    };
    return if (back) 0 else n + 1;
}
/// The same in a string: where a match starts, and where it ends.
fn searchText(a: Allocator, f: SubFlags, s: []const u8, text: []const u8, end: bool) ShErr!i64 {
    var p = G.Pattern.init(a, if (f.exact) try keyText(a, text) else try subPattern(a, text));
    const wide = S.isWide(s);
    const back = f.find == 'R' or f.find == 'I';
    var left = f.n;
    var k: usize = if (back) s.len else 0;
    if (f.begin) |b| {
        const n: i64 = @intCast(S.charCount(s));
        const from = if (b < 0) n + b + 1 else @max(b, 1);
        if (from < 1 or from > n + 1) return if (back) 0 else n + 1;
        k = offsetOf(s, from);
    }
    while (true) {
        if (S.charEdge(s, k, wide)) {
            var e = k;
            while (e <= s.len) : (e += 1) if (S.charEdge(s, e, wide) and p.matchesPart(s, k, e)) {
                left -= 1;
                if (left > 0) break;
                return @intCast(S.charCount(s[0..if (end) e else k]) + @intFromBool(!end));
            };
        }
        if (if (back) k == 0 else k >= s.len) break;
        if (back) k -= 1 else k += 1;
    }
    return if (back) 0 else @intCast(S.charCount(s) + 1);
}

const Range = struct { lo: i64, hi: i64, one: bool, index: bool = false, before: bool = false };
/// The part that a subscript names, counted from 1.
fn range(a: Allocator, v: Val, sub: []const u8) ShErr!Range {
    const comma = commaAt(sub);
    var text = sub[0..(comma orelse sub.len)];
    const n: i64 = @intCast(if (v.arr) v.list.len else S.charCount(v.s));
    const base: i64 = @intFromBool(opt(.ksharrays));
    var f = try SubFlags.parse(a, &text);
    var r: Range = undefined;
    if (f.find != 0) {
        r = .{ .lo = if (v.arr) try search(a, f, v.list, text) else try searchText(a, f, v.s, text, false), .hi = 0, .one = comma == null, .index = f.find == 'i' or f.find == 'I' };
    } else {
        const x = try number(a, text);
        r = .{ .lo = if (x < 0) n + x + 1 else x + base, .hi = 0, .one = comma == null };
        // before the start
        if (x < 0 and r.lo < 1) {
            r.before = true;
            r.lo = if (r.one) 0 else 1;
        }
        if (x == 0 and base == 0 and !r.one) r.lo = 1;
    }
    r.hi = r.lo;
    if (comma) |k| {
        text = sub[k + 1 ..];
        f = try SubFlags.parse(a, &text);
        if (f.find != 0) {
            r.hi = if (v.arr) try search(a, f, v.list, text) else try searchText(a, f, v.s, text, true);
        } else {
            const y = try number(a, text);
            r.hi = if (y < 0) n + y + 1 else y + base;
        }
    }
    return r;
}
/// Byte offset of the character `n` (from 1); past the end: the length.
fn offsetOf(s: []const u8, n: i64) usize {
    if (n <= 1) return 0;
    const wide = S.isWide(s);
    if (!wide) return @min(s.len, @as(usize, @intCast(n - 1)));
    var at: usize = 0;
    var k: i64 = 1;
    while (k < n and at < s.len) : (k += 1) at += S.charLen(s, at, true);
    return at;
}

pub fn subscript(a: Allocator, v: Val, sub0: []const u8) ShErr!Val {
    var sub = sub0;
    if (sub.len == 0) return S.fatal(1, "bad substitution", .{});
    if (same(sub, "@") or same(sub, "*")) {
        var r = v;
        r.each = v.arr and sub[0] == '@';
        return r;
    }
    if (v.keys) |keys| if (v.arr or !v.set) {
        const f = try SubFlags.parse(a, &sub);
        if (f.find == 0) {
            const key = try keyText(a, sub);
            for (keys, v.list, 0..) |k, x, i| if (same(k, key)) return .{ .s = x, .keys = keys[i .. i + 1] };
            return .{ .set = false, .keys = &.{} };
        }
        const text = if (f.exact or f.find == 'k' or f.find == 'K') try keyText(a, sub) else try subPattern(a, sub);
        const by_key = f.find == 'i' or f.find == 'I' or f.find == 'k' or f.find == 'K';
        const as_key = f.find == 'i' or f.find == 'I';
        const all = f.find == 'R' or f.find == 'I' or f.find == 'K';
        var ks = u.Vec([]const u8).init(a);
        var xs = u.Vec([]const u8).init(a);
        var vs = u.Vec([]const u8).init(a);
        for (keys, v.list) |k, x| {
            const hit = if (f.exact) same(text, if (by_key) k else x) else if (f.find == 'k' or f.find == 'K') blk: {
                // here the keys are the patterns
                var p = G.Pattern.init(a, k);
                break :blk p.matches(text);
            } else blk: {
                var p = G.Pattern.init(a, text);
                break :blk p.matches(if (by_key) k else x);
            };
            if (!hit) continue;
            ks.push(k);
            xs.push(if (as_key) k else x);
            vs.push(x);
            if (!all) return .{ .s = xs.items[0], .keys = ks.items, .vals = vs.items, .found = true };
        }
        return if (all) .{ .arr = true, .list = xs.items, .keys = ks.items, .vals = vs.items } else .{ .set = false, .keys = &.{} };
    };
    if (!v.arr) {
        var text = sub;
        const f = try SubFlags.parse(a, &text);
        if (f.words) |sep| {
            const words = Val.of(if (sep.len == 0) splitBlank(a, v.s) else splitAt(a, v.s, sep, true));
            var inner = f;
            inner.words = null;
            if (f.find != 0) {
                const at = try search(a, inner, words.list, text);
                if (f.find == 'i' or f.find == 'I') {
                    // where the word begins
                    if (at < 1 or at > words.list.len) return .str("0");
                    const w = words.list[@intCast(at - 1)];
                    return .str(S.fmtU(a, S.charCount(v.s[0 .. @intFromPtr(w.ptr) - @intFromPtr(v.s.ptr)]) + 1));
                }
                return if (at >= 1 and at <= words.list.len) .str(words.list[@intCast(at - 1)]) else unset;
            }
            if (commaAt(text)) |k| {
                // from a word to a character
                const from = try number(a, text[0..k]);
                const at = if (from < 0) @as(i64, @intCast(words.list.len)) + from else from - 1;
                const lo = if (at < 0) 1 else if (at < words.list.len) S.charCount(v.s[0 .. @intFromPtr(words.list[@intCast(at)].ptr) - @intFromPtr(v.s.ptr)]) + 1 else S.charCount(v.s) + 1;
                return subscript(a, v, u.allocPrint(a, "{d},{s}", .{ lo, text[k + 1 ..] }) catch return error.OutOfMemory);
            }
            const w = try subscript(a, words, text);
            return .{ .s = joinWith(a, if (w.arr) w.list else &.{w.s}, if (sep.len == 0) " " else sep), .set = w.set };
        }
    }
    const r = try range(a, v, sub);
    if (r.index) return .{ .s = S.fmtU(a, if (opt(.ksharrays)) r.lo - 1 else r.lo), .set = v.set };
    if (v.arr) {
        const n: i64 = @intCast(v.list.len);
        if (r.one) return if (r.lo >= 1 and r.lo <= n) .str(v.list[@intCast(r.lo - 1)]) else .{ .set = false };
        const lo = @max(r.lo, 1);
        const hi = @min(r.hi, n);
        return .of(if (hi < lo) &.{} else v.list[@intCast(lo - 1)..@intCast(hi)]);
    }
    if (r.one and r.lo < 1) return .{ .set = v.set };
    const from = offsetOf(v.s, r.lo);
    const to = if (r.hi < 1) 0 else offsetOf(v.s, r.hi + 1);
    return .{ .s = if (to > from) v.s[from..to] else "", .set = v.set, .keys = v.keys };
}

pub fn splitBlank(a: Allocator, s: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    const ifs = S.Ifs.get();
    var at: usize = 0;
    while (at < s.len) {
        const from = at;
        var sep: usize = 0;
        while (at < s.len) : (at += if (ifs.wide) S.charLen(s, at, true) else 1) {
            sep = ifs.sepLen(s, at);
            if (sep > 0) break;
        }
        if (at > from or sep > 0 and !S.isBlank(s[at])) o.push(s[from..at]);
        at += sep;
    }
    return o.items;
}
/// "${=x}": blanks at the ends leave an empty word there.
fn splitQuoted(a: Allocator, s: []const u8, dq: bool) []const []const u8 {
    const l = splitBlank(a, s);
    if (!dq or l.len == 0) return l;
    const none = &[_][]const u8{""};
    return std.mem.concat(a, []const u8, &.{ if (S.isBlank(s[0])) none else &.{}, l, if (S.isBlank(s[s.len - 1])) none else &.{} }) catch l;
}
pub fn splitAt(a: Allocator, s: []const u8, sep: []const u8, drop: bool) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    if (sep.len == 0) {
        var at: usize = 0;
        const wide = S.isWide(s);
        while (at < s.len) {
            const n = S.charLen(s, at, wide);
            o.push(s[at..][0..n]);
            at += n;
        }
        return o.items;
    }
    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |x| if (!drop or x.len > 0) o.push(x);
    return o.items;
}

// ===================== ${...} =====================
const Flags = struct {
    each: bool = false,
    sort: u8 = 0, // o O
    fold: bool = false,
    numeric: bool = false,
    backwards: bool = false, // a: in the order of the array
    uniq: bool = false,
    join: ?[]const u8 = null,
    split: ?[]const u8 = null,
    case: u8 = 0,
    quote: u8 = 0,
    quote_as: u8 = 0,
    unquote: bool = false,
    indirect: bool = false,
    kind: bool = false,
    keys: bool = false,
    vals: bool = false,
    match: bool = false,
    substr: bool = false,
    pos_begin: bool = false,
    pos_end: bool = false,
    length: bool = false,
    nth: i64 = 1,
    visible: bool = false,
    eval: bool = false,
    prompt: u8 = 0,
    lex: bool = false,
    lex_mode: Lex.Mode = .{},
    live: bool = false, // (~): the texts of j and the like are patterns
    count: u8 = 0,
    code: bool = false,
    dirs: bool = false,
    escapes: bool = false,
    left: ?Pad = null,
    right: ?Pad = null,

    const Pad = struct { n: usize, fill: []const u8, once: []const u8 };

    /// (flags) at the start of ${...}: `s` begins after the "(".
    fn parse(a: Allocator, s: []const u8, end: *usize) ShErr!Flags {
        var f = Flags{};
        var i: usize = 0;
        var print = false;
        while (i < s.len and s[i] != ')') : (i += 1) {
            switch (s[i]) {
                '@' => f.each = true,
                'o', 'O' => f.sort = s[i],
                'i' => {
                    f.fold = true;
                    if (f.sort == 0) f.sort = 'o';
                },
                'n', '-' => {
                    f.numeric = true;
                    if (f.sort == 0) f.sort = 'o';
                },
                'a' => {
                    f.backwards = true;
                    if (f.sort == 0) f.sort = 'o';
                },
                'u' => f.uniq = true,
                'f' => f.split = "\n",
                '0' => f.split = "\x00",
                'F' => f.join = "\n",
                'U', 'L', 'C' => f.case = s[i],
                'q' => {
                    f.quote += 1;
                    if (i + 1 < s.len and (s[i + 1] == '-' or s[i + 1] == '+')) {
                        i += 1;
                        f.quote_as = s[i];
                    }
                },
                'b' => f.quote_as = 'b',
                'Q' => f.unquote = true,
                'P' => f.indirect = true,
                't' => f.kind = true,
                'k' => f.keys = true,
                'v' => f.vals = true,
                'M' => f.match = true,
                'S' => f.substr = true,
                'B' => f.pos_begin = true,
                'E' => f.pos_end = true,
                'N' => f.length = true,
                'R', 'A', 'X' => {},
                'V' => f.visible = true,
                'e' => f.eval = true,
                '%' => f.prompt += 1,
                'z' => f.lex = true,
                'c', 'w', 'W' => f.count = s[i],
                '#' => f.code = true,
                'D' => f.dirs = true,
                '~' => f.live = !f.live,
                'p' => print = true,
                's', 'j', 'I', 'g', 'Z', '_' => {
                    const text = try argument(a, s, &i, print) orelse return badFlags();
                    switch (s[i - text.raw]) {
                        's' => f.split = text.s,
                        'j' => f.join = text.s,
                        'I' => f.nth = try number(a, text.s),
                        'g' => f.escapes = true,
                        'Z' => {
                            f.lex = true;
                            for (text.s) |ch| switch (ch) {
                                'c' => f.lex_mode.comments = .keep,
                                'C' => f.lex_mode.comments = .strip,
                                'n' => f.lex_mode.newlines = false,
                                else => return badFlags(),
                            };
                        },
                        else => {},
                    }
                },
                'l', 'r' => {
                    const which = s[i];
                    const width = try argument(a, s, &i, false) orelse return badFlags();
                    const delim = s[i];
                    const open = s[i + 1 - width.raw];
                    var pad = Pad{ .n = @intCast(@max(try number(a, width.s), 0)), .fill = " ", .once = "" };
                    for ([_]*[]const u8{ &pad.fill, &pad.once }) |to| {
                        // l:expr::string1::string2:
                        if (i + 1 >= s.len or s[i + 1] != open) break;
                        const e = std.mem.indexOfScalarPos(u8, s, i + 2, delim) orelse return badFlags();
                        var text = s[i + 2 .. e];
                        if (print) text = try printText(a, text);
                        if (text.len > 0) to.* = text;
                        i = e;
                    }
                    if (which == 'l') f.left = pad else f.right = pad;
                },
                else => return badFlags(),
            }
        }
        if (i >= s.len) return badFlags();
        end.* = i + 1;
        return f;
    }
    fn badFlags() ShErr {
        return S.fatal(1, "error in flags", .{});
    }
    const Arg = struct { s: []const u8, raw: usize };
    /// The :text: after a flag; `i` moves to its last delimiter.
    fn argument(a: Allocator, s: []const u8, i: *usize, print: bool) ShErr!?Arg {
        const from = i.*;
        if (from + 1 >= s.len) return null;
        const e = std.mem.indexOfScalarPos(u8, s, from + 2, closer(s[from + 1])) orelse return null;
        const text = s[from + 2 .. e];
        i.* = e;
        return .{ .s = if (print) try printText(a, text) else text, .raw = e - from };
    }
    fn printText(a: Allocator, text: []const u8) ShErr![]const u8 {
        // (p) allows $name too
        if (text.len > 1 and text[0] == '$' and nameEnd(text, 1) == text.len) {
            const v = fetch(a, text[1..]);
            if (v.set) return joined(a, v);
        }
        return S.ansiText(a, text);
    }
};

fn isParamChar(ch: u8) bool {
    return S.isNameChar(ch) or std.mem.indexOfScalar(u8, "@*#?$!-", ch) != null;
}
fn nameEnd(s: []const u8, from: usize) usize {
    if (from >= s.len) return from;
    var i = from;
    if (std.ascii.isDigit(s[i])) {
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    } else if (S.isNameChar(s[i])) {
        while (i < s.len and S.isNameChar(s[i])) i += 1;
    } else if (std.mem.indexOfScalar(u8, "@*#?$!-", s[i]) != null) i += 1;
    return i;
}
/// The end of the [subscript] at `at`; null if it is not closed.
fn subEnd(s: []const u8, at: usize) ?usize {
    var depth: usize = 0;
    var i = at;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '[' => depth += 1,
        ']' => {
            depth -= 1;
            if (depth == 0) return i + 1;
        },
        '$' => if (i + 1 < s.len and (s[i + 1] == '{' or s[i + 1] == '(')) {
            i = S.skipQuotedRaw(s, i) - 1;
        },
        else => {},
    };
    return null;
}

const Result = struct { v: Val, glob: bool = false, cross: bool = false };

var keep_list = false; // the next ${ } is inside of another one
/// What is inside of ${ }.
/// The parts of a value that has been split; in quotes they stay separate words.
fn splitValue(list: []const []const u8, each: bool, dq: bool) Val {
    if (list.len < 2) return .str(if (list.len == 1) list[0] else "");
    return .{ .arr = true, .list = list, .each = each or dq, .soft = dq and !each };
}
var one_word = false; // no splitting in the next one
pub fn braceValue(a: Allocator, body: []const u8, dq: bool) ShErr!Result {
    const inner = keep_list;
    keep_list = false;
    const single = one_word;
    one_word = false;
    var i: usize = 0;
    var f = Flags{};
    if (body.len > 0 and body[0] == '(') {
        var n: usize = 0;
        f = try Flags.parse(a, body[1..], &n);
        i = 1 + n;
    }
    var cross = opt(.rcexpandparam);
    var words = opt(.shwordsplit) and !dq;
    var glob = opt(.globsubst);
    var length = false;
    var plus = false;
    while (i < body.len) : (i += 1) {
        const next: u8 = if (i + 1 < body.len) body[i + 1] else 0;
        switch (body[i]) {
            '^', '=', '~' => {
                const twice = next == body[i];
                if (twice) i += 1;
                (switch (body[i]) {
                    '^' => &cross,
                    '=' => &words,
                    else => &glob,
                }).* = !twice;
            },
            '#' => if (!length and next != 0 and (S.isNameChar(next) or std.mem.indexOfScalar(u8, "@*?$!({\"^=~+", next) != null or next == '-' and i + 2 == body.len or next == '#' and i + 2 == body.len or next == ':' and i + 2 < body.len and std.mem.indexOfScalar(u8, "-+=", body[i + 2]) != null)) {
                length = true;
            } else break,
            '+' => if (next != 0 and (isParamChar(next) or next == '(')) {
                plus = true;
            } else break,
            else => break,
        }
    }
    // the parameter
    var v = unset;
    var name: []const u8 = "";
    var part: ?[]const u8 = null; // the subscript, for ${name[sub]:=word}
    var nested = false;
    if (i < body.len and (body[i] == '"' or body[i] == '$' and i + 1 < body.len and std.mem.indexOfScalar(u8, "{(", body[i + 1]) != null)) {
        const end = if (body[i] == '$' and body[i + 1] == '{') S.skipQuotedRawIn(body, i, dq) else S.skipQuotedRaw(body, i);
        nested = true;
        if (body[i] == '"') {
            v = try wordValue(a, body[i..end], false);
        } else if (body[i + 1] == '{') {
            keep_list = true;
            v = (try braceValue(a, body[i + 2 .. end - 1], dq and !f.each)).v;
            if (v.soft) {
                // what was split comes without its empty parts
                var o = u.Vec([]const u8).init(a);
                for (v.list) |x| if (x.len > 0) o.push(x);
                v = if (o.items.len > 1) .of(o.items) else .str(if (o.items.len == 1) o.items[0] else "");
            }
            // of ${(P)x} the one outside still sees the keys
            if (!v.by_name) {
                v.keys = null;
                v.vals = null;
            }
            v.by_name = false;
        } else {
            const text = try wordValue(a, body[i..end], true);
            v = if (dq) text else .of(splitBlank(a, text.s));
            if (v.arr and v.list.len == 1) v = .str(v.list[0]);
        }
        i = end;
    } else {
        const end = nameEnd(body, i);
        name = body[i..end];
        i = end;
        if (i + 1 < body.len and body[i] == '[' and std.mem.indexOfScalar(u8, "(@*]", body[i + 1]) == null and C.single(name)) {
            // one element: not all commands of $PATH for ${commands[ls]}
            const close = subEnd(body, i) orelse return S.badSubst();
            const key = try keyText(a, body[i + 1 .. close - 1]);
            part = body[i + 1 .. close - 1];
            i = close;
            v = if (C.element(a, name, key)) |x| .{ .s = x, .keys = a.dupe([]const u8, &.{key}) catch return error.OutOfMemory } else .{ .set = false, .keys = &.{} };
        } else if (name.len > 0) v = inOrder(a, name, fetch(a, name), body[i..]) else v = .{ .s = "", .set = false };
        if (name.len == 0 and i < body.len and std.mem.indexOfScalar(u8, ":-+=?", body[i]) == null) return S.badSubst();
    }
    if (opt(.ksharrays) and v.arr and v.keys == null and !nested and !length and !f.indirect and (i >= body.len or body[i] != '[') and !same(name, "@") and !same(name, "*")) v = if (v.list.len > 0) .str(v.list[0]) else .str("");
    if (f.kind and !nested and !f.indirect and (i >= body.len or body[i] != '[')) return .{ .v = .str(typeOf(a, name)) };
    if (!v.arr and nested and f.each and false) v.each = true;
    if (name.len > 0 and part == null and i < body.len and body[i] == '[') if (subEnd(body, i)) |end| {
        part = body[i + 1 .. end - 1];
    };
    while (i < body.len and body[i] == '[' and !(nested and f.indirect)) {
        const end = subEnd(body, i) orelse return S.badSubst();
        v = try subscript(a, v, body[i + 1 .. end - 1]);
        i = end;
    }
    if (f.indirect) {
        const text = joined(a, v);
        const end = nameEnd(text, 0);
        name = text[0..end];
        v = if (name.len == 0) unset else inOrder(a, name, fetch(a, name), text[end..]);
        v.by_name = v.keys != null and v.arr and !f.keys and !f.vals;
        if (f.kind) return .{ .v = .str(typeOf(a, name)) };
        var k = end;
        while (k < text.len and text[k] == '[') {
            const e = subEnd(text, k) orelse break;
            v = try subscript(a, v, text[k + 1 .. e - 1]);
            k = e;
        }
        while (i < body.len and body[i] == '[') {
            const e = subEnd(body, i) orelse return S.badSubst();
            v = try subscript(a, v, body[i + 1 .. e - 1]);
            i = e;
        }
    }
    if (plus) return .{ .v = .str(if (v.set) "1" else "0") };
    if (v.keys) |keys| if (f.keys or f.vals) {
        if (!v.arr) {
            if (f.keys and v.set) {
                if (!f.vals) v.s = keys[0] else if (v.found) v = .of(a.dupe([]const u8, &.{ keys[0], v.vals.?[0] }) catch return error.OutOfMemory);
            } else if (f.vals and v.vals != null and v.vals.?.len > 0) v.s = v.vals.?[0];
        } else if (f.keys and f.vals) {
            var both = u.Vec([]const u8).init(a);
            for (keys, v.vals orelse v.list) |k, x| {
                both.push(k);
                both.push(x);
            }
            v.list = both.items;
        } else v.list = if (f.keys) keys else v.vals orelse v.list;
    };
    if (f.each and v.arr) v.each = true;
    // inside of quotes a list becomes one word first
    if (dq and v.arr and !v.each and !length and !(inner and f.indirect)) v = .str(joinWith(a, v.list, f.join orelse ifsFirst()));

    const rest = body[i..];
    if (rest.len > 0) {
        const colon = rest[0] == ':';
        const op: u8 = if (!colon) rest[0] else if (rest.len > 1) rest[1] else 0;
        const word = rest[@min(rest.len, 1 + @as(usize, @intFromBool(colon)))..];
        const missing = !v.set or colon and v.empty();
        if (std.mem.indexOfScalar(u8, "-+=?", op) != null or colon and op == ':' and word.len > 0 and word[0] == '=') {
            switch (op) {
                '-' => if (missing) {
                    v = try wordValue(a, word, dq);
                },
                '+' => v = if (missing) .str("") else try wordValue(a, word, dq),
                '=', ':' => if (missing or op == ':') {
                    v = try wordValue(a, if (op == ':') word[1..] else word, dq);
                    if (name.len == 0) return S.badSubst();
                    if (part) |sub| {
                        if (!try setPart(a, name, sub, v, false)) return error.Abort;
                    } else if (!(if (v.arr) setList(a, name, v.list) else S.setVar(name, v.s))) return error.Abort;
                },
                else => if (missing) {
                    const text = joined(a, try wordValue(a, word, dq));
                    S.failed_hard = !S.interactive or S.in_subshell;
                    return S.fatal(1, "{s}: {s}", .{ name, if (text.len > 0) text else "parameter not set" });
                },
            }
        } else {
            if (!v.set and S.opt_u and !nested and name.len > 0 and !same(name, "@") and !same(name, "*")) return S.unbound(name);
            if (colon and (same(name, "@") or same(name, "*")) and std.mem.indexOfScalar(u8, "#/|^*ahAceglpqQrstuwWxPfF&", op) == null) {
                // ${@:n}: $0 counts too
                v.list = std.mem.concat(a, []const u8, &.{ &.{S.zeroName()}, v.list }) catch return error.OutOfMemory;
            }
            v = try operator(a, v, rest, f, dq);
        }
    } else if (!v.set and S.opt_u and !nested and name.len > 0 and !same(name, "@") and !same(name, "*")) return S.unbound(name);

    if (length) {
        const n: usize = switch (f.count) {
            'w', 'W' => blk: {
                var n: usize = 0;
                for (if (v.arr) v.list else @as([]const []const u8, &.{v.s})) |x| {
                    const sep = f.split orelse {
                        n += splitBlank(a, x).len;
                        continue;
                    };
                    // the separators, but with (w) not those after an empty part
                    const l = splitAt(a, x, sep, false);
                    n += 1;
                    for (l[0 .. l.len -| 1]) |y| n += @intFromBool(f.count == 'W' or y.len > 0);
                }
                break :blk n;
            },
            'c' => S.charCount(joinWith(a, if (v.arr) v.list else &.{v.s}, f.join orelse f.split orelse " ")),
            else => if (v.arr) v.list.len else S.charCount(v.s),
        };
        return .{ .v = .str(S.fmtU(a, n)) };
    }
    if (f.join) |sep| if (v.arr) {
        if (f.live) {
            // what comes from the list stays as it is
            const l = a.alloc([]const u8, v.list.len) catch return error.OutOfMemory;
            for (v.list, l) |x, *y| y.* = G.quotedText(a, x);
            v.list = l;
            glob = true;
        }
        v = .str(joinWith(a, v.list, sep));
    };
    const each = f.each or v.arr and v.each;
    if (single) {
        // an assignment and the like: nothing is split
        if ((f.split != null or words) and v.arr) v = .str(joinWith(a, v.list, ifsFirst()));
    } else if (f.split) |sep| {
        v = splitValue(splitAt(a, if (f.each and v.arr) joinWith(a, v.list, sep) else joined(a, v), sep, false), each, dq);
    } else if (words) v = splitValue(splitQuoted(a, joined(a, v), dq), each, dq);
    if (f.case != 0) v = try map(a, v, .{ .case = f.case });
    if (f.code) v = try map(a, v, .code);
    if (f.eval) v = try map(a, v, .eval);
    if (f.escapes) v = try map(a, v, .escapes);
    if (f.prompt > 0) v = try map(a, v, .{ .prompt = f.prompt > 1 });
    if (f.dirs) v = try map(a, v, .dirs);
    if (f.unquote) v = try map(a, v, .unquote);
    if (f.quote > 0 or f.quote_as != 0) v = try map(a, v, .{ .quote = .{ .n = f.quote, .as = f.quote_as } });
    if (f.lex) v = splitValue(Lex.words(a, joined(a, v), f.lex_mode), each, dq);
    if (f.visible) v = try map(a, v, .visible);
    if (v.arr and f.uniq) v.list = unique(a, v.list);
    if (v.arr and f.sort != 0) v.list = sorted(a, v.list, f);
    if (f.left != null or f.right != null) v = try map(a, v, .{ .pad = .{ f.left, f.right } });
    if (v.arr and !dq) {
        // no empty words outside of quotes
        const needed = for (v.list) |x| {
            if (x.len == 0) break true;
        } else false;
        if (needed) {
            var o = u.Vec([]const u8).init(a);
            for (v.list) |x| if (x.len > 0) o.push(x);
            v.list = o.items;
        }
    }
    return .{ .v = v, .glob = glob, .cross = cross };
}

/// A word that stands in ${name:-word}: a list if it has $array or $(...) in it.
fn wordValue(a: Allocator, word: []const u8, dq: bool) ShErr!Val {
    if (!dq and S.opt_B and std.mem.indexOfScalar(u8, word, '{') != null) {
        // ${:-{1..$n}}
        var alts = u.Vec([]const u8).init(a);
        S.braceExpand(a, try rangeEnds(a, word), &alts);
        if (alts.items.len > 1) {
            var o = u.Vec([]const u8).init(a);
            for (alts.items) |x| {
                const v = try oneValue(a, x, dq);
                if (v.arr) o.pushSlice(v.list) else o.push(v.s);
            }
            return .of(o.items);
        } else if (alts.items.len == 1) return oneValue(a, alts.items[0], dq);
    }
    return oneValue(a, word, dq);
}
fn oneValue(a: Allocator, word: []const u8, dq: bool) ShErr!Val {
    var e = S.Exp.init(a, !dq);
    e.in_brace = dq;
    try S.expandInto(&e, word, dq, false);
    e.finish();
    if (e.fields.items.len == 0) return .str("");
    if (e.fields.items.len == 1) return .str(e.fields.items[0].buf);
    var o = u.Vec([]const u8).init(a);
    for (e.fields.items) |x| o.push(x.buf);
    return .of(o.items);
}

const Op = union(enum) {
    case: u8,
    code,
    eval,
    escapes,
    prompt: bool, // with $ if the option promptsubst says so
    dirs,
    unquote,
    quote: struct { n: u8, as: u8 },
    visible,
    pad: [2]?Flags.Pad,
    strip: struct { p: *G.Pattern, end: bool, long: bool, f: Flags },
    replace: struct { p: *G.Pattern, with: []const u8, how: u8, all: bool, f: Flags },
    mods: []const u8,
};
fn map(a: Allocator, v: Val, op: Op) ShErr!Val {
    var r = v;
    if (!v.arr) {
        r.s = try apply(a, v.s, op);
        return r;
    }
    const list = a.alloc([]const u8, v.list.len) catch return error.OutOfMemory;
    for (v.list, list) |x, *y| y.* = try apply(a, x, op);
    r.list = list;
    return r;
}
fn apply(a: Allocator, s: []const u8, op: Op) ShErr![]const u8 {
    switch (op) {
        .case => |k| return switch (k) {
            'U' => S.caseChange(a, s, .upper, true, ""),
            'L' => S.caseChange(a, s, .lower, true, ""),
            else => blk: {
                const low = S.caseChange(a, s, .lower, true, "");
                var o = u.Vec(u8).init(a);
                var i: usize = 0;
                while (i < low.len) {
                    var e = i;
                    const word = std.ascii.isAlphanumeric(low[i]) or low[i] >= 0x80;
                    while (e < low.len and (std.ascii.isAlphanumeric(low[e]) or low[e] >= 0x80) == word) e += 1;
                    o.pushSlice(if (word) S.caseChange(a, low[i..e], .upper, false, "") else low[i..e]);
                    i = e;
                }
                break :blk o.items;
            },
        },
        .code => {
            const n = try number(a, s);
            var b: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(std.math.clamp(n, 0, 0x10ffff)), &b) catch return "";
            return a.dupe(u8, b[0..len]) catch error.OutOfMemory;
        },
        .eval => return joined(a, try wordValue(a, s, true)),
        .escapes => return S.ansiText(a, s),
        .prompt => |all| return if (all) C.unmarked(a, C.promptMarked(a, s)) else C.promptPlain(a, s),
        .dirs => return C.tildeName(a, s),
        .unquote => return unquoted(a, s),
        .quote => |q| return quoted(a, s, q.n, q.as),
        .visible => return C.visible(a, s),
        .pad => |p| return padded(a, s, p[0], p[1]),
        .strip => |x| return strip(a, s, x.p, x.end, x.long, x.f),
        .replace => |x| return replace(a, s, x.p, x.with, x.how, x.all, x.f),
        .mods => |m| return modifiers(a, s, m),
    }
}
fn padded(a: Allocator, s: []const u8, left: ?Flags.Pad, right: ?Flags.Pad) []const u8 {
    var o = u.Vec(u8).init(a);
    const n = S.charCount(s);
    if (left) |l| {
        if (n >= l.n and right == null) return s[offsetOf(s, @intCast(n - l.n + 1))..];
        // with both, each gets its half of the text
        const need = l.n -| if (right == null) n else n / 2;
        const once = if (need > 0) l.once[0..@min(l.once.len, need)] else "";
        fill(&o, l.fill, need - S.charCount(once), true);
        o.pushSlice(once);
    }
    if (right) |r| {
        if (left == null and n >= r.n) return s[0..offsetOf(s, @intCast(r.n + 1))];
        o.pushSlice(s);
        const need = r.n -| if (left == null) n else n - n / 2;
        const once = if (need > 0) r.once[0..@min(r.once.len, need)] else "";
        o.pushSlice(once);
        fill(&o, r.fill, need - S.charCount(once), false);
    } else o.pushSlice(s);
    return o.items;
}
fn fill(o: *u.Vec(u8), with: []const u8, n: usize, from_right: bool) void {
    const len = S.charCount(with);
    if (len == 0) return;
    for (0..n) |k| {
        const at = if (from_right) (len - (n - k) % len) % len else k % len;
        const from = offsetOf(with, @intCast(at + 1));
        o.pushSlice(with[from..offsetOf(with, @intCast(at + 2))]);
    }
}

pub fn unquoted(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) switch (s[i]) {
        '\\' => {
            if (i + 1 < s.len) o.push(s[i + 1]);
            i += 2;
        },
        '\'', '"' => {
            const q = s[i];
            i += 1;
            while (i < s.len and s[i] != q) : (i += 1) {
                if (q == '"' and s[i] == '\\' and i + 1 < s.len and std.mem.indexOfScalar(u8, "$`\"\\", s[i + 1]) != null) i += 1;
                o.push(s[i]);
            }
            i += 1;
        },
        '$' => {
            if (i + 1 < s.len and s[i + 1] == '\'') {
                const end = S.skipDollarQuote(s, i);
                o.pushSlice(S.ansiText(a, s[i + 2 .. @max(i + 2, end - 1)]));
                i = end;
            } else {
                o.push('$');
                i += 1;
            }
        },
        else => {
            o.push(s[i]);
            i += 1;
        },
    };
    return o.items;
}
const special_chars = " \t\n'\"\\|&;()<>!{}*[]?^$`~#=";
fn isSpecial(ch: u8) bool {
    return std.mem.indexOfScalar(u8, special_chars, ch) != null and (ch != '!' or S.interactive and opt(.banghist));
}
fn plainWord(s: []const u8) bool {
    for (s) |ch| if (isSpecial(ch)) return false;
    return s.len > 0;
}
/// One character: its bytes and whether it can be shown.
const Glyph = struct { len: usize, cp: ?u21, print: bool };
fn glyph(s: []const u8, at: usize) Glyph {
    const ch = s[at];
    if (ch < 128) return .{ .len = 1, .cp = ch, .print = ch >= ' ' and ch != 127 };
    const bad = Glyph{ .len = 1, .cp = null, .print = false };
    if (!S.isWide(s[at..])) return bad;
    const n = std.unicode.utf8ByteSequenceLength(ch) catch return bad;
    if (at + n > s.len) return bad;
    const cp = std.unicode.utf8Decode(s[at..][0..n]) catch return bad;
    return .{ .len = n, .cp = cp, .print = cp >= 0xa0 and cp != 0x2028 and cp != 0x2029 and cp & 0xfffe != 0xfffe and !(cp >= 0xfff9 and cp <= 0xfffb) };
}
/// Text with nothing in it that a terminal would not show: ^A and \M-^A, or \C-A and \M-\C-A for `quotable`.
pub fn nice(a: Allocator, s: []const u8, quotable: bool) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) {
        const g = glyph(s, i);
        defer i += g.len;
        if (g.print) {
            if (quotable and (s[i] == '\'' or s[i] == '\\')) o.push('\\');
            o.pushSlice(s[i..][0..g.len]);
            continue;
        }
        if (g.cp) |cp| if (cp >= 0x100) {
            if (cp >= 0x10000) o.pushSlice(u.allocPrint(a, "\\U{x:0>8}", .{cp}) catch "") else o.pushSlice(u.allocPrint(a, "\\u{x:0>4}", .{cp}) catch "");
            continue;
        };
        var ch: u8 = if (g.cp) |cp| @intCast(cp) else s[i];
        if (ch >= 128) {
            o.pushSlice("\\M-");
            ch &= 127;
        }
        switch (ch) {
            '\n' => o.pushSlice("\\n"),
            '\t' => o.pushSlice("\\t"),
            else => {
                if (ch < ' ' or ch == 127) o.pushSlice(if (quotable) "\\C-" else "^");
                o.push(if (ch < ' ') ch + 64 else if (ch == 127) '?' else ch);
            },
        }
    }
    return o.items;
}
/// How typeset, the trace and ${(q+)x} show a value.
fn quotedValue(a: Allocator, s: []const u8) []const u8 {
    if (s.len == 0) return "''";
    var i: usize = 0;
    while (i < s.len) {
        const g = glyph(s, i);
        if (!g.print) return std.mem.concat(a, u8, &.{ "$'", nice(a, s, true), "'" }) catch s;
        i += g.len;
    }
    if (plainWord(s)) return s;
    var o = u.Vec(u8).init(a);
    if (opt(.rcquotes)) {
        o.push('\'');
        for (s) |ch| o.pushSlice(if (ch == '\'') "''" else &.{ch});
        o.push('\'');
        return o.items;
    }
    // no empty pairs of quotes
    var inside = false;
    for (s) |ch| {
        if (inside == (ch == '\'')) {
            o.push('\'');
            inside = !inside;
        }
        if (ch == '\'') o.push('\\');
        o.push(ch);
    }
    if (inside) o.push('\'');
    return o.items;
}
pub fn quoted(a: Allocator, s: []const u8, level: u8, as: u8) []const u8 {
    if (as == '+') return quotedValue(a, s);
    var o = u.Vec(u8).init(a);
    if (s.len == 0 and (as == '-' or as != 'b' and level < 2)) return "''";
    if (as == '-') {
        // quotes only around what needs them
        var it = std.mem.splitScalar(u8, s, '\'');
        var first = true;
        while (it.next()) |part| {
            if (!first) o.pushSlice("\\'");
            first = false;
            const plain = for (part, @intFromPtr(part.ptr) - @intFromPtr(s.ptr)..) |ch, k| {
                if (isSpecial(ch) and (ch != '=' and ch != '~' or k == 0 or ch == '~' and opt(.extendedglob))) break false;
            } else true;
            if (plain) o.pushSlice(part) else {
                o.push('\'');
                o.pushSlice(part);
                o.push('\'');
            }
        }
        return o.items;
    }
    var i: usize = 0;
    switch (level) {
        0, 1 => {
            if (as == 'b') {
                for (s) |ch| {
                    if (std.mem.indexOfScalar(u8, "*?[]()|<>^~#\\", ch) != null) o.push('\\');
                    o.push(ch);
                }
                return o.items;
            }
            while (i < s.len) {
                const g = glyph(s, i);
                const ch = s[i];
                if (!g.print) {
                    for (s[i..][0..g.len], i..) |b, k| {
                        o.pushSlice("$'");
                        ansiChar(&o, b, s[k + 1 ..]);
                        o.push('\'');
                    }
                } else {
                    if (isSpecial(ch) and (ch != '=' and ch != '~' or i == 0 or ch == '~' and opt(.extendedglob))) o.push('\\');
                    o.pushSlice(s[i..][0..g.len]);
                }
                i += g.len;
            }
        },
        2 => return if (opt(.rcquotes)) std.mem.concat(a, u8, &.{ "'", std.mem.replaceOwned(u8, a, s, "'", "''") catch s, "'" }) catch s else S.quoteSingle(a, s),
        3 => {
            o.push('"');
            for (s) |ch| {
                if (std.mem.indexOfScalar(u8, "$`\"\\", ch) != null) o.push('\\');
                o.push(ch);
            }
            o.push('"');
        },
        else => {
            o.pushSlice("$'");
            while (i < s.len) {
                const g = glyph(s, i);
                if (g.print) {
                    if (s[i] == '\'' or s[i] == '\\' or s[i] == '!' and opt(.banghist)) o.push('\\');
                    o.pushSlice(s[i..][0..g.len]);
                } else for (s[i..][0..g.len], i..) |b, k| ansiChar(&o, b, s[k + 1 ..]);
                i += g.len;
            }
            o.push('\'');
        },
    }
    return o.items;
}
fn ansiChar(o: *u.Vec(u8), ch: u8, rest: []const u8) void {
    const names = "\x07a\x08b\tt\nn\x0bv\x0cf\rr\x1be";
    var k: usize = 0;
    o.push('\\');
    while (k < names.len) : (k += 2) if (names[k] == ch) {
        if (ch == 0x1b) break;
        return o.push(names[k + 1]);
    };
    if (ch == 0 and (rest.len == 0 or rest[0] < '0' or rest[0] > '7')) return o.push('0');
    u.putUint(o, ch, 8, 3, '0');
}

/// The words that the shell would see in a text.
pub fn lexWords(a: Allocator, s: []const u8) []const []const u8 {
    return Lex.words(a, s, .{});
}

fn unique(a: Allocator, list: []const []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    var seen: std.StringHashMapUnmanaged(void) = .{};
    for (list) |x| {
        const e = seen.getOrPut(a, x) catch return list;
        if (!e.found_existing) o.push(x);
    }
    return o.items;
}
fn sorted(a: Allocator, list0: []const []const u8, f: Flags) []const []const u8 {
    const list = a.dupe([]const u8, list0) catch return list0;
    if (f.backwards) {
        if (f.sort == 'O') std.mem.reverse([]const u8, list);
        return list;
    }
    u.sort([]const u8, list, f, struct {
        fn less(x: Flags, l: []const u8, r: []const u8) bool {
            var o: std.math.Order = .eq;
            if (x.numeric) o = G.compareNames(l, r, true) else if (x.fold) {
                // words that differ only in case stay in their order
                o = std.ascii.orderIgnoreCase(l, r);
                return if (x.sort == 'O') o == .gt else o == .lt;
            }
            if (o == .eq) o = std.mem.order(u8, l, r);
            return (o == .lt) != (x.sort == 'O') and o != .eq;
        }
    }.less);
    return list;
}

/// What follows the name: patterns, replacement, parts, modifiers.
/// In quotes a ' is a character of a pattern like any other, only $'...' is not.
fn quotedPattern(a: Allocator, w: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, w, '\'') == null) return w;
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < w.len) {
        const next: u8 = if (i + 1 < w.len) w[i + 1] else 0;
        var end = i + 1;
        if (w[i] == '\\') end = @min(i + 2, w.len) else if (w[i] == '$' and next == '\'') {
            end = i + 2;
            while (end < w.len and w[end] != '\'') end += if (w[end] == '\\') 2 else 1;
            end = @min(end + 1, w.len);
        } else if (w[i] == '$' and (next == '{' or next == '(') or w[i] == '"' or w[i] == '`') end = S.skipQuotedRawIn(w, i, w[i] == '$') else if (w[i] == '\'') o.push('\\');
        o.pushSlice(w[i..end]);
        i = end;
    }
    return o.items;
}

fn operator(a: Allocator, v: Val, rest0: []const u8, f: Flags, dq: bool) ShErr!Val {
    const rest = if (dq) quotedPattern(a, rest0) else rest0;
    switch (rest[0]) {
        '#', '%' => |ch| {
            const long = rest.len > 1 and rest[1] == ch;
            var p = G.Pattern.init(a, try S.patternFrom(a, rest[1 + @as(usize, @intFromBool(long)) ..], false));
            return map(a, v, .{ .strip = .{ .p = &p, .end = ch == '%', .long = long, .f = f } });
        },
        '/' => return replacing(a, v, rest[1..], f, false, dq),
        ':' => {},
        else => return S.badSubst(),
    }
    const w = rest[1..];
    if (w.len == 0) return S.badSubst();
    if (w[0] == '#') {
        // ${a:#pattern}, and ${a:##pattern} is the same
        var p = G.Pattern.init(a, try S.patternFrom(a, w[if (w.len > 1 and w[1] == '#') 2 else 1..], false));
        const tells = p.whole or p.backrefs;
        if (!v.arr) {
            const yes = p.matches(v.s);
            if (yes and tells) p.report(a, v.s, 0, v.s.len);
            return if (yes == f.match) v else .str("");
        }
        var o = u.Vec([]const u8).init(a);
        for (v.list) |x| {
            const yes = p.matches(x);
            if (yes and tells) p.report(a, x, 0, x.len);
            if (yes == f.match) o.push(x);
        }
        var r = v;
        r.list = o.items;
        return r;
    }
    if (w[0] == '/') return replacing(a, v, w[1..], f, true, dq);
    if (w[0] == '|' or w[0] == '*' and w.len > 1 and S.isNameChar(w[1])) {
        const other = fetch(a, w[1..]);
        var o = u.Vec([]const u8).init(a);
        for (if (v.arr) v.list else @as([]const []const u8, &.{v.s})) |x| {
            const there = for (other.list) |y| {
                if (same(x, y)) break true;
            } else false;
            if (there == (w[0] == '*')) o.push(x);
        }
        var r = v;
        r.arr = true;
        r.list = o.items;
        return r;
    }
    if (w[0] == '^') {
        const long = w.len > 1 and w[1] == '^';
        const other = fetch(a, w[if (long) 2 else 1..]);
        const l = if (v.arr) v.list else @as([]const []const u8, &.{v.s});
        const r = if (other.arr) other.list else @as([]const []const u8, &.{other.s});
        var o = u.Vec([]const u8).init(a);
        if (l.len > 0 and r.len > 0) for (0..if (long) @max(l.len, r.len) else @min(l.len, r.len)) |k| {
            o.push(l[k % l.len]);
            o.push(r[k % r.len]);
        };
        return .{ .arr = true, .each = v.each, .list = o.items };
    }
    if (std.mem.indexOfScalar(u8, "ahAceglpqQrstuwWxPfF&", w[0]) != null) return map(a, v, .{ .mods = rest });
    // ${name:offset:length}
    var depth: usize = 0;
    var cut: ?usize = null;
    var k: usize = 0;
    while (k < w.len) : (k += 1) switch (w[k]) {
        '(', '{', '[' => depth += 1,
        ')', '}', ']' => depth -|= 1,
        '?' => depth += 1,
        ':' => if (depth == 0) {
            cut = k;
            break;
        } else {
            depth -= 1;
        },
        else => {},
    };
    const n: i64 = @intCast(if (v.arr) v.list.len else S.charCount(v.s));
    var from = try number(a, w[0..(cut orelse w.len)]);
    if (from < 0) from = @max(n + from, 0);
    from = @min(from, n);
    var to = n;
    if (cut) |at| {
        const len = try number(a, w[at + 1 ..]);
        to = if (len < 0) @max(n + len, from) else @min(n, from +| len);
    }
    var r = v;
    if (v.arr) r.list = v.list[@intCast(from)..@intCast(to)] else r.s = v.s[offsetOf(v.s, from + 1)..offsetOf(v.s, to + 1)];
    return r;
}

fn strip(a: Allocator, s: []const u8, p: *G.Pattern, end: bool, long: bool, f: Flags) ShErr![]const u8 {
    const wide = S.isWide(s);
    var from: usize = 0;
    var to: usize = 0;
    const found = blk: {
        if (f.substr) {
            // (S): the first match from the start, or the last one from the end
            var k: usize = if (end) s.len + 1 else 0;
            while (if (end) k > 0 else k <= s.len) {
                const st = if (end) k - 1 else k;
                if (end) k -= 1 else k += 1;
                if (!S.charEdge(s, st, wide)) continue;
                if (p.matchEnd(s, st, st, long)) |e| {
                    from = st;
                    to = e;
                    break :blk true;
                }
            }
            break :blk false;
        }
        if (!end) {
            to = p.matchEnd(s, 0, 0, long) orelse break :blk false;
            break :blk true;
        }
        var k: usize = 0;
        while (k <= s.len) : (k += 1) {
            // how much of it: from none to all, or the other way round
            const n = if (long) s.len - k else k;
            from = if (end) s.len - n else 0;
            to = if (end) s.len else n;
            if (S.charEdge(s, if (end) from else to, wide) and p.matchesPart(s, from, to)) break :blk true;
        }
        break :blk false;
    };
    if (!found) return if (f.match) "" else if (f.pos_begin or f.pos_end or f.length) "0" else s;
    p.report(a, s, from, to);
    if (f.pos_begin) return S.fmtU(a, S.charCount(s[0..from]) + 1);
    if (f.pos_end) return S.fmtU(a, S.charCount(s[0..to]) + 1);
    if (f.length) return S.fmtU(a, S.charCount(s[from..to]));
    if (f.match) return s[from..to];
    return std.mem.concat(a, u8, &.{ s[0..from], s[to..] }) catch error.OutOfMemory;
}

fn replacing(a: Allocator, v: Val, rest: []const u8, f: Flags, whole: bool, dq: bool) ShErr!Val {
    var w = rest;
    var all = false;
    var how: u8 = if (whole) '=' else 0;
    if (!whole and w.len > 0 and w[0] == '/') {
        all = true;
        w = w[1..];
    }
    if (!whole and w.len > 1 and (w[0] == '#' or w[0] == '%')) {
        how = w[0];
        w = w[1..];
        if (how == '#' and w.len > 1 and w[0] == '%') {
            how = '=';
            w = w[1..];
        }
    }
    const slash = slashAt(w);
    var p = G.Pattern.init(a, try S.patternFrom(a, w[0..(slash orelse w.len)], false));
    const with = if (slash) |k| w[k + 1 ..] else "";
    // the new text may use $MATCH and $match, so it is expanded for every match then
    const later = p.whole or p.backrefs;
    const text = if (later) with else joined(a, try replacementText(a, with, dq));
    var ff = f;
    ff.eval = later;
    ff.each = dq;
    return map(a, v, .{ .replace = .{ .p = &p, .with = text, .how = how, .all = all, .f = ff } });
}
fn replacementText(a: Allocator, with: []const u8, dq: bool) ShErr!Val {
    // inside of quotes a backslash still hides the next character
    if (dq and std.mem.indexOfScalar(u8, with, '\\') != null) {
        var o = u.Vec(u8).init(a);
        var i: usize = 0;
        while (i < with.len) : (i += 1) {
            if (with[i] == '\\' and i + 1 < with.len and std.mem.indexOfScalar(u8, "$`\"\\", with[i + 1]) == null) {
                i += 1;
            } else if (with[i] == '\\' and i + 1 < with.len) {
                o.push('\\');
                i += 1;
            }
            o.push(with[i]);
        }
        return wordValue(a, o.items, true);
    }
    return wordValue(a, with, dq);
}
fn slashAt(w: []const u8) ?usize {
    var i: usize = 0;
    while (i < w.len) switch (w[i]) {
        '/' => return i,
        '\\' => i += 2,
        '\'', '"', '$', '`' => i = S.skipQuotedRaw(w, i),
        '[' => {
            // a slash in brackets does not count
            const e = std.mem.indexOfScalarPos(u8, w, @min(i + 2, w.len), ']');
            const sl = std.mem.indexOfScalarPos(u8, w, i, '/');
            i = if (e != null and sl != null and e.? > sl.? and std.mem.indexOfScalarPos(u8, w, e.?, '/') != null) e.? + 1 else i + 1;
        },
        else => i += 1,
    };
    return null;
}
fn replace(a: Allocator, s: []const u8, p: *G.Pattern, with: []const u8, how: u8, all: bool, f: Flags) ShErr![]const u8 {
    const wide = S.isWide(s);
    var o = u.Vec(u8).init(a);
    if (how == '=') {
        if (!p.matches(s)) return if (f.match) "" else s;
        return newText(a, s, p, with, 0, s.len, f);
    }
    if (how == '%') {
        for (0..s.len + 1) |from| if (S.charEdge(s, from, wide) and p.matchesPart(s, from, s.len)) {
            if (f.match) return newText(a, s, p, with, from, s.len, f);
            o.pushSlice(s[0..from]);
            o.pushSlice(try newText(a, s, p, with, from, s.len, f));
            return o.items;
        };
        return if (f.match) "" else s;
    }
    var at: usize = 0;
    var nth = f.nth;
    var any = false;
    while (at < s.len or at == 0 and s.len == 0 or how == '#' and at == 0) {
        var hit: ?usize = null;
        if (p.plain) |x| {
            if (x.len > 0 and std.mem.startsWith(u8, s[at..], x)) hit = at + x.len;
            if (x.len == 0 and how == '#') hit = at;
        } else if (f.substr) {
            hit = p.matchEnd(s, at, at + 1, false);
        } else hit = p.matchEnd(s, at, if (how == '#' or s.len == 0) at else at + 1, true);
        if (hit) |e| {
            nth -= 1;
            if (nth <= 0) {
                any = true;
                const new = try newText(a, s, p, with, at, e, f);
                if (f.match) return new;
                o.pushSlice(new);
                if (!all or how == '#' or e == at) {
                    at = e;
                    break;
                }
                at = e;
                continue;
            }
        }
        if (how == '#' or s.len == 0) break;
        const n = S.charLen(s, at, wide);
        o.pushSlice(s[at..][0..n]);
        at += n;
    }
    if (!any) return if (f.match) "" else s;
    o.pushSlice(s[at..]);
    return o.items;
}
fn newText(a: Allocator, s: []const u8, p: *G.Pattern, with: []const u8, from: usize, to: usize, f: Flags) ShErr![]const u8 {
    if (!f.eval) return with;
    p.report(a, s, from, to);
    return joined(a, try replacementText(a, with, f.each));
}

/// :h :t :r :e and the other modifiers, one after the other.
pub fn modifiers(a: Allocator, s0: []const u8, mods: []const u8) ShErr![]const u8 {
    var s = s0;
    var i: usize = 0;
    while (i < mods.len and mods[i] == ':') {
        i += 1;
        var all = false;
        while (i < mods.len and (mods[i] == 'g' or mods[i] == 'w' or mods[i] == 'f')) : (i += 1) all = mods[i] == 'g' or all;
        if (i >= mods.len) return S.badSubst();
        const ch = mods[i];
        i += 1;
        const from = i;
        if (ch == 'h' or ch == 't') while (i < mods.len and std.ascii.isDigit(mods[i])) : (i += 1) {};
        const n = std.fmt.parseInt(usize, mods[from..i], 10) catch 0;
        switch (ch) {
            'h' => s = head(s, n),
            't' => s = tail(s, n),
            'r', 'e' => {
                const base = u.basename(s);
                const dot = std.mem.lastIndexOfScalar(u8, base, '.');
                const at = s.len - base.len + (dot orelse base.len);
                const real = dot != null and dot.? > 0;
                s = if (ch == 'r') (if (real) s[0..at] else s) else if (real) s[at + 1 ..] else "";
            },
            'l' => s = S.caseChange(a, s, .lower, true, ""),
            'u' => s = S.caseChange(a, s, .upper, true, ""),
            'q' => s = quoted(a, s, 1, 0),
            'Q' => s = unquoted(a, s),
            'x' => s = quoted(a, s, 2, 0),
            'a', 'A', 'P' => s = C.absolute(a, s, ch != 'a'),
            'c' => if (S.findCmd(a, s, S.getVar("PATH") orelse "")) |p| {
                s = p;
            },
            '&' => s = try substitute(a, s, last_old, last_new, all),
            's' => {
                if (i >= mods.len) return S.badSubst();
                const d = mods[i];
                const m = std.mem.indexOfScalarPos(u8, mods, i + 1, d) orelse return S.badSubst();
                const e = std.mem.indexOfScalarPos(u8, mods, m + 1, d) orelse mods.len;
                last_old = u.alloc.dupe(u8, try S.quotedOrFail(a, mods[i + 1 .. m])) catch "";
                last_new = u.alloc.dupe(u8, try S.quotedOrFail(a, mods[m + 1 .. e])) catch "";
                i = @min(e + 1, mods.len);
                // :s/a/b/:G and a "g" at the end
                s = try substitute(a, s, last_old, last_new, all);
            },
            else => return S.fatal(1, "unrecognized modifier `{c}'", .{ch}),
        }
    }
    if (i < mods.len) return S.fatal(1, "unrecognized modifier", .{});
    return s;
}
var last_old: []const u8 = "";
var last_new: []const u8 = "";
fn substitute(a: Allocator, s: []const u8, old: []const u8, new: []const u8, all: bool) ShErr![]const u8 {
    if (old.len == 0) return s;
    if (all) return std.mem.replaceOwned(u8, a, s, old, new) catch error.OutOfMemory;
    const at = std.mem.indexOf(u8, s, old) orelse return s;
    return std.mem.concat(a, u8, &.{ s[0..at], new, s[at + old.len ..] }) catch error.OutOfMemory;
}
fn head(s: []const u8, n: usize) []const u8 {
    if (n > 0) {
        var i: usize = 0;
        var left = n;
        if (s.len > 0 and s[0] == '/') {
            left -= 1;
            while (i < s.len and s[i] == '/') i += 1;
            if (left == 0) return "/";
        }
        while (i < s.len) {
            while (i < s.len and s[i] != '/') i += 1;
            left -= 1;
            if (left == 0) return s[0..i];
            while (i < s.len and s[i] == '/') i += 1;
        }
        return s;
    }
    const t = std.mem.trimEnd(u8, s, "/");
    if (t.len == 0) return if (s.len > 0) "/" else ".";
    const at = std.mem.lastIndexOfScalar(u8, t, '/') orelse return ".";
    const h = std.mem.trimEnd(u8, t[0..at], "/");
    return if (h.len == 0) "/" else h;
}
fn tail(s: []const u8, n: usize) []const u8 {
    const t = std.mem.trimEnd(u8, s, "/");
    var i = t.len;
    var left = @max(n, 1);
    while (i > 0) : (i -= 1) if (t[i - 1] == '/') {
        left -= 1;
        if (left == 0) return t[i..];
        while (i > 1 and t[i - 2] == '/') i -= 1;
    };
    return t;
}

/// The parameters that zsh itself defines, and what ${(t)...} says about them.
pub const special_types = [_][2][]const u8{
    .{ "ARGC", "integer-readonly-special" },
    .{ "CDPATH", "scalar-tied-special" },
    .{ "COLUMNS", "integer-special" },
    .{ "EGID", "integer-special" },
    .{ "EUID", "integer-special" },
    .{ "FIGNORE", "scalar-tied-special" },
    .{ "FPATH", "scalar-tied-special" },
    .{ "FUNCNEST", "integer-special" },
    .{ "GID", "integer-special" },
    .{ "HISTCHARS", "scalar-special" },
    .{ "HISTCMD", "integer-readonly-special" },
    .{ "HISTSIZE", "integer-special" },
    .{ "HOME", "scalar-special" },
    .{ "IFS", "scalar-special" },
    .{ "KEYBOARD_HACK", "scalar-special" },
    .{ "LANG", "scalar-special" },
    .{ "LC_ALL", "scalar-special" },
    .{ "LC_COLLATE", "scalar-special" },
    .{ "LC_CTYPE", "scalar-special" },
    .{ "LC_MESSAGES", "scalar-special" },
    .{ "LC_NUMERIC", "scalar-special" },
    .{ "LC_TIME", "scalar-special" },
    .{ "LINENO", "integer-readonly-special" },
    .{ "LINES", "integer-special" },
    .{ "MAILPATH", "scalar-tied-special" },
    .{ "MANPATH", "scalar-tied-special" },
    .{ "MODULE_PATH", "scalar-tied-special" },
    .{ "NULLCMD", "scalar-special" },
    .{ "OPTARG", "scalar-special" },
    .{ "OPTIND", "integer-special" },
    .{ "PATH", "scalar-tied-special" },
    .{ "PPID", "integer-readonly-special" },
    .{ "PROMPT", "scalar-special" },
    .{ "PROMPT2", "scalar-special" },
    .{ "PROMPT3", "scalar-special" },
    .{ "PROMPT4", "scalar-special" },
    .{ "PS1", "scalar-special" },
    .{ "PS2", "scalar-special" },
    .{ "PS3", "scalar-special" },
    .{ "PS4", "scalar-special" },
    .{ "PSVAR", "scalar-tied-special" },
    .{ "RANDOM", "integer-special" },
    .{ "READNULLCMD", "scalar-special" },
    .{ "SAVEHIST", "integer-special" },
    .{ "SECONDS", "integer-special" },
    .{ "SHLVL", "integer-special" },
    .{ "SPROMPT", "scalar-special" },
    .{ "TERM", "scalar-special" },
    .{ "TRY_BLOCK_ERROR", "integer-special" },
    .{ "TRY_BLOCK_INTERRUPT", "integer-special" },
    .{ "TTY", "scalar" },
    .{ "TTYIDLE", "integer-readonly-special" },
    .{ "UID", "integer-special" },
    .{ "USERNAME", "scalar-special" },
    .{ "ZSH_NAME", "scalar" },
    .{ "WATCH", "scalar-special" },
    .{ "WORDCHARS", "scalar-special" },
    .{ "ZSH_EVAL_CONTEXT", "scalar-readonly-tied-special" },
    .{ "ZSH_SUBSHELL", "integer-readonly-special" },
    .{ "aliases", "association-hide-hideval-special" },
    .{ "argv", "array-special" },
    .{ "builtins", "association-readonly-hide-hideval-special" },
    .{ "cdpath", "array-tied-special" },
    .{ "commands", "association-hide-hideval-special" },
    .{ "dirstack", "array-hide-hideval-special" },
    .{ "dis_aliases", "association-hide-hideval-special" },
    .{ "dis_builtins", "association-readonly-hide-hideval-special" },
    .{ "dis_functions", "association-hide-hideval-special" },
    .{ "dis_functions_source", "association-readonly-hide-hideval-special" },
    .{ "dis_galiases", "association-hide-hideval-special" },
    .{ "dis_patchars", "array-readonly-hide-hideval-special" },
    .{ "dis_reswords", "array-readonly-hide-hideval-special" },
    .{ "dis_saliases", "association-hide-hideval-special" },
    .{ "fignore", "array-tied-special" },
    .{ "fpath", "array-tied-special" },
    .{ "funcfiletrace", "array-readonly-hide-hideval-special" },
    .{ "funcsourcetrace", "array-readonly-hide-hideval-special" },
    .{ "funcstack", "array-readonly-hide-hideval-special" },
    .{ "functions", "association-hide-hideval-special" },
    .{ "functions_source", "association-readonly-hide-hideval-special" },
    .{ "functrace", "array-readonly-hide-hideval-special" },
    .{ "galiases", "association-hide-hideval-special" },
    .{ "histchars", "scalar-special" },
    .{ "history", "association-readonly-hide-hideval-special" },
    .{ "historywords", "array-readonly-hide-hideval-special" },
    .{ "jobdirs", "association-readonly-hide-hideval-special" },
    .{ "jobstates", "association-readonly-hide-hideval-special" },
    .{ "jobtexts", "association-readonly-hide-hideval-special" },
    .{ "keymaps", "array-readonly-hide-hideval-special" },
    .{ "mailpath", "array-tied-special" },
    .{ "manpath", "array-tied-special" },
    .{ "module_path", "array-tied-special" },
    .{ "modules", "association-readonly-hide-hideval-special" },
    .{ "nameddirs", "association-hide-hideval-special" },
    .{ "options", "association-hide-hideval-special" },
    .{ "parameters", "association-readonly-hide-hideval-special" },
    .{ "patchars", "array-readonly-hide-hideval-special" },
    .{ "path", "array-tied-special" },
    .{ "pipestatus", "array-special" },
    .{ "prompt", "scalar-special" },
    .{ "psvar", "array-tied-special" },
    .{ "reswords", "array-readonly-hide-hideval-special" },
    .{ "saliases", "association-hide-hideval-special" },
    .{ "signals", "array" },
    .{ "status", "integer-readonly-special" },
    .{ "termcap", "association-readonly-hide-hideval-special" },
    .{ "terminfo", "association-readonly-hide-hideval-special" },
    .{ "userdirs", "association-readonly-hide-hideval-special" },
    .{ "usergroups", "association-readonly-hide-hideval-special" },
    .{ "watch", "array-special" },
    .{ "widgets", "association-readonly-hide-hideval-special" },
    .{ "zsh_eval_context", "array-readonly-tied-special" },
    .{ "zsh_scheduled_events", "array-readonly-hide-hideval-special" },
};
/// Those that are there while a completion function or a widget runs.
pub const local_types = [_][2][]const u8{
    .{ "CURRENT", "integer-local-special" },
    .{ "IPREFIX", "scalar-local-special" },
    .{ "ISUFFIX", "scalar-local-special" },
    .{ "PREFIX", "scalar-local-special" },
    .{ "QIPREFIX", "scalar-local-readonly-special" },
    .{ "QISUFFIX", "scalar-local-readonly-special" },
    .{ "SUFFIX", "scalar-local-special" },
    .{ "compstate", "association-local-special" },
    .{ "redirections", "array-local-special" },
    .{ "words", "array-local-special" },
    .{ "BUFFER", "scalar-local-special" },
    .{ "BUFFERLINES", "integer-local-readonly-special" },
    .{ "CONTEXT", "scalar-local-readonly-special" },
    .{ "CURSOR", "integer-local-special" },
    .{ "CUTBUFFER", "scalar-local-special" },
    .{ "HISTNO", "integer-local-readonly-special" },
    .{ "ISEARCHMATCH_ACTIVE", "integer-local-readonly-special" },
    .{ "ISEARCHMATCH_END", "integer-local-readonly-special" },
    .{ "ISEARCHMATCH_START", "integer-local-readonly-special" },
    .{ "KEYMAP", "scalar-local-readonly-special" },
    .{ "KEYS", "scalar-local-readonly-special" },
    .{ "KEYS_QUEUED_COUNT", "integer-local-readonly-special" },
    .{ "LASTABORTEDSEARCH", "scalar-local-readonly-special" },
    .{ "LASTSEARCH", "scalar-local-readonly-special" },
    .{ "LASTWIDGET", "scalar-local-readonly-special" },
    .{ "LBUFFER", "scalar-local-special" },
    .{ "MARK", "integer-local-special" },
    .{ "PENDING", "integer-local-readonly-special" },
    .{ "POSTDISPLAY", "scalar-local-special" },
    .{ "PREBUFFER", "scalar-local-readonly-special" },
    .{ "PREDISPLAY", "scalar-local-special" },
    .{ "RBUFFER", "scalar-local-special" },
    .{ "REGION_ACTIVE", "integer-local-special" },
    .{ "SUFFIX_ACTIVE", "integer-local-readonly-special" },
    .{ "SUFFIX_END", "integer-local-readonly-special" },
    .{ "SUFFIX_START", "integer-local-readonly-special" },
    .{ "UNDO_CHANGE_NO", "integer-local-readonly-special" },
    .{ "UNDO_LIMIT_NO", "integer-local-special" },
    .{ "WIDGET", "scalar-local-readonly-special" },
    .{ "WIDGETFUNC", "scalar-local-readonly-special" },
    .{ "WIDGETSTYLE", "scalar-local-readonly-special" },
    .{ "YANK_ACTIVE", "integer-local-readonly-special" },
    .{ "YANK_END", "integer-local-readonly-special" },
    .{ "YANK_START", "integer-local-readonly-special" },
    .{ "ZLE_RECURSIVE", "integer-local-readonly-special" },
    .{ "ZLE_STATE", "scalar-local-readonly-special" },
    .{ "killring", "array-local-special" },
    .{ "region_highlight", "array-local-special" },
    .{ "registers", "association-local-special" },
};
pub fn localType(name: []const u8) ?[]const u8 {
    for (local_types, 0..) |t, i| if (same(t[0], name)) {
        if (i < 10) return if (X.active) t[1] else null;
        if (!L.owns(name)) return null;
        if (!X.active or std.mem.indexOf(u8, t[1], "-readonly") != null) return t[1];
        const k = std.mem.indexOf(u8, t[1], "-special").?;
        return if (k == "scalar-local".len) "scalar-local-readonly-special" else if (t[1][1] == 's') t[1] else if (t[1][0] == 'i') "integer-local-readonly-special" else "array-local-readonly-special";
    };
    return null;
}
fn specialType(name: []const u8) ?[]const u8 {
    if (name.len == 1) switch (name[0]) {
        '*', '@' => return "array-readonly-special",
        '-' => return "scalar-readonly-special",
        '0', '_' => return "scalar-special",
        '!', '#', '$', '?' => return "integer-readonly-special",
        else => {},
    };
    for (special_types) |t| if (same(t[0], name)) return t[1];
    return null;
}

/// ${(t)name}
pub fn typeOf(a: Allocator, name: []const u8) []const u8 {
    if (localType(name)) |t| return t;
    if (name.len == 1 and name[0] != '_') if (specialType(name)) |t| return t;
    const known = S.vars.get(S.resolveRef(name));
    if (specialType(name)) |t| if (known == null or !known.?.local or !std.mem.startsWith(u8, t, "assoc")) {
        if (known == null and std.mem.indexOf(u8, t, "-hide") == null and !fetch(a, name).set) return "";
        const v = known orelse return if (same(name, "SECONDS")) (if (S.seconds.float != 0) (if (S.seconds.inner) "float-local-special" else "float-special") else if (S.seconds.inner) "integer-local-special" else t) else t;
        if (name[0] == '_') return t;
        const kind = std.mem.indexOfScalar(u8, t, '-') orelse return t;
        const rest = std.mem.indexOf(u8, t, "-hide") orelse std.mem.indexOf(u8, t, "-special").?;
        return std.mem.concat(a, u8, &.{ t[0..kind], if (v.local) "-local" else "", t[kind..rest], if (v.exported) "-export" else "", if (v.unique) "-unique" else "", t[rest..] }) catch t;
    };
    const v = known orelse return if (fetch(a, name).set) (if (fetch(a, name).arr) (if (fetch(a, name).keys != null) "association-hide-hideval-special" else "array-special") else "scalar-readonly-special") else "";
    var o = u.Vec(u8).init(a);
    o.pushSlice(if (v.arr) |ar| (if (ar.assoc) "association" else "array") else if (v.integer) "integer" else if (v.float != 0) "float" else "scalar");
    if (v.local) o.pushSlice("-local");
    if (v.justify == 'L') o.pushSlice("-left");
    if (v.justify == 'R') o.pushSlice("-right_blanks");
    if (v.justify == 'Z') o.pushSlice("-right_zeros");
    if (v.lower) o.pushSlice("-lower");
    if (v.upper) o.pushSlice("-upper");
    if (v.readonly) o.pushSlice("-readonly");
    if (tieOf(name) != null) o.pushSlice("-tied");
    if (v.exported) o.pushSlice("-export");
    if (v.unique) o.pushSlice("-unique");
    if (v.hide) o.pushSlice("-hide");
    if (v.hideval) o.pushSlice("-hideval");
    return o.items;
}

// ===================== $name in words =====================
/// raw[start] is the "$" of a parameter; returns where the expansion ends.
pub fn dollar(e: *S.Exp, raw: []const u8, start: usize, dq: bool, dq_added: *bool, saw_none: *bool) ShErr!usize {
    const a = e.a;
    var i = start + 1;
    if (raw[i] == '{') {
        const end = S.skipQuotedRawIn(raw, start, dq);
        const outer = S.brace_text;
        S.brace_text = raw[i + 1 .. @max(i + 1, end - 1)];
        defer S.brace_text = outer;
        one_word = !e.split;
        const r = try braceValue(a, S.brace_text, dq);
        try emit(e, r, raw[end..], dq, dq_added, saw_none);
        return end;
    }
    var length = false;
    var plus = false;
    var r = Result{ .v = unset, .cross = opt(.rcexpandparam), .glob = opt(.globsubst) };
    var words = opt(.shwordsplit) and !dq;
    const begin = i;
    while (i + 1 < raw.len) : (i += 1) {
        const next = raw[i + 1];
        const twice = next == raw[i] and i + 2 < raw.len;
        const after = if (twice) raw[i + 2] else next;
        const named = S.isNameChar(after) or after == '@' or after == '*';
        switch (raw[i]) {
            '#' => if (!length and (S.isNameChar(next) or next == '@' or next == '*')) {
                length = true;
            } else break,
            '+' => if (named and !twice) {
                plus = true;
            } else break,
            '^' => if (named and !dq) {
                r.cross = !twice;
                if (twice) i += 1;
            } else break,
            '=' => if (named and !dq) {
                words = !twice;
                if (twice) i += 1;
            } else break,
            '~' => if (named) {
                r.glob = !twice;
                if (twice) i += 1;
            } else break,
            else => break,
        }
    }
    const end = nameEnd(raw, i);
    if (end == i) {
        e.addQ(raw[start..begin], dq);
        dq_added.* = true;
        return begin;
    }
    const name = raw[i..end];
    i = end;
    // one element does not need the whole list
    const one: ?struct { v: Val, end: usize } = if (i + 1 < raw.len and raw[i] == '[' and std.mem.indexOfScalar(u8, "(@*]", raw[i + 1]) == null and C.single(name)) (if (subEnd(raw, i)) |close| .{
        .v = if (C.element(a, name, try keyText(a, raw[i + 1 .. close - 1]))) |x| .str(x) else unset,
        .end = close,
    } else null) else null;
    var v = if (one != null) unset else fetch(a, name);
    if (v.keys != null) v = inOrder(a, name, v, raw[i..]);
    if (one) |x| {
        v = x.v;
        i = x.end;
    }
    // only one subscript without braces
    if (one == null and i < raw.len and raw[i] == '[' and !(opt(.ksharrays) and !length)) if (subEnd(raw, i)) |e2| {
        v = try subscript(a, v, raw[i + 1 .. e2 - 1]);
        i = e2;
    };
    if (opt(.ksharrays) and v.arr and v.keys == null and !same(name, "@") and !same(name, "*")) v = if (v.list.len > 0) .str(v.list[0]) else .str("");
    if (plus) {
        r.v = .str(if (v.set) "1" else "0");
    } else if (length) {
        r.v = .str(S.fmtU(a, if (v.arr) v.list.len else S.charCount(v.s)));
    } else {
        if (!v.set and S.opt_u and !same(name, "@") and !same(name, "*")) return S.unbound(name);
        if (dq and v.arr and !v.each) v = .str(joined(a, v));
        // $name:t
        const mods = i;
        while (i + 1 < raw.len and raw[i] == ':') {
            var k = i + 1;
            while (k < raw.len and raw[k] == 'g') k += 1;
            if (k >= raw.len or std.mem.indexOfScalar(u8, "ahAcelpqQrtuxPs&", raw[k]) == null) break;
            k += 1;
            if (raw[k - 1] == 's') {
                if (k >= raw.len) break;
                const m = std.mem.indexOfScalarPos(u8, raw, k + 1, raw[k]) orelse break;
                const x = std.mem.indexOfScalarPos(u8, raw, m + 1, raw[k]) orelse break;
                k = x + 1;
            } else if (raw[k - 1] == 'h' or raw[k - 1] == 't') while (k < raw.len and std.ascii.isDigit(raw[k])) : (k += 1) {};
            i = k;
        }
        if (i > mods) v = try map(a, v, .{ .mods = raw[mods..i] });
        if (words) v = splitValue(splitQuoted(a, joined(a, v), dq), v.each, dq);
        r.v = v;
    }
    try emit(e, r, raw[i..], dq, dq_added, saw_none);
    return i;
}

/// Adds a value to the word. With ${~x} or globsubst a ~ or = at its beginning counts.
fn put(e: *S.Exp, s: []const u8, rest: []const u8, q: bool) ShErr!void {
    if (q or s.len == 0 or e.cur.items.len > 0 or e.have or s[0] != '~' and s[0] != '=') return e.addQ(s, q);
    if (s[0] == '=') {
        if (s.len > 1 and opt(.equals) and rest.len == 0 and S.isNameChar(s[1])) if (S.findCmd(e.a, s[1..], S.getVar("PATH") orelse "")) |p| return e.addQ(p, true);
        return e.addQ(s, q);
    }
    const slash = std.mem.indexOfScalar(u8, s, '/');
    if (slash == null and rest.len > 0 and rest[0] != '/') return e.addQ(s, q);
    const end = slash orelse s.len;
    const user = s[1..end];
    if (S.homeOf(user)) |h| {
        e.addQ(h, true);
        return e.addQ(s[end..], q);
    }
    if (opt(.nomatch) and S.validName(user)) return S.fatal(1, "no such user or named directory: {s}", .{user});
    e.addQ(s, q);
}
fn emit(e: *S.Exp, r: Result, rest: []const u8, dq: bool, dq_added: *bool, saw_none: *bool) ShErr!void {
    const q = !r.glob;
    if (!r.v.arr) {
        if (r.v.s.len == 0) return;
        try put(e, r.v.s, rest, q);
        dq_added.* = true;
        return;
    }
    const list = r.v.list;
    if (dq) {
        if (!r.v.each) {
            const s = joined(e.a, r.v);
            if (s.len > 0) dq_added.* = true;
            return put(e, s, rest, q);
        }
        if (r.v.soft and e.split and !r.cross) {
            // "${(s:/:)x}": the quotes hold on to the first and the last part only
            for (list, 0..) |x, k| {
                if (x.len == 0 and k > 0 and k + 1 < list.len) continue;
                if (k > 0) e.nextWord();
                try put(e, x, rest, q);
            }
            dq_added.* = true;
            return;
        }
        if (list.len == 0) {
            if (r.cross and e.split and (e.have or rest.len > 0)) e.fan(list, q); // no word at all
            saw_none.* = true;
            return;
        }
        if (r.cross and e.split) e.fan(list, q) else for (list, 0..) |x, k| {
            if (k > 0) e.nextWord();
            try put(e, x, rest, q);
        }
        dq_added.* = true;
        return;
    }
    if (!e.split) {
        // one word is wanted: a scalar assignment and the like
        if (list.len > 0) try put(e, joined(e.a, r.v), rest, q);
        return;
    }
    if (r.cross and (e.have or rest.len > 0)) {
        // x${^a}y: every element gets the text around it
        const before = .{ e.cur, e.curq, e.have };
        e.cur = u.Vec(u8).init(e.a);
        e.curq = u.Vec(bool).init(e.a);
        e.have = false;
        for (list) |x| {
            e.cur.pushSlice(before[0].items);
            e.curq.pushSlice(before[1].items);
            try put(e, x, rest, q);
            try S.expandInto(e, rest, false, false);
            e.finish();
        }
        e.done = true;
        return;
    }
    var first = true;
    for (list) |x| if (x.len > 0) {
        if (!first) e.nextWord();
        first = false;
        try put(e, x, rest, q);
    };
}

/// {1..$n}: the ends of a range may have parameters.
pub fn rangeEnds(a: Allocator, w: []const u8) ShErr![]const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < w.len) {
        if (w[i] == '{' and (i == 0 or w[i - 1] != '$')) {
            var j = i + 1;
            while (j < w.len and w[j] != '}' and w[j] != ',' and w[j] != ' ') j = S.skipQuotedRaw(w, j);
            if (j < w.len and w[j] == '}') {
                const in = w[i + 1 .. j];
                if (std.mem.indexOf(u8, in, "..") != null and std.mem.indexOfScalar(u8, in, '$') != null) {
                    o.push('{');
                    o.pushSlice(joined(a, try wordValue(a, in, true)));
                    i = j;
                    continue;
                }
            }
        }
        const n = S.skipQuotedRaw(w, i);
        o.pushSlice(w[i..n]);
        i = n;
    }
    return o.items;
}

// ===================== assignments =====================
const Tie = struct { scalar: []const u8, array: []const u8, sep: []const u8 };
var ties = u.Vec(Tie).init(u.alloc);
var syncing = false;

pub fn tieOf(name: []const u8) ?Tie {
    for (ties.items) |t| if (same(t.scalar, name) or same(t.array, name)) return t;
    return null;
}
pub fn tie(a: Allocator, scalar: []const u8, array: []const u8, sep: []const u8) void {
    if (tieOf(scalar) != null) return;
    ties.push(.{ .scalar = S.own(scalar), .array = S.own(array), .sep = S.own(sep) });
    if (S.vars.contains(scalar)) changed(a, scalar) else if (S.vars.contains(array)) changed(a, array) else {
        _ = S.setVar(scalar, "");
        S.setArrayVar(array, &.{});
    }
}
pub fn untie(name: []const u8) void {
    for (ties.items, 0..) |t, i| if (same(t.scalar, name) or same(t.array, name)) {
        ties.items[i] = ties.items[ties.items.len - 1];
        ties.pop();
        return;
    };
}
/// After an assignment: keep PATH and path (and the like) the same.
pub fn changed(a: Allocator, name: []const u8) void {
    if (syncing) return;
    for (ties.items) |t| {
        const from_scalar = same(t.scalar, name);
        if (!from_scalar and !same(t.array, name)) continue;
        syncing = true;
        defer syncing = false;
        if (from_scalar) {
            const s = a.dupe(u8, S.getVar(name) orelse "") catch return;
            var list = if (s.len == 0) &.{} else splitAt(a, s, t.sep, false);
            if (S.vars.get(t.array)) |v| if (v.unique) {
                list = unique(a, list);
                _ = S.setVar(t.scalar, joinWith(a, list, t.sep));
            };
            keepFlags(t.array, list);
        } else {
            _ = S.setVar(t.scalar, a.dupe(u8, joinWith(a, fetch(a, t.array).list, t.sep)) catch return);
        }
        return;
    }
}
fn keepFlags(name: []const u8, list: []const []const u8) void {
    S.setArrayVar(name, list);
}

/// The whole of a parameter becomes a list.
pub fn setList(a: Allocator, name: []const u8, list0: []const []const u8) bool {
    if (same(name, "argv") or same(name, "@") or same(name, "*")) {
        S.setArgs(S.ownArgs(list0));
        return true;
    }
    var list = list0;
    if (S.vars.get(name)) |v| {
        if (v.readonly) {
            _ = S.fatal(1, "read-only variable: {s}", .{name}) catch {};
            return false;
        }
        if (v.unique) list = unique(a, list);
        if (v.arr) |ar| if (ar.assoc) {
            if (list.len % 2 != 0) {
                _ = S.fatal(1, "bad set of key/value pairs for associative array", .{}) catch {};
                return false;
            }
            const new = S.newArr(true);
            var i: usize = 0;
            while (i < list.len) : (i += 2) S.arrPut(new, list[i], list[i + 1]);
            S.setArr(S.vars.getPtr(name).?, new);
            return true;
        };
    } else if (C.setSpecial(a, name, list)) return true;
    S.setArrayVar(name, list);
    changed(a, name);
    return true;
}

fn listWords(a: Allocator, body: []const u8) ShErr![]const []const u8 {
    return S.expandWords(a, S.splitArrayWords(a, body), false);
}

/// name=value, name=(...), name[sub]=value, and all of them with +=
/// What zsh/mathfunc brings.
pub const math_functions = [_][]const u8{
    "abs",   "acos",  "acosh", "asin",  "asinh", "atan", "atanh", "cbrt",  "ceil", "copysign", "cos",    "cosh", "erf",  "exp",
    "expm1", "float", "floor", "fmod",  "gamma", "hypot", "int",  "log",   "log10", "log1p",   "log2",   "rand48", "rint", "sin",
    "sinh",  "sqrt",  "tan",   "tanh",
};
pub fn assign(a: Allocator, as: P.Assign) bool {
    return assignOrFail(a, as) catch false;
}
/// The last value that was given, for set -x.
pub var assigned: []const u8 = "";
fn assignOrFail(a: Allocator, as: P.Assign) ShErr!bool {
    const br = std.mem.indexOfScalar(u8, as.name, '[');
    const name = S.resolveRef(as.name[0..(br orelse as.name.len)]);
    const is_list = as.value.len >= 2 and as.value[0] == '(' and as.value[as.value.len - 1] == ')';
    if (is_list) {
        if (S.opt_x) {
            var o = u.Vec(u8).init(a);
            o.pushSlice("( ");
            for (try listWords(a, as.value[1 .. as.value.len - 1])) |x| {
                o.pushSlice(C.quote(a, x));
                o.push(' ');
            }
            o.push(')');
            assigned = o.items;
        }
        if (br) |k| return setPart(a, name, as.name[k + 1 .. as.name.len - 1], .of(try listWords(a, as.value[1 .. as.value.len - 1])), as.append);
        return listAssign(a, name, as.value[1 .. as.value.len - 1], as.append);
    }
    const val = try S.expandOne(a, as.value, true);
    if (S.opt_x) assigned = C.quote(a, val);
    if (br) |k| return setPart(a, name, as.name[k + 1 .. as.name.len - 1], .str(val), as.append);
    return setScalar(a, name, val, as.append);
}
pub fn listAssign(a: Allocator, name: []const u8, body: []const u8, append: bool) ShErr!bool {
    const old = if (append) fetch(a, name) else unset;
    const words = S.splitArrayWords(a, body);
    // [key]=value
    var pairs = words.len > 0;
    for (words) |w| {
        const e = if (w[0] == '[') P.oldArith(w, 0) else null;
        if (e == null or e.? >= w.len or w[e.?] != '=') pairs = false;
    }
    if (pairs) {
        const assoc = if (S.vars.get(name)) |v| v.arr != null and v.arr.?.assoc else false;
        if (!append) {
            const v = S.getOrCreateVar(name) orelse return false;
            S.setArr(v, S.newArr(assoc));
        }
        for (words) |w| {
            const e = P.oldArith(w, 0).?;
            if (!try setPart(a, name, w[1 .. e - 1], .str(try S.expandOne(a, w[e + 1 ..], true)), false)) return false;
        }
        return true;
    }
    const list = S.expandWords(a, words, false) catch |err| return err;
    if (!append) return setList(a, name, list);
    var o = u.Vec([]const u8).init(a);
    if (old.keys) |keys| {
        for (keys, old.list) |k, x| {
            o.push(k);
            o.push(x);
        }
    } else if (old.arr) o.pushSlice(old.list) else if (old.set and S.vars.contains(name)) o.push(old.s);
    o.pushSlice(list);
    // the old values go away with the variable
    for (o.items) |*x| x.* = a.dupe(u8, x.*) catch return error.OutOfMemory;
    return setList(a, name, o.items);
}
pub fn setScalar(a: Allocator, name: []const u8, val: []const u8, append: bool) ShErr!bool {
    if (std.ascii.isDigit(name[0])) {
        const n = std.fmt.parseInt(usize, name, 10) catch return false;
        if (n > 0) return setPart(a, "argv", name, .str(val), append);
        if (S.topFrame()) |f| f.zero = S.own(val) else S.arg0 = S.own(val);
        return true;
    }
    if (append and !S.vars.contains(name)) if (C.variable(a, name)) |old| return S.setVar(name, try std.mem.concat(a, u8, &.{ old, val }));
    if (S.vars.get(name)) |v| {
        if (v.arr != null and append) {
            if (v.arr.?.assoc) return S.fatal(1, "{s}: attempt to set slice of associative array", .{name});
            return setPart(a, name, S.fmtU(a, v.arr.?.vals.items.len + @intFromBool(!opt(.ksharrays))), .str(val), false);
        }
        if (append and (v.integer or v.float != 0)) {
            const x = try calc(a, v.val);
            const y = try calc(a, val);
            return S.setVar(name, format(a, if (x == .i and y == .i) .{ .i = x.i +% y.i } else .{ .f = x.float() + y.float() }));
        }
        if (!append) if (tieOf(name)) |t| if (same(t.array, name)) return setList(a, name, &.{val});
    } else if (same(name, "argv")) return setList(a, name, &.{val});
    return S.setVar(name, if (append) std.mem.concat(a, u8, &.{ S.getVar(name) orelse "", val }) catch return error.OutOfMemory else val);
}

/// name[sub]=value: an element, a range of them, characters of a string.
pub fn setPart(a: Allocator, name: []const u8, sub: []const u8, val: Val, append: bool) ShErr!bool {
    if (S.vars.get(name)) |v| {
        if (v.readonly) return S.fatal(1, "read-only variable: {s}", .{name});
        if (v.arr) |ar| if (ar.assoc) {
            if (val.arr) return S.fatal(1, "{s}: attempt to set slice of associative array", .{name});
            var text = sub;
            const f = try SubFlags.parse(a, &text);
            const key = if (f.find == 0) try keyText(a, text) else (try subscript(a, fetch(a, name), sub)).s;
            const p = S.vars.getPtr(name).?;
            const old: []const u8 = if (append) (if (S.arrFind(ar, key)) |i| ar.vals.items[i] else "") else "";
            S.arrPut(ar, key, S.caseAttr(a, p.*, std.mem.concat(a, u8, &.{ old, val.s }) catch return error.OutOfMemory));
            return true;
        };
    } else if (C.setSpecialPart(a, name, sub, val.s)) |okay| return okay;
    var cur = fetch(a, name);
    if (!cur.set) cur = .of(&.{});
    const r = try range(a, cur, sub);
    if (!cur.arr) {
        const n: i64 = @intCast(S.charCount(cur.s));
        const lo = offsetOf(cur.s, @min(@max(r.lo, 1), n + 1));
        const hi = @max(lo, offsetOf(cur.s, @min(r.hi, n) + 1));
        const new = std.mem.concat(a, u8, &.{ cur.s[0..lo], if (append) cur.s[lo..hi] else "", joined(a, val), cur.s[hi..] }) catch return error.OutOfMemory;
        return S.setVar(name, new);
    }
    if (r.lo < 1 and !r.before) return S.fatal(1, "{s}: assignment to invalid subscript range", .{name});
    var o = u.Vec([]const u8).init(a);
    if (r.lo < 1) {
        // before the first one: it goes in front of the others
        if (val.arr) o.pushSlice(val.list) else o.push(val.s);
        o.pushSlice(cur.list);
        for (o.items) |*x| x.* = a.dupe(u8, x.*) catch return error.OutOfMemory;
        return setList(a, name, o.items);
    }
    const n = cur.list.len;
    const lo: usize = @intCast(r.lo - 1);
    const hi: usize = @max(lo, @as(usize, @intCast(@max(r.hi, 0))));
    // one element may be changed in place
    if (r.one and !val.arr and lo < n) if (S.vars.getPtr(name)) |p| if (p.arr) |ar| if (!p.unique and tieOf(name) == null) {
        const text = if (append) std.mem.concat(a, u8, &.{ cur.list[lo], val.s }) catch return error.OutOfMemory else val.s;
        S.arrPut(ar, S.fmtU(a, lo), S.caseAttr(a, p.*, text));
        S.arrSync(p);
        return true;
    };
    o.pushSlice(cur.list[0..@min(lo, n)]);
    while (o.items.len < lo) o.push("");
    if (append and lo < n) {
        if (val.arr) o.pushSlice(cur.list[lo..@min(hi, n)]) else o.push(std.mem.concat(a, u8, &.{ cur.list[lo], val.s }) catch return error.OutOfMemory);
    } else if (!val.arr) o.push(val.s);
    if (val.arr) o.pushSlice(val.list);
    if (hi < n) o.pushSlice(cur.list[hi..]);
    for (o.items) |*x| x.* = a.dupe(u8, x.*) catch return error.OutOfMemory;
    return setList(a, name, o.items);
}
pub fn unsetPart(a: Allocator, name: []const u8, sub: []const u8) void {
    const v = S.vars.get(name) orelse return;
    if (v.arr) |ar| if (ar.assoc) {
        S.arrDel(ar, keyText(a, sub) catch return);
        return;
    };
    _ = setPart(a, name, sub, if (v.arr != null) .str("") else .str(""), false) catch {};
}

/// Integers, floats, widths: what a parameter does with a new value.
pub fn shaped(a: Allocator, v: S.Var, val: []const u8) []const u8 {
    if (v.integer) return inBase(a, (calc(a, val) catch return "0").int(), v.digits, false);
    if (v.float != 0) return fixed(a, (calc(a, val) catch return "0").float(), v.float, if (v.digits == 0) 10 else v.digits);
    if (v.width == 0) return val;
    const n = v.width;
    switch (v.justify) {
        'L' => return padded(a, std.mem.trimStart(u8, val, " "), null, .{ .n = n, .fill = " ", .once = "" }),
        'Z' => return padded(a, val, .{ .n = n, .fill = if (val.len > 0 and std.ascii.isDigit(val[0])) "0" else " ", .once = "" }, null),
        else => return padded(a, std.mem.trimEnd(u8, val, " "), .{ .n = n, .fill = " ", .once = "" }, null),
    }
}

// ===================== arithmetic =====================
pub const Num = union(enum) {
    i: i64,
    f: f64,

    pub fn int(n: Num) i64 {
        return switch (n) {
            .i => |x| x,
            .f => |x| if (x != x) 0 else if (x >= 9.2233720368547e18) std.math.maxInt(i64) else if (x <= -9.2233720368547e18) std.math.minInt(i64) else @intFromFloat(x),
        };
    }
    pub fn float(n: Num) f64 {
        return switch (n) {
            .i => |x| @floatFromInt(x),
            .f => |x| x,
        };
    }
    pub fn truth(n: Num) bool {
        return switch (n) {
            .i => |x| x != 0,
            .f => |x| x != 0,
        };
    }
};

pub fn inBase(a: Allocator, v: i64, base: u8, bare: bool) []const u8 {
    if (base < 2 or base == 10) return S.fmtU(a, v);
    var o = u.Vec(u8).init(a);
    if (v < 0) o.push('-');
    if (!bare) {
        if (opt(.cbases) and base == 16) o.pushSlice("0x") else {
            u.putUint(&o, base, 10, 0, '0');
            o.push('#');
        }
    }
    var buf: [64]u8 = undefined;
    var n: usize = buf.len;
    var x: u64 = @abs(v);
    while (true) {
        n -= 1;
        buf[n] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[@intCast(x % @min(base, 36))];
        x /= @min(base, 36);
        if (x == 0) break;
    }
    o.pushSlice(buf[n..]);
    return o.items;
}
pub fn fixed(a: Allocator, x: f64, how: u8, digits: u8) []const u8 {
    var buf: [400]u8 = undefined;
    const n = if (how == 'E') c.snprintf(&buf, buf.len, "%.*e", @as(c_int, digits -| 1), x) else c.snprintf(&buf, buf.len, "%.*f", @as(c_int, digits), x);
    return a.dupe(u8, buf[0..@intCast(@max(0, @min(n, 399)))]) catch "";
}
pub fn format(a: Allocator, n: Num) []const u8 {
    switch (n) {
        .i => |x| return S.fmtU(a, x),
        .f => |x| {
            if (std.math.isInf(x)) return if (x > 0) "Inf" else "-Inf";
            if (std.math.isNan(x)) return "NaN";
            var buf: [64]u8 = undefined;
            const len = c.snprintf(&buf, buf.len, "%.17g", x);
            const t = buf[0..@intCast(len)];
            return std.mem.concat(a, u8, &.{ t, if (std.mem.indexOfAny(u8, t, ".e") == null) "." else "" }) catch "";
        },
    }
}

/// The value of $(( text )), as text.
pub fn arithResult(a: Allocator, text0: []const u8) ShErr![]const u8 {
    var text = std.mem.trimStart(u8, text0, " \t\n");
    var base: u8 = 0;
    var bare = false;
    if (text.len > 2 and text[0] == '[' and text[1] == '#') if (std.mem.indexOfScalar(u8, text, ']')) |e| {
        bare = text[2] == '#';
        base = std.fmt.parseInt(u8, std.mem.trim(u8, text[2..e], "#_"), 10) catch 10;
        text = text[e + 1 ..];
    };
    const n = try calc(a, text);
    return if (base > 0 and n == .i) inBase(a, n.int(), base, bare) else format(a, n);
}

var calc_depth: u32 = 0;
/// Evaluate an expression whose parameters are already expanded.
/// The value of an expression; 0 if it has none.
pub fn arithInt(text: []const u8) i64 {
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const v = arithResult(arena.allocator(), text) catch return 0;
    return S.parseInt(v) orelse 0;
}
var last_math: Num = .{ .i = 0 }; // what a function for $(( )) gives
pub fn calc(a: Allocator, text: []const u8) ShErr!Num {
    // most of them are plain numbers
    if (text.len > 0 and text.len < 18) if (std.fmt.parseInt(i64, text, 10)) |v| {
        if (text[0] != '+' and (text[0] != '0' or text.len == 1) and std.mem.indexOfScalar(u8, text, '_') == null) {
            last_math = .{ .i = v };
            return .{ .i = v };
        }
    } else |_| {};
    if (calc_depth > 200) return S.fatal(1, "math recursion limit exceeded", .{});
    calc_depth += 1;
    defer calc_depth -= 1;
    var m = Math{ .s = text, .a = a };
    m.skip();
    if (m.i >= text.len) return .{ .i = 0 };
    const v = try m.expr(0);
    m.skip();
    if (m.i < m.s.len) return m.bad();
    last_math = v;
    return v;
}

const Math = struct {
    s: []const u8,
    i: usize = 0,
    a: Allocator,
    dead: u32 = 0,
    done: Num = .{ .i = 0 },

    fn bad(m: *Math) ShErr {
        m.skip();
        if (m.i >= m.s.len) return S.fatal(1, "bad math expression: operand expected at end of string", .{});
        return S.fatal(1, "bad math expression: operator expected at `{s}'", .{m.s[m.i..]});
    }
    fn skip(m: *Math) void {
        while (m.i < m.s.len and (m.s[m.i] == ' ' or m.s[m.i] == '\t' or m.s[m.i] == '\n' or m.s[m.i] == '"')) m.i += 1;
    }
    fn at(m: *Math, t: []const u8) bool {
        return std.mem.startsWith(u8, m.s[m.i..], t);
    }

    const Oper = struct { []const u8, u8 }; // and how strongly it binds
    const opers = [_]Oper{
        .{ "&&=", 2 }, .{ "||=", 2 }, .{ "^^=", 2 }, .{ "**=", 2 }, .{ "<<=", 2 }, .{ ">>=", 2 }, .{ "<=>", 0 },
        .{ "+=", 2 },  .{ "-=", 2 },  .{ "*=", 2 },  .{ "/=", 2 },  .{ "%=", 2 },  .{ "&=", 2 },  .{ "^=", 2 },
        .{ "|=", 2 },  .{ "||", 4 },  .{ "^^", 4 },  .{ "&&", 5 },  .{ "==", 6 },  .{ "!=", 6 },  .{ "<=", 7 },
        .{ ">=", 7 },  .{ "**", 10 }, .{ "<<", 14 }, .{ ">>", 14 }, .{ "<", 7 },   .{ ">", 7 },   .{ "|", 11 },
        .{ "^", 12 },  .{ "&", 13 },  .{ "+", 8 },   .{ "-", 8 },   .{ "*", 9 },   .{ "/", 9 },   .{ "%", 9 },
        .{ "?", 3 },   .{ "=", 2 },   .{ ",", 1 },
    };

    fn cLevel(op: []const u8, own: u8) u8 {
        if (op.len > 1) return if (same(op, "**")) 16 else if (same(op, "<<") or same(op, ">>")) 11 else if (own == 7) 10 else if (own == 6) 9 else own;
        return switch (op[0]) {
            '|' => 6,
            '^' => 7,
            '&' => 8,
            '<', '>' => 10,
            '+', '-' => 12,
            '*', '/', '%' => 13,
            else => own,
        };
    }
    fn expr(m: *Math, min: u8) ShErr!Num {
        m.skip();
        const from = m.i;
        var ref = try m.target();
        var l: Num = .{ .i = 0 };
        if (ref == null) l = try m.unary();
        while (true) {
            m.skip();
            const found = for (opers) |x| {
                if (m.at(x[0])) break x;
            } else break;
            const op = found[0];
            const level = if (opt(.cprecedences)) cLevel(op, found[1]) else found[1];
            if (level == 0 or level < min) break;
            if (level == 2) {
                const r = ref orelse return m.bad();
                m.i += op.len;
                var x: Num = undefined;
                if (op.len == 3 and (op[0] == '&' or op[0] == '|')) {
                    const old = (try m.load(r)).truth();
                    const decided = old == (op[0] == '|');
                    m.dead += @intFromBool(decided);
                    x = try m.expr(2);
                    m.dead -= @intFromBool(decided);
                    x = .{ .i = @intFromBool(if (decided) old else x.truth()) };
                } else {
                    x = try m.expr(2);
                    if (op.len > 1) x = try m.apply(op[0 .. op.len - 1], try m.load(r), x);
                }
                l = try m.store(r, x);
                ref = null;
                continue;
            }
            if (ref) |r| {
                l = try m.load(r);
                ref = null;
            }
            m.i += op.len;
            if (op[0] == '?') {
                const yes = l.truth();
                m.dead += @intFromBool(!yes);
                const x = try m.expr(2);
                m.dead -= @intFromBool(!yes);
                m.skip();
                if (!m.at(":")) return S.fatal(1, "bad math expression: ':' expected", .{});
                m.i += 1;
                m.dead += @intFromBool(yes);
                const y = try m.expr(3);
                m.dead -= @intFromBool(yes);
                l = if (yes) x else y;
            } else if (same(op, "&&") or same(op, "||")) {
                const x = l.truth();
                const decided = x == (op[0] == '|');
                m.dead += @intFromBool(decided);
                const y = try m.expr(level + 1);
                m.dead -= @intFromBool(decided);
                l = .{ .i = @intFromBool(if (decided) x else y.truth()) };
            } else {
                const r = try m.expr(if (op[0] == '*' and op.len == 2) level else level + 1);
                l = if (op[0] == ',') r else try m.apply(op, l, r);
            }
        }
        if (ref) |r| l = try m.load(r);
        if (m.i == from) return m.bad();
        return l;
    }

    const Ref = struct { name: []const u8, sub: ?[]const u8 };
    /// NAME or NAME[SUBSCRIPT] that is not a function call; `i` stays if there is none.
    fn target(m: *Math) ShErr!?Ref {
        const from = m.i;
        if (from >= m.s.len or !(std.ascii.isAlphabetic(m.s[from]) or m.s[from] == '_')) return null;
        var e = from;
        while (e < m.s.len and S.isNameChar(m.s[e])) e += 1;
        if (e < m.s.len and m.s[e] == '(') return null;
        var r = Ref{ .name = m.s[from..e], .sub = null };
        if (e < m.s.len and m.s[e] == '[') {
            const x = subEnd(m.s, e) orelse return m.bad();
            r.sub = m.s[e + 1 .. x - 1];
            e = x;
        }
        m.i = e;
        m.skip();
        if (m.at("++") or m.at("--")) {
            // after the name: the old value
            const up = m.s[m.i] == '+';
            m.i += 2;
            const old = try m.load(r);
            _ = try m.store(r, try m.apply(if (up) "+" else "-", old, .{ .i = 1 }));
            m.done = old;
            return .{ .name = "", .sub = null };
        }
        return r;
    }

    fn load(m: *Math, r: Ref) ShErr!Num {
        if (r.name.len == 0) return m.done;
        if (m.dead > 0) return .{ .i = 0 };
        var v = fetch(m.a, r.name);
        if (r.sub) |sub| v = try subscript(m.a, v, sub);
        if (!v.set and S.opt_u) return S.unbound(r.name);
        if (v.arr) return if (v.list.len == 1) calc(m.a, v.list[0]) else S.fatal(1, "bad math expression: operand expected at `{s}'", .{joined(m.a, v)});
        // "16#FF" comes from an integer with a base
        return calc(m.a, m.a.dupe(u8, v.s) catch return error.OutOfMemory);
    }
    fn store(m: *Math, r: Ref, x: Num) ShErr!Num {
        if (r.name.len == 0) return m.bad();
        if (m.dead > 0) return x;
        const text = format(m.a, x);
        if (r.sub) |sub| {
            if (!try setPart(m.a, r.name, sub, .str(text), false)) return error.Abort;
            return x;
        }
        const v = S.vars.getPtr(S.resolveRef(r.name));
        if (v == null and L.owns(r.name)) return if (L.set(r.name, text)) x else error.Abort;
        if (v == null) {
            // a new one gets the type of the value
            const new = S.getOrCreateVar(r.name) orelse return error.OutOfMemory;
            if (x == .i) new.integer = true else new.float = 'E';
        }
        if (!S.setVar(r.name, text)) return error.Abort;
        return if (v != null and v.?.integer) .{ .i = x.int() } else x;
    }

    fn unary(m: *Math) ShErr!Num {
        m.skip();
        if (m.i >= m.s.len) return m.bad();
        const ch = m.s[m.i];
        if (m.at("++") or m.at("--")) {
            const save = m.i;
            m.i += 2;
            m.skip();
            if (try m.target()) |r| return m.store(r, try m.apply(if (ch == '+') "+" else "-", try m.load(r), .{ .i = 1 }));
            m.i = save;
        }
        switch (ch) {
            '-', '+', '!', '~' => {
                m.i += 1;
                const x = try m.expr(15);
                return switch (ch) {
                    '-' => if (x == .f) .{ .f = -x.f } else .{ .i = -%x.i },
                    '+' => x,
                    '!' => .{ .i = @intFromBool(!x.truth()) },
                    else => .{ .i = ~x.int() },
                };
            },
            '(' => {
                m.i += 1;
                const x = try m.expr(0);
                m.skip();
                if (!m.at(")")) return m.bad();
                m.i += 1;
                return x;
            },
            '#' => {
                // ##x is the code of x, #name that of the first character of a value
                m.i += 1;
                if (m.at("#") or m.at("\\")) {
                    m.i += 1;
                    if (m.i >= m.s.len) return m.bad();
                    const n = S.charLen(m.s, m.i, S.isWide(m.s));
                    const x = codeOf(m.s[m.i..][0..n]);
                    m.i += n;
                    return .{ .i = x };
                }
                const r = try m.target() orelse return m.bad();
                const v = fetch(m.a, r.name);
                const s = joined(m.a, if (r.sub) |sub| try subscript(m.a, v, sub) else v);
                return .{ .i = if (s.len == 0) 0 else codeOf(s[0..S.charLen(s, 0, S.isWide(s))]) };
            },
            '0'...'9', '.' => return m.literal(),
            '$' => {
                // $# and $? that were not expanded
                m.i += 1;
                return m.unary();
            },
            '[' => if (m.at("[#")) if (std.mem.indexOfScalarPos(u8, m.s, m.i, ']')) |e| {
                m.i = e + 1;
                return m.unary();
            },
            else => {},
        }
        if (std.ascii.isAlphabetic(ch) or ch == '_') return m.call();
        if (ch == '@' or ch == '*' or ch == '?') {
            m.i += 1;
            return .{ .i = S.last_status };
        }
        return m.bad();
    }
    fn codeOf(s: []const u8) i64 {
        return if (s.len == 1) s[0] else std.unicode.utf8Decode(s) catch 0;
    }

    fn literal(m: *Math) ShErr!Num {
        const s = m.s;
        const from = m.i;
        var e = from;
        while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '_')) e += 1;
        if (e < s.len and s[e] == '#') {
            const base = std.fmt.parseInt(u8, s[from..e], 10) catch return m.bad();
            e += 1;
            const digits = e;
            while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '_')) e += 1;
            m.i = e;
            return .{ .i = parse(m.a, s[digits..e], base) orelse return S.fatal(1, "bad math expression: invalid base", .{}) };
        }
        if (e == from + 1 and s[from] == '0' and e < s.len and std.mem.indexOfScalar(u8, "xXbB", s[e]) != null) {
            const base: u8 = if (s[e] == 'x' or s[e] == 'X') 16 else 2;
            e += 1;
            const digits = e;
            while (e < s.len and (std.ascii.isHex(s[e]) or s[e] == '_')) e += 1;
            m.i = e;
            return .{ .i = parse(m.a, s[digits..e], base) orelse return m.bad() };
        }
        var is_float = false;
        if (e < s.len and s[e] == '.') {
            is_float = true;
            e += 1;
            while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '_')) e += 1;
        }
        if (e < s.len and (s[e] == 'e' or s[e] == 'E')) {
            var k = e + 1;
            if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
            if (k < s.len and std.ascii.isDigit(s[k])) {
                is_float = true;
                while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
                e = k;
            }
        }
        m.i = e;
        const text = s[from..e];
        if (is_float or opt(.forcefloat)) {
            const plain = std.mem.replaceOwned(u8, m.a, text, "_", "") catch text;
            const t = std.mem.concatWithSentinel(m.a, u8, &.{plain}, 0) catch return error.OutOfMemory;
            return .{ .f = c.strtod(t.ptr, null) };
        }
        if (opt(.octalzeroes) and text.len > 1 and text[0] == '0') return .{ .i = parse(m.a, text, 8) orelse return m.bad() };
        return .{ .i = parse(m.a, text, 10) orelse return m.bad() };
    }
    fn parse(_: Allocator, s: []const u8, base: u8) ?i64 {
        if (base < 2 or base > 36) return null;
        var v: i64 = 0;
        for (s) |ch| {
            if (ch == '_') continue;
            const d = std.fmt.charToDigit(ch, 36) catch return null;
            if (d >= base) return null;
            v = v *% base +% d;
        }
        return v;
    }

    /// A function of zsh/mathfunc, or one that `functions -M` made.
    fn call(m: *Math) ShErr!Num {
        const from = m.i;
        while (m.i < m.s.len and S.isNameChar(m.s[m.i])) m.i += 1;
        const name = m.s[from..m.i];
        if (!m.at("(")) return m.bad();
        m.i += 1;
        var args: [8]Num = undefined;
        var n: usize = 0;
        const user = C.mathFunction(name);
        const inner = m.i;
        var string: []const u8 = "";
        if (user != null and user.?.str) {
            // functions -Ms: it gets the text as it is
            var depth: usize = 0;
            while (m.i < m.s.len and !(m.s[m.i] == ')' and depth == 0)) : (m.i += 1) {
                if (m.s[m.i] == '(') depth += 1;
                if (m.s[m.i] == ')') depth -= 1;
            }
            string = m.s[inner..m.i];
            n = 1;
            if (!m.at(")")) return m.bad();
        } else while (true) {
            m.skip();
            if (m.at(")")) break;
            if (n == args.len) return m.bad();
            args[n] = try m.expr(2);
            n += 1;
            m.skip();
            if (m.at(",")) m.i += 1 else if (!m.at(")")) return m.bad();
        }
        m.i += 1;
        if (m.dead > 0) return .{ .i = 0 };
        if (user) |f| {
            if (n < f.min or f.max >= 0 and n > f.max) return S.fatal(1, "wrong number of arguments: {s}", .{m.s[from..m.i]});
            var argv = u.Vec([]const u8).init(m.a);
            argv.push(f.name);
            if (f.str) argv.push(string) else for (args[0..n]) |x| argv.push(format(m.a, x));
            const body = S.funcs.get(f.func) orelse return S.fatal(1, "no such function: {s}", .{f.func});
            last_math = .{ .i = 0 };
            _ = S.callFunction(body, argv.items);
            return last_math;
        }
        if (!C.mathfunc) return S.fatal(1, "unknown function: {s}", .{name});
        const x = if (n > 0) args[0].float() else 0;
        const y = if (n > 1) args[1].float() else 0;
        if (same(name, "int")) return .{ .i = args[0].int() };
        if (same(name, "abs")) return if (args[0] == .i) .{ .i = if (args[0].i < 0) -%args[0].i else args[0].i } else .{ .f = @abs(x) };
        if (same(name, "float")) return .{ .f = x };
        if (same(name, "rand48")) return .{ .f = @as(f64, @floatFromInt(S.nextRandom())) / 32768.0 };
        const one = [_]struct { []const u8, *const fn (f64) callconv(.c) f64 }{
            .{ "sqrt", c.sqrt },   .{ "sin", c.sin },     .{ "cos", c.cos },     .{ "tan", c.tan },     .{ "asin", c.asin },   .{ "acos", c.acos },
            .{ "exp", c.exp },     .{ "log", c.log },     .{ "log10", c.log10 }, .{ "log2", c.log2 },   .{ "floor", c.floor }, .{ "ceil", c.ceil },
            .{ "sinh", c.sinh },   .{ "cosh", c.cosh },   .{ "tanh", c.tanh },   .{ "cbrt", c.cbrt },   .{ "rint", c.rint },   .{ "asinh", c.asinh },
            .{ "acosh", c.acosh }, .{ "atanh", c.atanh }, .{ "expm1", c.expm1 }, .{ "log1p", c.log1p }, .{ "erf", c.erf },     .{ "gamma", c.tgamma },
        };
        for (one) |f| if (same(f[0], name)) return .{ .f = f[1](x) };
        if (same(name, "atan")) return .{ .f = if (n > 1) c.atan2(x, y) else c.atan(x) };
        if (same(name, "hypot")) return .{ .f = c.hypot(x, y) };
        if (same(name, "fmod")) return .{ .f = c.fmod(x, y) };
        if (same(name, "copysign")) return .{ .f = c.copysign(x, y) };
        return S.fatal(1, "unknown function: {s}", .{name});
    }

    fn apply(m: *Math, op: []const u8, l: Num, r: Num) ShErr!Num {
        if (m.dead > 0) return .{ .i = 0 };
        const eq = same;
        if (l == .f or r == .f) {
            const x = l.float();
            const y = r.float();
            if (eq(op, "+")) return .{ .f = x + y };
            if (eq(op, "-")) return .{ .f = x - y };
            if (eq(op, "*")) return .{ .f = x * y };
            if (eq(op, "/")) return .{ .f = x / y };
            if (eq(op, "%")) return .{ .f = c.fmod(x, y) };
            if (eq(op, "**")) return .{ .f = c.pow(x, y) };
            const b: ?bool = if (eq(op, "<")) x < y else if (eq(op, "<=")) x <= y else if (eq(op, ">")) x > y else if (eq(op, ">=")) x >= y else if (eq(op, "==")) x == y else if (eq(op, "!=")) x != y else null;
            if (b) |t| return .{ .i = @intFromBool(t) };
        }
        const x = l.int();
        const y = r.int();
        if (eq(op, "+")) return .{ .i = x +% y };
        if (eq(op, "-")) return .{ .i = x -% y };
        if (eq(op, "*")) return .{ .i = x *% y };
        if (eq(op, "/") or eq(op, "%")) {
            if (y == 0) return S.fatal(1, "division by zero", .{});
            if (y == -1) return .{ .i = if (op[0] == '/') -%x else 0 };
            return .{ .i = if (op[0] == '/') @divTrunc(x, y) else @rem(x, y) };
        }
        if (eq(op, "**")) {
            if (y < 0) return .{ .f = c.pow(@floatFromInt(x), @floatFromInt(y)) };
            var p: i64 = 1;
            var b = x;
            var e = y;
            while (e > 0) : (e >>= 1) {
                if (e & 1 == 1) p *%= b;
                b *%= b;
            }
            return .{ .i = p };
        }
        if (eq(op, "<<")) return .{ .i = x << @intCast(@mod(y, 64)) };
        if (eq(op, ">>")) return .{ .i = x >> @intCast(@mod(y, 64)) };
        if (eq(op, "&")) return .{ .i = x & y };
        if (eq(op, "|")) return .{ .i = x | y };
        if (eq(op, "^")) return .{ .i = x ^ y };
        if (eq(op, "^^")) return .{ .i = @intFromBool((x != 0) != (y != 0)) };
        return .{ .i = @intFromBool(if (eq(op, "<")) x < y else if (eq(op, "<=")) x <= y else if (eq(op, ">")) x > y else if (eq(op, ">=")) x >= y else if (eq(op, "==")) x == y else x != y) };
    }
};
