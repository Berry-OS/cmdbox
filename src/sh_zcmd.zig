// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zcmd.zig - the builtin commands, special parameters and prompts of zsh
const std = @import("std");
const term = @import("term.zig");
const M = @import("sh_zmods.zig");
const linux = std.os.linux;
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const G = @import("sh_glob.zig");
const B = @import("sh_bash.zig");
const L = @import("sh_zle.zig");
const X = @import("sh_zcomp.zig");
const V = @import("sh_zutil.zig");
const c = @cImport({
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("pwd.h");
    @cInclude("grp.h");
    @cInclude("stdlib.h");
});
const Allocator = std.mem.Allocator;
const ShErr = S.ShErr;
const Val = Z.Val;
const same = u.same;
const Args = []const []const u8;
const Texts = std.StringHashMapUnmanaged([]const u8);

pub fn warn(name: []const u8, comptime fmt: []const u8, args: anytype) u8 {
    S.warnFrom(name, fmt, args);
    return 1;
}
fn put(m: *Texts, key: []const u8, val: []const u8) void {
    const e = m.getOrPut(u.alloc, key) catch return;
    if (e.found_existing) u.alloc.free(e.value_ptr.*) else e.key_ptr.* = S.own(key);
    e.value_ptr.* = S.own(val);
}
fn sortedKeys(a: Allocator, m: anytype) Args {
    var o = u.Vec([]const u8).init(a);
    var it = m.keyIterator();
    while (it.next()) |k| o.push(k.*);
    u.sort([]const u8, o.items, {}, u.lessText);
    return o.items;
}
fn text(a: Allocator, comptime fmt: []const u8, args: anytype) []const u8 {
    return u.allocPrint(a, fmt, args) catch "";
}

// ===================== special parameters =====================
pub var galiases: Texts = .{};
pub var saliases: Texts = .{};
var named_dirs: Texts = .{};
const MathFunc = struct { name: []const u8, min: i64, max: i64, func: []const u8, str: bool };
var math_functions = u.Vec(MathFunc).init(u.alloc); // the newest is the last one
pub fn mathFunction(name: []const u8) ?MathFunc {
    for (math_functions.items) |f| if (same(f.name, name)) return f;
    return null;
}
fn dropMath(k: usize) void {
    std.mem.copyForwards(MathFunc, math_functions.items[k..], math_functions.items[k + 1 ..]);
    math_functions.pop();
}
fn mathCommand(a: Allocator, name: []const u8, args: Args, add: bool, match: bool, str: bool) u8 {
    if (args.len == 0 or match) {
        var k = math_functions.items.len;
        while (k > 0) {
            k -= 1;
            const f = math_functions.items[k];
            const hit = args.len == 0 or for (args) |x| {
                var p = G.Pattern.init(a, x);
                if (p.matches(f.name)) break true;
            } else false;
            if (!hit) continue;
            if (!add) {
                dropMath(k);
                continue;
            }
            const other = !same(f.func, f.name);
            u.outf("functions -M{s} {s}", .{ if (f.str) "s" else "", f.name });
            if (other or f.min > 0 or f.max != -1) u.outf(" {d}", .{f.min});
            if (other or f.max != (if (f.min > 0) f.min else -1)) u.outf(" {d}", .{f.max});
            if (other) u.outf(" {s}", .{Z.quoted(a, f.func, 1, 0)});
            u.out("\n");
        }
        return 0;
    }
    if (!add) {
        for (args) |x| for (math_functions.items, 0..) |f, k| if (same(f.name, x)) {
            dropMath(k);
            break;
        };
        return 0;
    }
    for (args[0], 0..) |ch, k| if (!S.isNameChar(ch) or k == 0 and std.ascii.isDigit(ch)) return warn(name, "-M {s}: bad math function name", .{args[0]});
    var f = MathFunc{ .name = args[0], .min = if (str) 1 else 0, .max = if (str) 1 else -1, .func = args[0], .str = str };
    if (args.len > 1) {
        f.min = S.parseInt(args[1]) orelse -1;
        if (f.min < 0) return warn(name, "-M: invalid min number of arguments: {s}", .{args[1]});
        f.max = f.min;
    }
    if (args.len > 2) {
        f.max = S.parseInt(args[2]) orelse -2;
        if (f.max < -1 or f.max != -1 and f.max < f.min) return warn(name, "-M: invalid max number of arguments: {s}", .{args[2]});
    }
    if (str and (f.min != 1 or f.max != 1)) return warn(name, "-Ms: must take a single string argument", .{});
    if (args.len > 3) f.func = args[3];
    if (args.len > 4) return warn(name, "-M: too many arguments", .{});
    for (math_functions.items, 0..) |x, k| if (same(x.name, f.name)) {
        dropMath(k);
        break;
    };
    f.name = S.own(f.name);
    f.func = S.own(f.func);
    math_functions.push(f);
    return 0;
}
pub var mathfunc = false;
var modules = u.Vec([]const u8).init(u.alloc);

/// Keys that terminals of the xterm kind send, and what zshrc files ask $terminfo for.
const terminfo = [_][2][]const u8{
    .{ "bel", "\x07" },      .{ "bold", "\x1b[1m" },   .{ "civis", "\x1b[?25l" }, .{ "clear", "\x1b[H\x1b[2J" }, .{ "cnorm", "\x1b[?25h" }, .{ "colors", "256" },
    .{ "cr", "\r" },         .{ "cub1", "\x08" },      .{ "cud1", "\n" },         .{ "cuf1", "\x1b[C" },         .{ "cuu1", "\x1b[A" },     .{ "ed", "\x1b[J" },
    .{ "el", "\x1b[K" },     .{ "home", "\x1b[H" },    .{ "kbs", "\x7f" },        .{ "kcbt", "\x1b[Z" },         .{ "kcub1", "\x1bOD" },    .{ "kcud1", "\x1bOB" },
    .{ "kcuf1", "\x1bOC" },  .{ "kcuu1", "\x1bOA" },   .{ "kdch1", "\x1b[3~" },   .{ "kend", "\x1bOF" },         .{ "khome", "\x1bOH" },    .{ "kich1", "\x1b[2~" },
    .{ "knp", "\x1b[6~" },   .{ "kpp", "\x1b[5~" },    .{ "rev", "\x1b[7m" },     .{ "rmkx", "\x1b[?1l\x1b>" },  .{ "rmso", "\x1b[27m" },   .{ "rmul", "\x1b[24m" },
    .{ "sgr0", "\x1b(B\x1b[m" }, .{ "sitm", "\x1b[3m" }, .{ "smkx", "\x1b[?1h\x1b=" }, .{ "smso", "\x1b[7m" },   .{ "smul", "\x1b[4m" },    .{ "op", "\x1b[39;49m" },
};
const clang = @cImport(@cInclude("langinfo.h"));
const langinfo = blk: {
    const names = [_][]const u8{ "CODESET", "RADIXCHAR", "THOUSEP", "CRNCYSTR", "D_T_FMT", "D_FMT", "T_FMT", "T_FMT_AMPM", "AM_STR", "PM_STR", "YESEXPR", "NOEXPR" } ++
        .{ "DAY_1", "DAY_2", "DAY_3", "DAY_4", "DAY_5", "DAY_6", "DAY_7", "ABDAY_1", "ABDAY_2", "ABDAY_3", "ABDAY_4", "ABDAY_5", "ABDAY_6", "ABDAY_7" } ++
        .{ "MON_1", "MON_2", "MON_3", "MON_4", "MON_5", "MON_6", "MON_7", "MON_8", "MON_9", "MON_10", "MON_11", "MON_12" } ++
        .{ "ABMON_1", "ABMON_2", "ABMON_3", "ABMON_4", "ABMON_5", "ABMON_6", "ABMON_7", "ABMON_8", "ABMON_9", "ABMON_10", "ABMON_11", "ABMON_12" };
    var list: [names.len]struct { name: []const u8, item: c_int } = undefined;
    for (names, 0..) |n, i| list[i] = .{ .name = n, .item = @field(clang, n) };
    break :blk list;
};
const reserved = [_][]const u8{ "do", "done", "esac", "then", "elif", "else", "fi", "for", "case", "if", "while", "function", "repeat", "time", "until", "select", "coproc", "nocorrect", "foreach", "end", "!", "[[", "{", "}", "declare", "export", "float", "integer", "local", "readonly", "typeset" };

/// Names whose elements are looked up one at a time.
pub fn single(name: []const u8) bool {
    for ([_][]const u8{ "commands", "functions", "aliases", "galiases", "saliases", "options", "builtins", "terminfo", "termcap", "nameddirs", "parameters", "modules", "history", "userdirs", "widgets", "langinfo", "dis_aliases", "dis_galiases", "dis_saliases", "dis_functions", "dis_builtins", "functions_source", "dis_functions_source", "usergroups" }) |x| if (same(x, name)) return !S.vars.contains(name) and (name[0] != 'l' or loaded("zsh/langinfo"));
    return false;
}
pub fn element(a: Allocator, name: []const u8, key: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, name, "functions_source")) {
        if (!(if (name[0] == 'd') off_funcs else S.funcs).contains(key)) return null;
        return S.func_source.get(key) orelse "";
    }
    if (same(name, "usergroups")) return if (c.getgrnam(u.zstr(key))) |g| S.fmtU(a, g.*.gr_gid) else null;
    switch (name[0]) {
        'd' => return switch (name[4]) {
            'a' => off_aliases.get(key),
            'g' => off_galiases.get(key),
            's' => off_saliases.get(key),
            'f' => if (off_funcs.get(key)) |body| bodyText(a, body) else null,
            else => if (isBuiltin(key) and S.isDisabled(key)) "defined" else null,
        },
        'c' => return if (std.mem.indexOfScalar(u8, key, '/') == null) (if (S.hashed.get(key)) |h| h.path else S.findCmd(a, key, S.getVar("PATH") orelse "")) else null,
        'f' => return if (S.funcs.get(key)) |body| bodyText(a, body) else null,
        'a' => return S.aliases.get(key),
        'g' => return galiases.get(key),
        's' => return saliases.get(key),
        'o' => return if (Z.findOption(key)) |o| (if (Z.opt(o.opt) == o.value) "on" else "off") else null,
        'b' => return if (isBuiltin(key)) "defined" else null,
        't' => {
            if (same(key, "colors") or same(key, "Co")) return S.fmtU(a, colorCount());
            for (terminfo) |t| if (same(t[0], key)) return t[1];
            return null;
        },
        'n' => return named_dirs.get(key),
        'l' => {
            for (langinfo) |t| if (same(t.name, key)) return std.mem.span(clang.nl_langinfo(t.item));
            return null;
        },
        'p' => {
            const t = Z.typeOf(a, key);
            return if (t.len > 0) t else null;
        },
        'm' => return if (loaded(key)) "loaded" else null,
        'h' => return B.historyEntry(S.parseInt(key) orelse return null),
        'u' => return if (c.getpwnam(u.zstr(key))) |pw| a.dupe(u8, std.mem.span(pw.*.pw_dir)) catch null else null,
        'w' => return L.widgetText(a, key),
        else => return null,
    }
}
fn bodyText(a: Allocator, body: *P.Node) []const u8 {
    if (body.kind == .autoload) return "builtin autoload -XU";
    var o = u.Vec(u8).init(a);
    @import("sh_zprint.zig").inner(&o, body);
    return std.mem.trimEnd(u8, o.items, "\n");
}

pub fn special(a: Allocator, name: []const u8) ?Val {
    const eq = same;
    if (single(name)) {
        bring(if (same(name, "widgets")) "zsh/zleparameter" else if (same(name, "terminfo") or same(name, "termcap") or same(name, "langinfo")) text(a, "zsh/{s}", .{name}) else "zsh/parameter");
        const keys: Args = if (std.mem.endsWith(u8, name, "functions_source"))
            sortedKeys(a, if (name[0] == 'd') off_funcs else S.funcs)
        else if (same(name, "usergroups")) groupNames(a) else switch (name[0]) {
            'd' => switch (name[4]) {
                'a' => sortedKeys(a, off_aliases),
                'g' => sortedKeys(a, off_galiases),
                's' => sortedKeys(a, off_saliases),
                'f' => sortedKeys(a, off_funcs),
                else => blk: {
                    var o = u.Vec([]const u8).init(a);
                    for (builtin_names) |x| if (S.isDisabled(x)) o.push(x);
                    break :blk o.items;
                },
            },
            'c' => {
                var seen: Texts = .{};
                var known = S.hashed.iterator();
                while (known.next()) |h| seen.put(a, h.key_ptr.*, h.value_ptr.path) catch {};
                var it = std.mem.splitScalar(u8, S.getVar("PATH") orelse "", ':');
                while (it.next()) |dir| {
                    var ents = u.Vec(u.DirEnt).init(a);
                    if (u.listDir(dir, &ents)) for (ents.items) |en| {
                        const n = std.mem.sliceTo(en.name, 0);
                        if (n[0] != '.' and !seen.contains(n)) seen.put(a, n, text(a, "{s}/{s}", .{ dir, n })) catch {};
                    };
                }
                const names = sortedKeys(a, seen);
                var paths = u.Vec([]const u8).init(a);
                for (names) |n| paths.push(seen.get(n).?);
                return .{ .arr = true, .keys = names, .list = paths.items };
            },
            'f' => sortedKeys(a, S.funcs),
            'a' => sortedKeys(a, S.aliases),
            'g' => sortedKeys(a, galiases),
            's' => sortedKeys(a, saliases),
            'o' => blk: {
                var o = u.Vec([]const u8).init(a);
                for (std.meta.fieldNames(Z.Opt)) |n| o.push(n);
                break :blk o.items;
            },
            'b' => &builtin_names,
            't' => blk: {
                var o = u.Vec([]const u8).init(a);
                for (terminfo) |t| o.push(t[0]);
                break :blk o.items;
            },
            'n' => sortedKeys(a, named_dirs),
            'l' => blk: {
                var o = u.Vec([]const u8).init(a);
                for (langinfo) |t| o.push(t.name);
                break :blk o.items;
            },
            'p' => blk: {
                var all: Texts = .{};
                for (S.sortedVarNames(a)) |n| all.put(a, n, "") catch {};
                for (Z.special_types) |t| if (std.mem.indexOf(u8, t[1], "-hide") != null or Z.fetch(a, t[0]).set) all.put(a, t[0], "") catch {};
                for (Z.local_types) |t| if (Z.localType(t[0]) != null) all.put(a, t[0], "") catch {};
                for ([_][]const u8{ "_", "!", "#", "$", "*", "-", "0", "?", "@" }) |n| all.put(a, n, "") catch {};
                break :blk sortedKeys(a, all);
            },
            'm' => modules.items,
            'h' => B.historyNumbers(a),
            'w' => L.widgetNames(a),
            'u' => blk: {
                var o = u.Vec([]const u8).init(a);
                c.setpwent();
                while (c.getpwent()) |pw| o.push(a.dupe(u8, std.mem.span(pw.*.pw_name)) catch break);
                c.endpwent();
                break :blk o.items;
            },
            else => &.{},
        };
        var vals = u.Vec([]const u8).init(a);
        for (keys) |k| vals.push(element(a, name, k) orelse "");
        return .{ .arr = true, .keys = keys, .list = vals.items };
    }
    var o = u.Vec([]const u8).init(a);
    if (eq(name, "pipestatus")) {
        for (S.pipestatus[0..S.pipestatus_n]) |x| o.push(S.fmtU(a, x));
    } else if (eq(name, "funcstack")) {
        var k = S.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = S.frames.items[k];
            if (k == 0 and same(f.name, "main")) break;
            o.push(frameName(f));
        }
    } else if (eq(name, "funcfiletrace") or eq(name, "functrace") or eq(name, "funcsourcetrace")) {
        var k = S.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = S.frames.items[k];
            if (k == 0 and same(f.name, "main")) break;
            const outer = if (k > 0) S.frames.items[k - 1] else null;
            const caller = if (outer) |x| frameName(x) else S.arg0;
            const direct = outer == null or same(outer.?.name, "source") or same(outer.?.name, "main");
            o.push(if (name[4] == 's')
                text(a, "{s}:{d}", .{ f.source, f.file_line })
            else if (same(name, "functrace") or direct)
                text(a, "{s}:{d}", .{ caller, f.line })
            else
                text(a, "{s}:{d}", .{ outer.?.source, (outer.?.file_line + f.line) -| @intFromBool(outer.?.eval) }));
        }
    } else if (eq(name, "sysparams")) {
        if (!loaded("zsh/system")) return null;
        o.pushSlice(&.{ S.fmtU(a, linux.getpid()), S.fmtU(a, linux.getppid()), S.fmtU(a, S.procSubstPid()) });
        return .{ .arr = true, .keys = &.{ "pid", "ppid", "procsubstpid" }, .list = o.items };
    } else if (eq(name, "dirstack")) {
        o.pushSlice(S.dstack.items);
    } else if (eq(name, "reswords")) {
        for (reserved) |x| if (!P.wordOff(x)) o.push(x);
    } else if (eq(name, "dis_reswords")) {
        o.pushSlice(P.words_off.items);
    } else if (eq(name, "patchars") or eq(name, "dis_patchars")) {
        for (pattern_signs) |x| if (contains(off_patterns.items, x) == (name[0] == 'd')) o.push(x);
    } else if (eq(name, "watch")) {
        var it = std.mem.tokenizeScalar(u8, S.getVar("WATCH") orelse "", ':');
        while (it.next()) |x| o.push(x);
    } else if (eq(name, "zsh_scheduled_events")) {
    } else if (eq(name, "historywords")) {
        return .{ .arr = true };
    } else if (eq(name, "signals")) {
        for (u.signals) |s| o.push(if (same(s, "ABRT")) "IOT" else if (same(s, "IO")) "POLL" else s);
        o.pushSlice(&.{ "ZERR", "DEBUG" });
    } else if (eq(name, "epochtime")) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        o.push(S.fmtU(a, ts.sec));
        o.push(S.fmtU(a, ts.nsec));
    } else if (eq(name, "zsh_eval_context")) {
        o.pushSlice(S.contexts.items);
    } else if (eq(name, "keymaps")) {
        o.pushSlice(L.keymapNames(a));
    } else if (eq(name, "jobstates") or eq(name, "jobtexts") or eq(name, "jobdirs")) {
        var keys = u.Vec([]const u8).init(a);
        for (S.jobs.items) |j| if (j.num > 0 and j.state != .done) {
            keys.push(S.fmtU(a, j.num));
            o.push(if (name[3] == 't') j.cmd else if (name[3] == 'd') S.curDir(a) else text(a, "{s}:+:{d}={s}", .{ if (j.state == .stopped) "suspended" else "running", j.pid, if (j.state == .stopped) "suspended" else "running" }));
        };
        return .{ .arr = true, .keys = keys.items, .list = o.items };
    } else return .{ .arr = true, .list = L.list(a, name) orelse return null };
    return .{ .arr = true, .list = o.items };
}

/// Scalars that the shell itself knows.
pub fn variable(a: Allocator, name: []const u8) ?[]const u8 {
    const eq = same;
    if (eq(name, "status")) return S.fmtU(a, S.last_status);
    if (eq(name, "ARGC")) return S.fmtU(a, S.pos_args.items.len);
    if (eq(name, "GID")) return S.fmtU(a, linux.getgid());
    if (eq(name, "EGID")) return S.fmtU(a, linux.getegid());
    if (eq(name, "TTY")) return if (c.ttyname(0)) |t| std.mem.span(t) else "";
    if (eq(name, "HISTCMD")) return S.fmtU(a, B.historyNext());
    if (eq(name, "ZSH_SUBSHELL")) return S.fmtU(a, S.subshell_level);
    if (eq(name, "ZSH_NAME")) return "zsh";
    if (eq(name, "USERNAME")) return userName(a);
    if (eq(name, "EPOCHREALTIME")) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        return text(a, "{d}.{d:0>9}", .{ @as(i64, ts.sec), @as(u32, @intCast(ts.nsec)) });
    }
    if (eq(name, "ERRNO")) return "0";
    if (eq(name, "prompt") or eq(name, "PROMPT")) return S.getVar("PS1");
    if (eq(name, "PROMPT2") or eq(name, "PROMPT3") or eq(name, "PROMPT4")) return S.getVar(if (name[6] == '2') "PS2" else if (name[6] == '3') "PS3" else "PS4");
    if (eq(name, "HISTCHARS") or eq(name, "histchars")) return S.getVar(if (name[0] == 'h') "HISTCHARS" else "histchars") orelse "!^#";
    if (eq(name, "WATCH") or eq(name, "KEYBOARD_HACK")) return "";
    if (eq(name, "FUNCNEST")) return "500";
    if (eq(name, "TRY_BLOCK_ERROR") or eq(name, "TRY_BLOCK_INTERRUPT")) return "-1";
    if (eq(name, "TTYIDLE")) return "-1";
    if (eq(name, "COLUMNS")) return S.fmtU(a, if (term.size()) |z| z.col else 0);
    if (eq(name, "LINES")) return S.fmtU(a, if (term.size()) |z| z.row else 0);
    if (eq(name, "ZSH_EVAL_CONTEXT")) return std.mem.join(a, ":", (special(a, "zsh_eval_context") orelse return "").list) catch "";
    if (eq(name, "RPS1")) return S.getVar("RPROMPT");
    return L.get(a, name);
}
fn userName(a: Allocator) []const u8 {
    return if (c.getpwuid(c.geteuid())) |pw| a.dupe(u8, std.mem.span(pw.*.pw_name)) catch "" else "";
}

pub fn setSpecial(a: Allocator, name: []const u8, list: Args) bool {
    if (L.setList(name, list)) return true;
    if (same(name, "dirstack")) {
        S.dstack.items.len = 0;
        for (list) |x| S.dstack.push(S.own(x));
        return true;
    }
    if (single(name)) {
        var i: usize = 0;
        while (i + 1 < list.len) : (i += 2) _ = setSpecialPart(a, name, list[i], list[i + 1]);
        return true;
    }
    return false;
}
/// aliases[x]=y and the like; null: an ordinary parameter
pub fn setSpecialPart(a: Allocator, name: []const u8, sub: []const u8, val: []const u8) ?bool {
    if (!single(name)) return null;
    const key = S.quotedText(a, sub);
    switch (name[0]) {
        'a' => put(&S.aliases, key, val),
        'g' => put(&galiases, key, val),
        's' => put(&saliases, key, val),
        'n' => put(&named_dirs, key, val),
        'c' => S.remember(key, val, 0),
        'o' => if (Z.findOption(key)) |o| Z.setOpt(o.opt, same(val, "on") == o.value) else return warn("options", "no such option: {s}", .{key}) == 0,
        'f' => return S.evalString(text(a, "function {s} {{\n{s}\n}}", .{ Z.quoted(a, key, 1, 0), val })) == 0,
        else => return warn(name, "read-only variable: {s}", .{name}) == 0,
    }
    return true;
}

// ===================== prompts =====================
pub fn absolute(a: Allocator, path: []const u8, real: bool) []const u8 {
    const full = S.normalizePath(a, if (path.len > 0 and path[0] == '/') path else std.mem.concat(a, u8, &.{ S.curDir(a), "/", path }) catch path);
    if (!real) return full;
    if (c.realpath(u.zstr(full).ptr, null)) |r| {
        defer c.free(r);
        return a.dupe(u8, std.mem.span(r)) catch full;
    }
    return full;
}
/// ~ and the names of `hash -d` for the start of a path.
pub fn tildeName(a: Allocator, path: []const u8) []const u8 {
    var best: []const u8 = "";
    var name: []const u8 = "";
    const home = S.getVar("HOME") orelse "";
    if (home.len > 1 and below(path, home)) best = home;
    var it = named_dirs.iterator();
    while (it.next()) |e| if (e.value_ptr.*.len > best.len and below(path, e.value_ptr.*)) {
        best = e.value_ptr.*;
        name = e.key_ptr.*;
    };
    if (best.len == 0) return path;
    return std.mem.concat(a, u8, &.{ "~", name, path[best.len..] }) catch path;
}
fn below(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}
pub fn namedDir(name: []const u8) ?[]const u8 {
    return named_dirs.get(name);
}

fn lastParts(path: []const u8, n: i64) []const u8 {
    if (n == 0) return path;
    if (n < 0) {
        // that many from the start
        var left = -n;
        for (path, 0..) |ch, i| if (ch == '/' and i > 0) {
            left -= 1;
            if (left == 0) return path[0..i];
        };
        return path;
    }
    var left = n;
    var i = path.len;
    while (i > 0) : (i -= 1) if (path[i - 1] == '/') {
        left -= 1;
        // the root counts as nothing: /usr is one part
        if (left == 0) return if (i == path.len or i == 1) path else path[i..];
    };
    return path;
}

pub fn strftime(a: Allocator, format0: []const u8, when: i64) []const u8 {
    var o = u.Vec(u8).init(a);
    var t: c.time_t = @intCast(when);
    const tm = c.localtime(&t);
    var i: usize = 0;
    while (i < format0.len) : (i += 1) {
        if (format0[i] != '%' or i + 1 >= format0.len) {
            o.push(format0[i]);
            continue;
        }
        i += 1;
        const n: ?c_int = switch (format0[i]) {
            'f' => tm.*.tm_mday,
            'K' => tm.*.tm_hour,
            'L' => @mod(tm.*.tm_hour + 11, 12) + 1,
            else => null,
        };
        if (n) |x| {
            o.pushSlice(S.fmtU(a, x));
            continue;
        }
        if (format0[i] == '.') {
            o.pushSlice("000");
            continue;
        }
        var buf: [256]u8 = undefined;
        const one = [_:0]u8{ '%', format0[i] };
        const len = c.strftime(&buf, buf.len, &one, tm);
        o.pushSlice(buf[0..len]);
    }
    return o.items;
}

/// How many colors the terminal has, by the name of its kind.
pub fn colorCount() u32 {
    const t = S.getVar("TERM") orelse "";
    const first = t[0 .. std.mem.indexOfAny(u8, t, "-.") orelse t.len];
    const few = [_][]const u8{ "xterm", "linux", "screen", "tmux", "ansi", "rxvt", "cygwin", "putty", "konsole", "eterm", "dtterm" };
    if (std.mem.indexOf(u8, t, "256") != null or std.mem.indexOf(u8, t, "direct") != null) return 256;
    if (t.len == 0 or same(t, "dumb") or std.mem.startsWith(u8, t, "vt")) return 256; // unknown: take what is asked for
    if (!same(first, t) and same(first, "xterm") and !same(t, "xterm-color")) return 256; // xterm-kitty and others
    for (few) |x| if (same(first, x)) return 8;
    return 256;
}
const Prompt = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    o: u.Vec(u8),
    nested: usize = 0, // %{ in %{
    bold: bool = false,
    under: bool = false,
    stand: bool = false,
    fg: []const u8 = "",
    bg: []const u8 = "",
    cut_from: ?usize = null, // where a truncated part starts
    cut_n: usize = 0,
    cut_text: []const u8 = "",
    cut_left: bool = true,

    fn sgr(p: *Prompt, code: []const u8) void {
        p.o.pushSlice("\x01\x1b[");
        p.o.pushSlice(code);
        p.o.pushSlice("m\x02");
    }
    /// The codes for a color name, number or #rrggbb.
    fn color(p: *Prompt, spec: []const u8, back: bool) []const u8 {
        const base: u32 = if (back) 40 else 30;
        const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
        for (names, 0..) |n, k| if (spec.len >= 3 and std.mem.startsWith(u8, n, spec) or same(n, spec)) return S.fmtU(p.a, base + k);
        if (spec.len == 7 and spec[0] == '#') {
            var rgb: [3]u8 = undefined;
            _ = std.fmt.hexToBytes(&rgb, spec[1..]) catch return S.fmtU(p.a, base + 9);
            return text(p.a, "{d};2;{d};{d};{d}", .{ base + 8, rgb[0], rgb[1], rgb[2] });
        }
        if (spec.len == 4 and spec[0] == '#') {
            const x = std.fmt.parseInt(u32, spec[1..], 16) catch return S.fmtU(p.a, base + 9);
            return text(p.a, "{d};2;{d};{d};{d}", .{ base + 8, (x >> 8) * 17, (x >> 4 & 15) * 17, (x & 15) * 17 });
        }
        const n = std.fmt.parseInt(u32, spec, 10) catch return S.fmtU(p.a, base + 9);
        if (n > 255 or n > 7 and n >= colorCount()) return S.fmtU(p.a, base + 9);
        return if (n < 8) S.fmtU(p.a, base + n) else if (n < 16) S.fmtU(p.a, base + 60 + n - 8) else text(p.a, "{d};5;{d}", .{ base + 8, n });
    }
    fn braces(p: *Prompt) ?[]const u8 {
        if (p.i >= p.s.len or p.s[p.i] != '{') return null;
        const e = std.mem.indexOfScalarPos(u8, p.s, p.i, '}') orelse return null;
        defer p.i = e + 1;
        return p.s[p.i + 1 .. e];
    }
    fn endCut(p: *Prompt) void {
        const from = p.cut_from orelse return;
        p.cut_from = null;
        const t = p.a.dupe(u8, p.o.items[from..]) catch return;
        // characters that show, not counting what is between \x01 and \x02
        var n: usize = 0;
        var hidden = false;
        var i: usize = 0;
        const wide = S.isWide(t);
        while (i < t.len) : (i += S.charLen(t, i, wide)) {
            if (t[i] == 1) hidden = true else if (t[i] == 2) hidden = false else if (t[i] == 3) n += 1 else if (!hidden) n += term.char(t[i..]).width;
        }
        if (n <= p.cut_n) return;
        const keep = p.cut_n -| term.width(p.cut_text);
        p.o.items.len = from;
        if (p.cut_left) p.o.pushSlice(p.cut_text);
        var k: usize = 0;
        i = 0;
        hidden = false;
        while (i < t.len) {
            const len = S.charLen(t, i, wide);
            if (t[i] == 1) hidden = true;
            if (hidden or t[i] == 2 or t[i] == 3) {
                k += @intFromBool(t[i] == 3);
                p.o.pushSlice(t[i..][0..len]);
            } else {
                const w = term.char(t[i..]).width;
                if (if (p.cut_left) k >= n - keep else k + w <= keep) p.o.pushSlice(t[i..][0..len]);
                k += w;
            }
            if (t[i] == 2) hidden = false;
            i += len;
        }
        if (!p.cut_left) p.o.pushSlice(p.cut_text);
    }

    fn condition(p: *Prompt, n0: ?i64, ch: u8) bool {
        const n = n0 orelse 0;
        const cwd = S.curDir(p.a);
        return switch (ch) {
            '?' => S.last_status == n,
            '#' => c.geteuid() == n,
            '!' => c.geteuid() == 0,
            'j' => blk: {
                var k: i64 = 0;
                for (S.jobs.items) |j| k += @intFromBool(j.num > 0 and j.state != .done);
                break :blk k >= n;
            },
            'l' => blk: {
                // the columns that are in use on this line
                var used: i64 = 0;
                var i = if (std.mem.lastIndexOfScalar(u8, p.o.items, '\n')) |x| x + 1 else 0;
                var hidden = false;
                const wide = S.isWide(p.o.items);
                while (i < p.o.items.len) : (i += S.charLen(p.o.items, i, wide)) switch (p.o.items[i]) {
                    1 => hidden = true,
                    3 => used += 1,
                    2 => hidden = false,
                    else => if (!hidden) {
                        used += @intCast(term.char(p.o.items[i..]).width);
                    },
                };
                if (n0 != null and n0.? < 0) used = (S.parseInt(S.lookup(p.a, "COLUMNS") orelse "80") orelse 80) - used;
                break :blk used >= @abs(n);
            },
            '/', 'C' => std.mem.count(u8, if (same(cwd, "/")) "" else cwd, "/") >= n,
            '~', '.', 'c' => blk: {
                const d = tildeName(p.a, cwd);
                break :blk std.mem.count(u8, if (same(d, "/")) "" else d, "/") + @intFromBool(d.len > 0 and d[0] == '~') >= n;
            },
            'L' => (S.parseInt(S.getVar("SHLVL") orelse "0") orelse 0) >= n,
            'v' => Z.fetch(p.a, "psvar").list.len >= n,
            'V' => blk: {
                const l = Z.fetch(p.a, "psvar").list;
                break :blk n >= 1 and n <= l.len and l[@intCast(n - 1)].len > 0;
            },
            'S' => @divFloor(S.Seconds.now() - S.seconds.start, std.time.ns_per_s) >= n,
            'g' => c.getegid() == n,
            '_' => S.pending_text.len > 0,
            'T', 't', 'd', 'D', 'w' => blk: {
                var t: c.time_t = @intCast(u.nowSecs());
                const tm = c.localtime(&t);
                break :blk n == switch (ch) {
                    'T' => tm.*.tm_hour,
                    't' => tm.*.tm_min,
                    'd' => tm.*.tm_mday,
                    'D' => tm.*.tm_mon,
                    else => tm.*.tm_wday,
                };
            },
            else => false,
        };
    }

    /// Up to one of the characters of `stop`; what is not `live` is only skipped.
    fn run(p: *Prompt, stop: u8, live: bool) void {
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            if (stop != 0 and ch == stop) return;
            p.i += 1;
            if (ch == '!' and Z.opt(.promptbang)) {
                if (p.i < p.s.len and p.s[p.i] == '!') p.i += 1 else {
                    if (live) p.o.pushSlice(S.fmtU(p.a, B.historyNext()));
                    continue;
                }
            }
            if (ch != '%' or p.i >= p.s.len) {
                if (live) p.o.push(ch);
                continue;
            }
            p.item(live);
        }
    }
    fn item(p: *Prompt, live: bool) void {
        const a = p.a;
        var n: ?i64 = null;
        const from = p.i;
        if (p.s[p.i] == '-' and p.i + 1 < p.s.len and std.ascii.isDigit(p.s[p.i + 1])) p.i += 1;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (p.i > from) n = std.fmt.parseInt(i64, p.s[from..p.i], 10) catch null;
        if (p.i >= p.s.len) return;
        const ch = p.s[p.i];
        p.i += 1;
        if (ch == '(') {
            var m: ?i64 = n;
            const f2 = p.i;
            if (p.i < p.s.len and p.s[p.i] == '-') p.i += 1;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i > f2) m = std.fmt.parseInt(i64, p.s[f2..p.i], 10) catch m;
            if (p.i + 1 >= p.s.len) return;
            const yes = p.condition(m, p.s[p.i]);
            const sep = p.s[p.i + 1];
            p.i += 2;
            p.run(sep, live and yes);
            p.i = @min(p.i + 1, p.s.len);
            p.run(')', live and !yes);
            p.i = @min(p.i + 1, p.s.len);
            return;
        }
        if (ch == '<' or ch == '>' or ch == '[') {
            // %10<...<text: the text that follows gets at most so many characters
            const close: u8 = if (ch == '[') ']' else ch;
            const e = std.mem.indexOfScalarPos(u8, p.s, p.i, close) orelse return;
            const t = p.s[p.i..e];
            p.i = e + 1;
            if (!live) return;
            p.endCut();
            if (n == null or n.? <= 0) return;
            p.cut_from = p.o.items.len;
            p.cut_n = @intCast(n.?);
            p.cut_text = t;
            p.cut_left = ch != '>';
            return;
        }
        const arg: ?[]const u8 = switch (ch) {
            'D', 'F', 'K', 'H' => p.braces(),
            else => null,
        };
        if (!live) return;
        const cwd = S.curDir(a);
        const now = u.nowSecs();
        switch (ch) {
            '%', ')' => p.o.push(ch),
            'n' => p.o.pushSlice(userName(a)),
            'm', 'M' => {
                var buf: [65]u8 = @splat(0);
                _ = c.gethostname(&buf, 64);
                const host = a.dupe(u8, std.mem.sliceTo(&buf, 0)) catch "";
                if (ch == 'M') return p.o.pushSlice(host);
                var end: usize = 0;
                var left = @max(n orelse 1, 1);
                while (end < host.len) : (end += 1) if (host[end] == '.') {
                    left -= 1;
                    if (left == 0) break;
                };
                p.o.pushSlice(host[0..end]);
            },
            'l', 'y' => {
                const t = if (c.ttyname(0)) |x| std.mem.span(x) else "()";
                p.o.pushSlice(if (std.mem.startsWith(u8, t, "/dev/tty") and ch == 'l') t[8..] else if (std.mem.startsWith(u8, t, "/dev/")) t[5..] else t);
            },
            '#' => p.o.push(if (c.geteuid() == 0) '#' else '%'),
            '?' => p.o.pushSlice(S.fmtU(a, S.last_status)),
            '_', '^' => {
                const l = openParts(a, S.pending_text);
                const k: usize = if (n) |x| @intCast(@min(@abs(x), l.len)) else l.len;
                p.o.pushSlice(std.mem.join(a, " ", if ((n orelse 0) < 0) l[0..k] else l[l.len - k ..]) catch "");
            },
            'd', '/' => p.o.pushSlice(lastParts(cwd, n orelse 0)),
            '~' => p.o.pushSlice(lastParts(tildeName(a, cwd), n orelse 0)),
            'c', '.' => p.o.pushSlice(lastParts(tildeName(a, cwd), n orelse 1)),
            'C' => p.o.pushSlice(lastParts(cwd, n orelse 1)),
            'e' => p.o.pushSlice(S.fmtU(a, S.func_depth + S.source_depth)),
            'h', '!' => p.o.pushSlice(S.fmtU(a, B.historyNext() - @intFromBool(!S.interactive and B.historyNext() > 0))),
            'I' => p.o.pushSlice(S.fmtU(a, S.fileLine(S.lineNow()) + @intFromBool(S.frames.items.len > 0 and S.frames.items[S.frames.items.len - 1].eval))), // zsh counts one too many in eval
            'i' => p.o.pushSlice(S.lookup(a, "LINENO") orelse ""),
            'j' => {
                var k: usize = 0;
                for (S.jobs.items) |j| k += @intFromBool(j.num > 0 and j.state != .done);
                p.o.pushSlice(S.fmtU(a, k));
            },
            'L' => p.o.pushSlice(S.getVar("SHLVL") orelse "1"),
            'N' => p.o.pushSlice(if (S.frames.items.len > 0 and !same(S.frames.items[S.frames.items.len - 1].name, "main")) frameName(S.frames.items[S.frames.items.len - 1]) else S.script_name),
            'x' => p.o.pushSlice(if (S.cur_source.len > 0) S.cur_source else S.script_name),
            'D' => p.o.pushSlice(strftime(a, arg orelse "%y-%m-%d", now)),
            'T' => p.o.pushSlice(strftime(a, "%K:%M", now)),
            't', '@' => p.o.pushSlice(strftime(a, "%L:%M%p", now)),
            '*' => p.o.pushSlice(strftime(a, "%K:%M:%S", now)),
            'w' => p.o.pushSlice(strftime(a, "%a %f", now)),
            'W' => p.o.pushSlice(strftime(a, "%m/%d/%y", now)),
            'v' => {
                const l = Z.fetch(a, "psvar").list;
                const k = n orelse 1;
                if (k >= 1 and k <= l.len) p.o.pushSlice(l[@intCast(k - 1)]);
            },
            'B' => {
                p.bold = true;
                p.sgr("1");
            },
            'b' => {
                p.bold = false;
                p.sgr("0");
                if (p.under) p.sgr("4");
                if (p.stand) p.sgr("7");
                if (p.fg.len > 0) p.sgr(p.fg);
                if (p.bg.len > 0) p.sgr(p.bg);
            },
            'U', 'u' => {
                p.under = ch == 'U';
                p.sgr(if (p.under) "4" else "24");
            },
            'S', 's' => {
                p.stand = ch == 'S';
                p.sgr(if (p.stand) "7" else "27");
            },
            'F', 'K' => {
                const code = p.color(arg orelse S.fmtU(a, n orelse 9), ch == 'K');
                (if (ch == 'F') &p.fg else &p.bg).* = code;
                p.sgr(code);
            },
            'f' => {
                p.fg = "";
                p.sgr("39");
            },
            'k' => {
                p.bg = "";
                p.sgr("49");
            },
            'E' => p.o.pushSlice("\x01\x1b[K\x02"),
            // \x03 stands for a column that the text inside of %{ %} takes
            '{' => {
                p.nested += 1;
                if (p.nested == 1) p.o.push(1);
                if (n) |k| if (k > 0) p.o.pushN(3, @intCast(@min(k, 1000)));
            },
            '}' => {
                if (p.nested == 1) p.o.push(2);
                p.nested -|= 1;
            },
            'G' => p.o.pushN(3, @intCast(std.math.clamp(n orelse 1, 1, 1000))),
            'H' => {},
            else => {},
        }
    }
};

/// A prompt with \x01 and \x02 around what does not move the cursor.
pub fn promptMarked(a: Allocator, s0: []const u8) []const u8 {
    var s = s0;
    if (Z.opt(.promptsubst)) {
        const saved = S.last_status;
        s = S.quotedText(a, s);
        S.last_status = saved;
    }
    if (!Z.opt(.promptpercent)) return s;
    var p = Prompt{ .a = a, .s = s, .o = u.Vec(u8).init(a) };
    p.run(0, true);
    p.endCut();
    return p.o.items;
}
pub fn unmarked(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    for (s) |ch| if (ch == 0 or ch > 3) o.push(ch);
    return o.items;
}
/// For print -P and ${(%)x}.
pub fn promptPlain(a: Allocator, s: []const u8) []const u8 {
    const subst = Z.opt(.promptsubst);
    Z.on[@intFromEnum(Z.Opt.promptsubst)] = false;
    defer Z.on[@intFromEnum(Z.Opt.promptsubst)] = subst;
    return unmarked(a, promptMarked(a, s));
}

/// precmd, preexec, chpwd, zshexit, and the functions that add-zsh-hook adds to them
pub fn hook(name: []const u8, args: Args) void {
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var names = u.Vec([]const u8).init(a);
    names.push(name);
    if (S.vars.contains(text(a, "{s}_functions", .{name}))) for (Z.fetch(a, text(a, "{s}_functions", .{name})).list) |x| names.push(a.dupe(u8, x) catch continue);
    const saved = S.last_status;
    defer S.last_status = saved;
    for (names.items) |f| if (S.funcs.get(f)) |body| {
        var argv = u.Vec([]const u8).init(a);
        argv.push(f);
        argv.pushSlice(args);
        S.last_status = saved;
        _ = S.callFunction(body, argv.items);
        if (S.flow != .none) return;
    };
}

// ===================== builtin commands =====================
pub const builtin_names = [_][]const u8{
    "-", ".", ":", "compadd", "compset", "comparguments", "compdescribe", "compvalues", "comptags", "comptry", "compquote", "compgroups", "compfiles", "add-zsh-hook", "alias", "autoload", "bg", "bindkey", "break", "builtin", "bye", "cd", "chdir", "command", "compaudit", "compdef", "compinit", "continue",
    "declare", "dirs", "disable", "disown", "echo", "echotc", "echoti", "emulate", "enable", "eval", "exec", "exit", "export", "false", "fc", "fg", "float", "functions", "getln", "getopts",
    "hash", "history", "integer", "is-at-least", "jobs", "kill", "let", "limit", "local", "log", "logout", "noglob", "popd", "print", "printf", "pushd", "pushln", "pwd", "r", "read", "readonly", "rehash",
    "return", "sched", "set", "setopt", "shift", "source", "stat", "strftime", "suspend", "test", "times", "trap", "true", "ttyctl", "type", "typeset", "ulimit", "umask", "unalias", "unfunction", "unhash",
    "unlimit", "unset", "unsetopt", "vared", "wait", "whence", "where", "which", "zcompile", "zformat", "zle", "zmodload", "zparseopts", "zrecompile", "zregexparse", "zstat", "zstyle", "[", "sysopen", "sysread", "syswrite", "syserror",
};
const module_commands = std.StaticStringMap([]const u8).initComptime(.{ .{ "zselect", "zsh/zselect" }, .{ "zpty", "zsh/zpty" }, .{ "ztcp", "zsh/net/tcp" }, .{ "zsocket", "zsh/net/socket" }, .{ "pcre_compile", "zsh/pcre" }, .{ "pcre_match", "zsh/pcre" }, .{ "pcre_study", "zsh/pcre" } });
pub fn isBuiltin(name: []const u8) bool {
    if (same(name, "stat")) return loaded("zsh/stat");
    if (module_commands.get(name)) |m| return loaded(m);
    if (std.mem.startsWith(u8, name, "zf_")) return loaded("zsh/files") and for ([_][]const u8{ "chgrp", "chmod", "chown", "ln", "mkdir", "mv", "rm", "rmdir", "sync" }) |x| {
        if (same(x, name[3..])) break true;
    } else false;
    for (builtin_names) |x| if (same(x, name)) return true;
    return false;
}

/// The commands that zsh has or that differ in it; null: the engine's own will do.
pub fn run(a: Allocator, argv: Args) ?u8 {
    const name = argv[0];
    const args = argv[1..];
    const map = std.StaticStringMap(*const fn (Allocator, []const u8, Args) u8).initComptime(.{
        .{ "print", print },           .{ "echo", echo },              .{ "pushln", print },        .{ "setopt", setopt },         .{ "unsetopt", setopt },
        .{ "set", set },               .{ "emulate", emulate },        .{ "autoload", autoload },   .{ "functions", functions },   .{ "unfunction", unfunction },
        .{ "typeset", typeset },       .{ "declare", typeset },        .{ "local", typeset },       .{ "integer", typeset },       .{ "float", typeset },
        .{ "export", typeset },        .{ "readonly", typeset },       .{ "whence", whence },       .{ "which", whence },          .{ "where", whence },
        .{ "type", whence },           .{ "command", command },        .{ "zmodload", zmodload },   .{ "zstyle", zstyle },         .{ "bindkey", L.bindkey },
        .{ "zle", L.zle },               .{ "vared", vared },            .{ "zparseopts", zparseopts }, .{ "strftime", strftimeCmd }, .{ "stat", zstat },
        .{ "zstat", zstat },           .{ "alias", alias },            .{ "unalias", unalias },     .{ "hash", hash },             .{ "unhash", unhash },
        .{ "rehash", unhash },         .{ "enable", enable },          .{ "disable", enable },      .{ "read", read },             .{ "shift", shift },
        .{ "unset", unsetCmd },        .{ "cd", cd },                  .{ "chdir", cd },            .{ "pushd", pushd },           .{ "popd", popd },
        .{ "dirs", dirs }, .{ "getopts", getopts }, .{ "kill", kill }, .{ "sysopen", sysopen }, .{ "sysread", sysread }, .{ "syswrite", syswrite }, .{ "syserror", syserror }, .{ "umask", umask }, .{ "test", testing }, .{ "[", testing }, .{ "pwd", pwd },             .{ "zformat", zformat }, .{ "zselect", M.zselect }, .{ "zpty", M.zpty }, .{ "ztcp", M.ztcp }, .{ "zsocket", M.zsocket }, .{ "pcre_compile", M.pcreCompile }, .{ "pcre_match", M.pcreMatch }, .{ "pcre_study", M.pcreStudy }, .{ "zregexparse", @import("sh_zregex.zig").zregexparse },        .{ "echoti", echoti },       .{ "echotc", echoti },         .{ "add-zsh-hook", addHook },
        .{ "is-at-least", isAtLeast },
        .{ "compadd", X.compadd }, .{ "compset", X.compset }, .{ "comparguments", V.comparguments }, .{ "compdescribe", V.compdescribe }, .{ "compvalues", V.compvalues },
        .{ "comptags", V.comptags }, .{ "comptry", V.comptry }, .{ "compquote", V.compquote }, .{ "compgroups", V.compgroups }, .{ "compfiles", V.compfiles }, .{ "let", let },                .{ "compdef", nothing },     .{ "compinit", nothing },
        .{ "zcompile", zcompile }, .{ "zrecompile", nothing }, .{ "compaudit", nothing },      .{ "sched", nothing },          .{ "ttyctl", nothing },      .{ "log", nothing },           .{ "limit", nothing },
        .{ "unlimit", nothing },       .{ "history", history }, .{ "getln", getln },          .{ "trap", trap },
    });
    if (map.get(name)) |f| {
        if (f == L.zle or f == L.bindkey or f == vared) bring("zsh/zle") else if (f == zstyle or f == zformat or f == zparseopts) bring("zsh/zutil");
        return f(a, name, args);
    }
    if (std.mem.startsWith(u8, name, "zf_") and isBuiltin(name)) return S.runExternal(a, std.mem.concat(a, []const u8, &.{ &.{name[3..]}, args }) catch return 1);
    if (same(name, "bye")) return S.runEngine(a, std.mem.concat(a, []const u8, &.{ &.{"exit"}, args }) catch return 1);
    if (same(name, "noglob")) return if (args.len == 0) 0 else S.runNamed(a, args);
    if (same(name, "r")) return B.zshFc(a, "r", args);
    return null;
}
/// Is the next argument an option? "--" ends them and is taken away.
fn option(args: *Args) bool {
    if (args.*.len == 0 or args.*[0].len < 2 or args.*[0][0] != '-') return false;
    if (!same(args.*[0], "--")) return true;
    args.* = args.*[1..];
    return false;
}
/// Scripts are read as they are; a .zwc file only says what it stands for, and the real zsh passes over it.
fn zcompile(a: Allocator, name: []const u8, args0: Args) u8 {
    const magic = "cmdbox zwc\n";
    var args = args0;
    var given: [128]bool = @splat(false);
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        if (same(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |ch| {
            if (std.mem.indexOfScalar(u8, "tUMRcmzka", ch) == null) return warn(name, "bad option: -{c}", .{ch});
            given[ch] = true;
        }
    }
    if (given['k'] and given['z'] or given['R'] and given['M'] or given['c'] and (given['U'] or given['k'] or given['z']) or !(given['c'] or given['a']) and given['m'])
        return warn(name, "illegal combination of options", .{});
    if (args.len == 0) return warn(name, "too few arguments", .{});
    const file = if (std.mem.endsWith(u8, args[0], ".zwc")) args[0] else text(a, "{s}.zwc", .{args[0]});
    if (given['t']) {
        const data = S.readWhole(file) orelse return warn(name, "can't open zwc file: {s}", .{file});
        if (!std.mem.startsWith(u8, data, magic)) return warn(name, "invalid zwc file: {s}", .{file});
        const list = data[magic.len..];
        if (args.len == 1) {
            u.out("zwc file (read) for zsh-5.9\n");
            u.out(list);
            return 0;
        }
        next: for (args[1..]) |x| {
            var it = std.mem.tokenizeScalar(u8, list, '\n');
            while (it.next()) |y| if (same(x, y)) continue :next;
            return 1;
        }
        return 0;
    }
    var o = u.Vec(u8).init(a);
    o.pushSlice(magic);
    const live = given['c'] or given['a'];
    const names = if (live or args.len > 1) args[1..] else args;
    for (names) |x| {
        if (live) {
            if (S.funcs.get(x) == null) return warn(name, "no such function: {s}", .{x});
        } else if (u.stat(x, true) == null) return warn(name, "can't open file: {s}", .{x});
        o.pushSlice(x);
        o.push('\n');
    }
    _ = linux.unlink(u.zstr(file));
    const out = u.File.open(file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o444) orelse return warn(name, "can't write zwc file: {s}", .{file});
    defer out.close();
    if (!out.write(o.items)) return warn(name, "can't write zwc file: {s}", .{file});
    return 0;
}
fn nothing(_: Allocator, _: []const u8, _: Args) u8 {
    return 0;
}
fn trap(a: Allocator, _: []const u8, args: Args) u8 {
    // a function has an EXIT trap of its own; ZERR is what others call ERR
    var o = u.Vec([]const u8).init(a);
    for (args, 0..) |x, i| o.push(if (i > 0 and same(x, "ZERR")) "ERR" else if (std.mem.startsWith(u8, x, "SIG") and x.len > 3 and i > 0) x[3..] else x);
    return S.builtinTrap(a, o.items);
}
fn let(a: Allocator, _: []const u8, args: Args) u8 {
    var v = Z.Num{ .i = 0 };
    for (args) |x| v = Z.calc(a, x) catch return 1;
    return @intFromBool(switch (v) {
        .i => |x| x == 0,
        .f => |x| x == 0,
    });
}

/// The escapes of echo and print. `stop` is set by \c.
fn escapes(a: Allocator, s: []const u8, stop: *bool, for_print: bool) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            o.push(s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'a' => o.push(7),
            'b' => o.push(8),
            'c' => {
                stop.* = true;
                return o.items;
            },
            'e' => o.push(27),
            'E' => if (for_print) o.push(27) else o.pushSlice("\\E"),
            'f' => o.push(12),
            'n' => o.push('\n'),
            'r' => o.push('\r'),
            't' => o.push('\t'),
            'v' => o.push(11),
            '\\' => o.push('\\'),
            '0'...'7' => {
                var v: u32 = 0;
                var n: usize = 0;
                const max: usize = if (s[i] == '0') 4 else 3;
                if (s[i] != '0' and !for_print) {
                    o.push('\\');
                    o.push(s[i]);
                    continue;
                }
                while (n < max and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                    v = v * 8 + (s[i] - '0');
                    i += 1;
                }
                i -= 1;
                o.push(@truncate(v));
            },
            'x', 'u', 'U' => {
                const max: usize = switch (s[i]) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                const x = s[i] == 'x';
                var e = i + 1;
                while (e < s.len and e - i - 1 < max and std.ascii.isHex(s[e])) e += 1;
                const v = std.fmt.parseInt(u32, s[i + 1 .. e], 16) catch 0;
                i = e - 1;
                if (x) {
                    o.push(@truncate(v));
                    continue;
                }
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(@min(v, 0x10ffff)), &b) catch 0;
                o.pushSlice(b[0..n]);
            },
            'C', 'M' => if (for_print and i + 2 < s.len and s[i + 1] == '-') {
                o.push(if (s[i] == 'C') s[i + 2] & 31 else s[i + 2] | 0x80);
                i += 2;
            } else {
                o.push('\\');
                o.push(s[i]);
            },
            else => {
                if (!for_print) o.push('\\');
                o.push(s[i]);
            },
        }
    }
    return o.items;
}
fn echo(a: Allocator, _: []const u8, args0: Args) u8 {
    var args = args0;
    var newline = true;
    var plain = Z.opt(.bsdecho);
    if (args.len > 0 and same(args[0], "-")) args = args[1..] else while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        for (args[0][1..]) |ch| {
            if (std.mem.indexOfScalar(u8, "neE", ch) == null) break;
        } else {
            for (args[0][1..]) |ch| switch (ch) {
                'n' => newline = false,
                'e' => plain = false,
                else => plain = true,
            };
            continue;
        }
        break;
    }
    var stop = false;
    for (args, 0..) |x, i| {
        if (i > 0) u.out(" ");
        u.out(if (plain) x else escapes(a, x, &stop, false));
        if (stop) return 0;
    }
    if (newline) u.out("\n");
    return 0;
}

pub var pushed_line: []const u8 = ""; // print -z

fn print(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var raw = false;
    var sep: []const u8 = " ";
    var end: []const u8 = "\n";
    var bsd = false;
    var fd: i32 = 1;
    var prompt = false;
    var dirs_too = false;
    var sort: u8 = 0;
    var fold = false;
    var format: ?[]const u8 = null;
    var into: ?[]const u8 = null;
    var columns: usize = 0;
    var across = false;
    var match: ?[]const u8 = null;
    var to: u8 = if (same(name, "pushln")) 'z' else 0;
    options: while (args.len > 0 and args[0].len > 0 and args[0][0] == '-') {
        const w = args[0];
        args = args[1..];
        if (w.len == 1 or same(w, "--")) break;
        var i: usize = 1;
        while (i < w.len) : (i += 1) switch (w[i]) {
            '-' => {},
            'r' => raw = true,
            'R' => {
                raw = true;
                bsd = true;
            },
            'n' => end = "",
            'l' => {
                sep = "\n";
            },
            'N' => {
                sep = "\x00";
                end = "\x00";
            },
            'P' => prompt = true,
            'D' => dirs_too = true,
            'o', 'O' => sort = w[i],
            'i' => fold = true,
            'c' => if (columns == 0) {
                columns = 1 << 20;
            }, // as many as fit
            'a' => across = true,
            's', 'S', 'z' => to = w[i],
            'p' => fd = S.coproc_ends[1],
            'b', 'e' => {},
            'u', 'f', 'v', 'C', 'x', 'X', 'm' => {
                const ch = w[i];
                var opt = w[i + 1 ..];
                if (opt.len == 0) {
                    if (args.len == 0) {
                        if (ch == 'u') continue :options;
                        return warn(name, "argument expected: -{c}", .{ch});
                    }
                    if (ch == 'm') {
                        match = args[0];
                    }
                    opt = args[0];
                    args = args[1..];
                }
                switch (ch) {
                    'u' => fd = std.fmt.parseInt(i32, opt, 10) catch return warn(name, "bad file descriptor: {s}", .{opt}),
                    'f' => format = opt,
                    'v' => into = opt,
                    'C' => columns = std.fmt.parseInt(usize, opt, 10) catch 1,
                    'm' => match = opt,
                    else => {},
                }
                continue :options;
            },
            else => return warn(name, "bad option: -{c}", .{w[i]}),
        };
    }
    var list = u.Vec([]const u8).init(a);
    var stop = false;
    for (args) |x| {
        if (match) |m| {
            var p = G.Pattern.init(a, m);
            if (!p.matches(x)) continue;
        }
        var t = x;
        if (!raw and format == null) t = escapes(a, t, &stop, true);
        if (prompt) t = promptPlain2(a, t);
        if (dirs_too) t = tildeName(a, t);
        list.push(t);
        if (stop) {
            end = "";
            break;
        }
    }
    if (sort != 0) u.sort([]const u8, list.items, .{ sort == 'O', fold }, struct {
        fn less(o: struct { bool, bool }, l: []const u8, r: []const u8) bool {
            const x = if (o[1]) std.ascii.orderIgnoreCase(l, r) else std.mem.order(u8, l, r);
            return x == (if (o[0]) std.math.Order.gt else .lt);
        }
    }.less);
    var o = u.Vec(u8).init(a);
    if (format) |f| {
        var pv = u.Vec([]const u8).init(a);
        pv.push("printf");
        if (into) |v| pv.pushSlice(&.{ "-v", v }) else pv.pushSlice(&.{ "-v", "REPLY" });
        pv.push(f);
        pv.pushSlice(list.items);
        const reply = if (into == null) a.dupe(u8, S.getVar("REPLY") orelse "") catch "" else "";
        const st = S.printfToVar(a, pv.items);
        if (into != null or st != 0) return st;
        o.pushSlice(S.getVar("REPLY") orelse "");
        _ = S.setVar("REPLY", reply);
    } else if (columns > 0) {
        // -c and -C N
        const n = list.items.len;
        var wide: usize = 0;
        for (list.items, 0..) |x, k| {
            // the last column does not count
            if (columns < 1 << 20) if (if (across) k % columns == columns - 1 else k >= (n + columns - 1) / columns * (columns - 1)) continue;
            wide = @max(wide, term.width(x));
        }
        wide += 2;
        const cols = if (columns < 1 << 20) @max(columns, 1) else @max(@as(usize, 1), ((std.fmt.parseInt(usize, S.getVar("COLUMNS") orelse "80", 10) catch 80) + 1) / wide);
        const rows = (n + cols - 1) / @max(cols, 1);
        for (0..rows) |r| {
            for (0..cols) |k| {
                const at = if (across) r * cols + k else k * rows + r;
                if (at >= n) break;
                o.pushSlice(list.items[at]);
                const next = if (across) at + 1 else at + rows;
                if (k + 1 < cols and next < n) o.pushN(' ', wide -| term.width(list.items[at]));
            }
            o.push('\n');
        }
    } else {
        for (list.items, 0..) |x, i| {
            if (i > 0) o.pushSlice(sep);
            o.pushSlice(x);
        }
        if (into == null and to == 0) o.pushSlice(end);
    }
    if (into) |v| return @intFromBool(!S.setVar(v, o.items));
    if (to == 's' or to == 'S') {
        B.addHistory(o.items, true);
        return 0;
    }
    if (to == 'z') {
        pushed_line = S.own(o.items);
        return 0;
    }
    if (fd == 1) u.out(o.items) else {
        u.flush();
        var from: usize = 0;
        while (from < o.items.len) {
            const n = linux.write(fd, o.items.ptr + from, o.items.len - from);
            if (!u.ok(n)) return warn(name, "bad file number: {d}", .{fd});
            from += n;
        }
    }
    return 0;
}
fn promptPlain2(a: Allocator, s: []const u8) []const u8 {
    return unmarked(a, promptMarked(a, s));
}

fn setopt(a: Allocator, name: []const u8, args0: Args) u8 {
    const value = same(name, "setopt");
    var args = args0;
    if (args.len == 0) {
        for (std.meta.fieldNames(Z.Opt), 0..) |n, i| {
            const o: Z.Opt = @enumFromInt(i);
            const def = Z.isDefault(o);
            if (Z.opt(o) == def) {
                if (!value) u.outf("{s}{s}\n", .{ if (def) "no" else "", n });
            } else if (value) u.outf("{s}{s}\n", .{ if (def) "no" else "", n });
        }
        return 0;
    }
    var match = false;
    while (args.len > 0 and args[0].len > 1 and (args[0][0] == '-' or args[0][0] == '+')) : (args = args[1..]) {
        const on = (args[0][0] == '-') == value;
        if (same(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |ch| {
            if (ch == 'm') {
                match = true;
                continue;
            }
            if (ch == 'o') continue;
            const l = Z.optionLetter(ch) orelse return warn(name, "bad option: -{c}", .{ch});
            Z.setOpt(l.opt, l.value == on);
        }
    }
    var st: u8 = 0;
    for (args) |x| {
        if (match) {
            var p = G.Pattern.init(a, x);
            for (std.meta.fieldNames(Z.Opt), 0..) |n, i| if (p.matches(n)) Z.setOpt(@enumFromInt(i), value);
            continue;
        }
        const o = Z.findOption(x) orelse {
            st = warn(name, "no such option: {s}", .{x});
            continue;
        };
        if (o.opt == .interactive or o.opt == .shinstdin or o.opt == .singlecommand) {
            st = warn(name, "can't change option: {s}", .{x});
            continue;
        }
        Z.setOpt(o.opt, o.value == value);
    }
    return st;
}

fn set(a: Allocator, name: []const u8, args: Args) u8 {
    if (args.len == 0) {
        for (S.sortedVarNames(a)) |n| printVar(a, n, S.vars.get(n).?, .plain);
        return 0;
    }
    var i: usize = 0;
    while (i < args.len and args[i].len > 0 and (args[i][0] == '-' or args[i][0] == '+')) {
        const w = args[i];
        const on = w[0] == '-';
        i += 1;
        if (w.len == 1 or same(w, "--")) {
            S.setArgs(S.ownArgs(args[i..]));
            return 0;
        }
        for (w[1..]) |ch| switch (ch) {
            'A' => {
                // set -A name values
                if (i >= args.len) return 0;
                const list = args[i + 1 ..];
                if (on) return @intFromBool(!Z.setList(a, args[i], list));
                const old = Z.fetch(a, args[i]).list;
                return @intFromBool(!Z.setList(a, args[i], if (list.len >= old.len) list else std.mem.concat(a, []const u8, &.{ list, dupList(a, old[list.len..]) }) catch return 1));
            },
            'o' => {
                if (i >= args.len) {
                    for (std.meta.fieldNames(Z.Opt), 0..) |n, k| {
                        const o: Z.Opt = @enumFromInt(k);
                        const def = Z.isDefault(o);
                        if (on) u.outf("{s}{s: <22}{s}\n", .{ if (def) "no" else "", n, if (Z.opt(o) == def) "off" else "on" }) else u.outf("set {s}o {s}\n", .{ if (Z.opt(o)) "-" else "+", n });
                    }
                    return 0;
                }
                const o = Z.findOption(args[i]) orelse return warn(name, "no such option: {s}", .{args[i]});
                Z.setOpt(o.opt, o.value == on);
                i += 1;
            },
            else => {
                const l = Z.optionLetter(ch) orelse return warn(name, "bad option: {c}{c}", .{ w[0], ch });
                Z.setOpt(l.opt, l.value == on);
            },
        };
    }
    if (i < args.len) S.setArgs(S.ownArgs(args[i..]));
    return 0;
}
fn dupList(a: Allocator, list: Args) Args {
    var o = u.Vec([]const u8).init(a);
    for (list) |x| o.push(a.dupe(u8, x) catch "");
    return o.items;
}

fn emulate(a: Allocator, name: []const u8, args: Args) u8 {
    if (args.len == 0) {
        u.outf("{s}\n", .{Z.emulation});
        return 0;
    }
    var local = false;
    var all = false;
    var mode: []const u8 = "";
    var i: usize = 0;
    var cmd: ?[]const u8 = null;
    const before = Z.on;
    const outer = Z.emulation;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        if (w.len < 2 or w[0] != '-' and w[0] != '+') {
            if (mode.len > 0) return warn(name, "too many arguments", .{});
            mode = w;
            Z.emulate(mode, all);
            continue;
        }
        for (w[1..]) |ch| switch (ch) {
            'L' => local = true,
            'R' => all = true,
            'c' => {
                i += 1;
                if (i < args.len) cmd = args[i];
            },
            'o' => {
                i += 1;
                if (i < args.len) if (Z.findOption(args[i])) |o| Z.setOpt(o.opt, o.value == (w[0] == '-'));
            },
            else => {},
        };
    }
    if (local) {
        for ([_]Z.Opt{ .localoptions, .localpatterns, .localtraps }) |o| Z.setOpt(o, true);
    }
    const text2 = cmd orelse return 0;
    const st = S.evalString(a.dupe(u8, text2) catch return 1);
    Z.on = before;
    Z.emulation = outer;
    Z.syncOptions();
    return st;
}

// ----- functions
const embedded = @import("sh_zfunc.zig");

/// The body of a function that `autoload` announced.
pub fn load(a: Allocator, name: []const u8) ?*P.Node {
    var source: ?[]const u8 = null;
    var file: []const u8 = name;
    if (std.mem.indexOfScalar(u8, name, '/') != null) source = S.readWhole(name) else for (Z.fetch(a, "fpath").list) |dir| {
        const path = std.mem.concat(a, u8, &.{ dir, "/", name }) catch continue;
        if (u.stat(path, true)) |st| if (st.mode & linux.S.IFMT == linux.S.IFREG) {
            source = S.readWhole(path);
            file = path;
            break;
        };
    }
    const base = u.basename(name);
    if (source == null) source = embedded.get(base) orelse if (isBuiltin(base)) std.mem.concat(u.alloc, u8, &.{ "builtin ", base, " \"$@\"" }) catch null else null;
    const body_text = source orelse {
        S.serr("{s}: function definition file not found", .{name});
        return null;
    };
    var p = P.Parser.init(body_text);
    var node = p.parseAll() catch {
        _ = warn(name, "parse error near `{s}'", .{P.err_token});
        return null;
    };
    // a file with nothing but the definition of this very function
    if (node.children.len == 1 and node.children[0].kind == .funcdef and same(node.children[0].name, base)) node = node.children[0].children[0];
    S.funcs.put(u.alloc, S.funcs.getKey(base) orelse S.own(base), node) catch {};
    S.func_source.put(u.alloc, S.funcs.getKey(base).?, S.own(file)) catch {};
    return node;
}
fn autoload(a: Allocator, name: []const u8, args: Args) u8 {
    var i: usize = 0;
    var now = false;
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) : (i += 1) for (args[i][1..]) |ch| {
        if (ch == 'X') now = true;
    };
    if (now and i == args.len) return 0;
    var st: u8 = 0;
    for (args[i..]) |x| {
        const base = u.basename(x);
        if (now) {
            if (load(a, x) == null) st = 1;
            continue;
        }
        if (S.funcs.get(base)) |old| if (old.kind != .autoload) continue;
        // some of them are builtins here
        if (isBuiltin(base) and !fileThere(a, base)) continue;
        const node = u.alloc.create(P.Node) catch return 1;
        node.* = .{ .kind = .autoload, .name = S.own(x) };
        S.funcs.put(u.alloc, S.funcs.getKey(base) orelse S.own(base), node) catch return 1;
    }
    _ = name;
    return st;
}
fn fileThere(a: Allocator, name: []const u8) bool {
    for (Z.fetch(a, "fpath").list) |dir| if (u.stat(std.mem.concat(a, u8, &.{ dir, "/", name }) catch continue, true) != null) return true;
    return false;
}
fn printFunction(a: Allocator, name: []const u8) void {
    var o = u.Vec(u8).init(a);
    @import("sh_zprint.zig").function(&o, name, S.funcs.get(name).?);
    u.out(o.items);
}
fn setTrace(n: []const u8, mark: u8) void {
    if (mark == '+') {
        _ = traced.remove(n);
    } else if (traced.getPtr(n)) |m| {
        m.* = mark;
    } else traced.put(u.alloc, S.own(n), mark) catch {};
}
pub var traced: std.StringHashMapUnmanaged(u8) = .empty; // name -> t or T
fn functions(a: Allocator, name: []const u8, args: Args) u8 {
    var mark: u8 = 0;
    var plus = false;
    var str = false;
    var i: usize = 0;
    var kind: u8 = 0;
    var match = false;
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        't', 'T' => mark = if (args[i][0] == '+') '+' else ch,
        'M' => {
            kind = ch;
            plus = args[i][0] == '+';
        },
        'c', 'u' => kind = if (args[i][0] == '+') '+' else ch,
        'm' => match = true,
        's' => str = true,
        else => {},
    };
    const rest = args[i..];
    switch (kind) {
        'M' => {
            // a function for $(( ))
            return mathCommand(a, name, rest, !plus, match, str);
        },
        '+' => return 0,
        'c' => {
            if (rest.len != 2) return warn(name, "not enough arguments", .{});
            const body = S.funcs.get(rest[0]) orelse return warn(name, "no such function: {s}", .{rest[0]});
            S.funcs.put(u.alloc, S.funcs.getKey(rest[1]) orelse S.own(rest[1]), body) catch return 1;
            return 0;
        },
        'u' => if (rest.len > 0) return autoload(a, name, rest),
        else => {},
    }
    if (mark != 0) {
        if (rest.len == 0) {
            for (sortedKeys(a, S.funcs)) |n| if (traced.get(n)) |m| if (m == mark) printFunction(a, n);
            return 0;
        }
        var bad: u8 = 0;
        for (rest) |x| {
            if (match) {
                var p = G.Pattern.init(a, x);
                for (sortedKeys(a, S.funcs)) |n| if (p.matches(n)) setTrace(n, mark);
            } else if (S.funcs.contains(x)) setTrace(x, mark) else bad = 1;
        }
        return bad;
    }
    if (rest.len == 0) {
        for (sortedKeys(a, S.funcs)) |n| printFunction(a, n);
        return 0;
    }
    var st: u8 = 0;
    for (rest) |x| {
        if (match) {
            var p = G.Pattern.init(a, x);
            for (sortedKeys(a, S.funcs)) |n| if (p.matches(n)) printFunction(a, n);
        } else if (S.funcs.contains(x)) printFunction(a, x) else st = 1;
    }
    return st;
}
fn unfunction(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var match = false;
    while (option(&args)) : (args = args[1..]) match = match or std.mem.indexOfScalar(u8, args[0], 'm') != null;
    var st: u8 = 0;
    for (args) |x| {
        if (match) {
            var p = G.Pattern.init(a, x);
            for (sortedKeys(a, S.funcs)) |n| if (p.matches(n)) S.dropFunction(n);
        } else if (S.funcs.contains(x)) S.dropFunction(x) else st = warn(name, "no such hash table element: {s}", .{x});
    }
    return st;
}

// ----- parameters
const Form = enum { plain, typeset, quiet };
fn printVar(a: Allocator, name: []const u8, v: S.Var, form: Form) void {
    var o = u.Vec(u8).init(a);
    var flags = u.Vec(u8).init(a);
    if (form == .typeset) {
        if (v.arr) |ar| flags.push(if (ar.assoc) 'A' else 'a');
        if (v.integer) flags.push('i');
        if (v.float != 0) flags.push(v.float);
        if (v.justify != 0) flags.push(v.justify);
        if (v.readonly) flags.push('r');
        if (v.upper) flags.push('u');
        if (v.lower) flags.push('l');
        if (v.unique) flags.push('U');
        const local = v.local or S.func_depth == 0 or !v.exported;
        o.pushSlice(if (v.exported and v.arr == null) "export" else "typeset");
        _ = local;
        if (v.integer and v.digits > 0) {
            flags.pushSlice(S.fmtU(a, v.digits));
        } else if (v.float != 0) {
            if (v.digits != 0 and v.digits != 10) flags.pushSlice(S.fmtU(a, v.digits));
        } else if (v.justify != 0) {
            flags.pushSlice(S.fmtU(a, v.width));
        }
        if (flags.items.len > 0) {
            o.pushSlice(" -");
            o.pushSlice(flags.items);
        }
        o.push(' ');
    }
    o.pushSlice(name);
    if (form != .quiet and !(v.hideval and form == .plain)) {
        o.push('=');
        if (v.arr) |ar| {
            o.push('(');
            const order = a.alloc(usize, ar.vals.items.len) catch return;
            for (order, 0..) |*x, n| x.* = n;
            if (ar.assoc) u.sort(usize, order, ar.keys.items, struct {
                fn less(keys: []const []const u8, x: usize, y: usize) bool {
                    // zsh compares signed characters
                    for (keys[x], 0..) |ch, n| {
                        if (n >= keys[y].len) return false;
                        if (ch != keys[y][n]) return @as(i8, @bitCast(ch)) < @as(i8, @bitCast(keys[y][n]));
                    }
                    return keys[x].len < keys[y].len;
                }
            }.less);
            for (order) |n| {
                const k = if (ar.assoc) ar.keys.items[n] else "";
                const x = ar.vals.items[n];
                o.push(' ');
                if (ar.assoc) {
                    o.push('[');
                    o.pushSlice(quote(a, k));
                    o.pushSlice("]=");
                }
                o.pushSlice(quote(a, x));
            }
            o.pushSlice(" )");
        } else o.pushSlice(quote(a, v.val));
    }
    o.push('\n');
    u.out(o.items);
}
pub fn quote(a: Allocator, s: []const u8) []const u8 {
    return Z.quoted(a, s, 2, '+');
}

fn typeset(a: Allocator, name: []const u8, args: Args) u8 {
    var set_to = S.Var{ .val = "" };
    var given: std.StaticBitSet(256) = .initEmpty();
    var off: std.StaticBitSet(256) = .initEmpty();
    var digits: ?u16 = null;
    var i: usize = 0;
    if (same(name, "integer")) given.set('i');
    if (same(name, "float")) given.set('E');
    if (same(name, "readonly")) given.set('r');
    if (same(name, "export")) {
        given.set('x');
        given.set('g');
    }
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) : (i += 1) {
        if (same(args[i], "--")) {
            i += 1;
            break;
        }
        const w = args[i];
        var k: usize = 1;
        while (k < w.len) : (k += 1) {
            if (std.ascii.isDigit(w[k])) {
                const from = k;
                while (k + 1 < w.len and std.ascii.isDigit(w[k + 1])) k += 1;
                digits = std.fmt.parseInt(u16, w[from .. k + 1], 10) catch null;
                continue;
            }
            if (std.mem.indexOfScalar(u8, "aAiEFLRZulrxgTUtmfphHk1234567890zX", w[k]) == null) return warn(name, "bad option: -{c}", .{w[k]});
            (if (w[0] == '-') &given else &off).set(w[k]);
            if (std.mem.indexOfScalar(u8, "iEFLRZ", w[k]) != null and k + 1 == w.len and i + 2 < args.len + 1 and i + 1 < args.len and args[i + 1].len > 0) {
                // the number may be a word of its own
                if (std.fmt.parseInt(u16, args[i + 1], 10)) |n| {
                    digits = n;
                    i += 1;
                    break;
                } else |_| {}
            }
        }
    }
    const names = args[i..];
    if (off.isSet('f')) {
        // the names of functions
        var st: u8 = 0;
        const all = sortedKeys(a, S.funcs);
        if (names.len == 0) for (all) |n| u.outf("{s}\n", .{n});
        for (names) |x| if (off.isSet('m') or given.isSet('m')) {
            var p = G.Pattern.init(a, x);
            for (all) |n| if (p.matches(n)) u.outf("{s}\n", .{n});
        } else if (S.funcs.contains(x)) u.outf("{s}\n", .{x}) else {
            st = 1;
        };
        return st;
    }
    if (given.isSet('f') and given.isSet('m') and !given.isSet('u')) return functions(a, name, std.mem.concat(a, []const u8, &.{ &.{"-m"}, names }) catch return 1);
    if (given.isSet('f')) return if (given.isSet('u')) autoload(a, name, names) else functions(a, name, names);
    if (given.isSet('x') and !same(name, "local") and Z.opt(.globalexport)) given.set('g');
    if (names.len == 0) {
        const types = "aAiEFulrxU";
        for (S.sortedVarNames(a)) |n| {
            const v = S.vars.get(n).?;
            const ok = for (types) |ch| {
                if (given.isSet(ch) and !has(v, ch)) break false;
            } else true;
            if (ok) printVar(a, n, v, if (given.isSet('p')) .typeset else .plain);
        }
        return 0;
    }
    if (given.isSet('T') and names.len >= 2) {
        const eq = std.mem.indexOfScalar(u8, names[0], '=');
        const scalar = names[0][0..(eq orelse names[0].len)];
        Z.tie(a, scalar, names[1], if (names.len > 2) names[2] else ":");
        if (eq) |e| _ = S.setVar(scalar, names[0][e + 1 ..]);
        for ([_][]const u8{ scalar, names[1] }) |n| if (S.vars.getPtr(n)) |v| {
            if (given.isSet('U')) v.unique = true;
            if (given.isSet('x') and v.arr == null) {
                v.exported = true;
                u.setEnv(n, v.val);
            }
        };
        Z.changed(a, scalar);
        return 0;
    }
    var st: u8 = 0;
    for (names) |x| {
        if (given.isSet('m') or off.isSet('m')) {
            var p = G.Pattern.init(a, x);
            for (S.sortedVarNames(a)) |n| if (p.matches(n)) {
                if (off.isSet('m')) u.outf("{s}\n", .{n}) else printVar(a, n, S.vars.get(n).?, if (given.isSet('p')) .typeset else .plain);
            };
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, x, '=');
        var nm = x[0..(eq orelse x.len)];
        var append = false;
        if (eq != null and std.mem.endsWith(u8, nm, "+")) {
            append = true;
            nm = nm[0 .. nm.len - 1];
        }
        if (S.splitSubscript(nm)) |part| {
            _ = Z.setPart(a, part.name, part.sub, .{ .s = if (eq) |e| x[e + 1 ..] else "" }, append) catch return 1;
            continue;
        }
        if (!P.Parser.validName(nm)) {
            st = warn(name, "not valid in this context: {s}", .{nm});
            continue;
        }
        if (given.isSet('p')) {
            if (S.vars.get(nm)) |v| printVar(a, nm, v, .typeset) else st = warn(name, "no such variable: {s}", .{nm});
            continue;
        }
        const pending = S.isPending(nm); // name=(...) follows
        const local = S.func_depth > 0 and !given.isSet('g');
        if (same(nm, "SECONDS") and !given.isSet('h') and !S.vars.contains(nm)) {
            if (local and !S.seconds.local) S.seconds = .{ .start = S.Seconds.now(), .local = true, .inner = true };
            if (given.isSet('F') or given.isSet('E') or given.isSet('i')) {
                S.seconds.float = if (given.isSet('F')) 'F' else if (given.isSet('E')) 'E' else 0;
                S.seconds.digits = @intCast(@min(digits orelse 0, 250));
            }
            if (eq) |e| S.seconds.set(x[e + 1 ..]);
            continue;
        }
        if (local and !append and !given.isSet('h')) if (eq) |e| if (L.localValue(a, nm)) |old| {
            if (!S.isLocalHere(nm)) S.makeEditorLocal(nm, old);
            _ = L.set(nm, x[e + 1 ..]);
            continue;
        };
        const here = !local or S.isLocalHere(nm);
        const typed = for ("aAiEFLRZulrxUHhTt") |ch| {
            if (given.isSet(ch) or off.isSet(ch)) break true;
        } else false;
        if (local and !here and off.isSet('h') and eq == null and !pending and !S.vars.contains(nm) and special(a, nm) != null) continue; // stays what it is
        if (local and !here) {
            S.makeLocal(nm);
            if (!typed and !given.isSet('h') and Z.tieOf(nm) != null and std.ascii.isLower(nm[0])) {
                if (S.getOrCreateVar(nm)) |v| S.setArr(v, S.newArr(false));
                Z.changed(a, nm);
            }
        } else if (eq == null and same(nm, "region_highlight") and !here) {
            continue; // the editor has it
        } else if (eq == null and !typed and !pending) {
            if (S.vars.get(nm)) |v| {
                if (!Z.opt(.typesetsilent) and !given.isSet('g')) printVar(a, nm, v, .plain);
                continue;
            }
        }
        const existed = S.vars.contains(nm);
        if (S.vars.get(nm)) |v| if (v.readonly and (eq != null or pending)) return S.readonlyError(nm);
        const v = S.getOrCreateVar(nm) orelse return 1;
        if (local) v.local = true;
        if (given.isSet('A') and (v.arr == null or !v.arr.?.assoc)) S.setArr(v, S.newArr(true));
        if (given.isSet('a') and (v.arr == null or v.arr.?.assoc)) {
            const ar = S.newArr(false);
            if (existed and v.arr == null and v.val.len > 0 and !local) S.arrPut(ar, "0", v.val);
            S.setArr(v, ar);
        }
        if (given.isSet('h')) v.hide = true;
        if (given.isSet('H')) v.hideval = true;
        if (off.isSet('h')) v.hide = false;
        if (off.isSet('H')) v.hideval = false;
        if (given.isSet('U')) v.unique = true;
        if (off.isSet('U')) v.unique = false;
        if (given.isSet('i') or given.isSet('E') or given.isSet('F')) {
            v.integer = given.isSet('i');
            v.float = if (given.isSet('F')) 'F' else if (given.isSet('E')) 'E' else 0;
            v.digits = @intCast(@min(digits orelse 0, 250));
        }
        if (off.isSet('i') or off.isSet('E') or off.isSet('F')) {
            v.integer = false;
            v.float = 0;
        }
        for ("LRZ") |ch| if (given.isSet(ch)) {
            v.justify = ch;
            v.width = digits orelse @intCast(@min(if (eq) |e| x.len - e - 1 else v.val.len, 60000));
        };
        if (given.isSet('u')) {
            v.upper = true;
            v.lower = false;
        }
        if (given.isSet('l')) {
            v.lower = true;
            v.upper = false;
        }
        if (off.isSet('u')) v.upper = false;
        if (off.isSet('l')) v.lower = false;
        if (off.isSet('r')) v.readonly = false;
        if (off.isSet('x')) {
            v.exported = false;
            u.unsetVar(nm);
            u.setVar(nm, v.val);
        }
        if (given.isSet('x')) v.exported = true;
        if (eq) |e| {
            const okay = Z.setScalar(a, nm, x[e + 1 ..], append) catch false;
            if (!okay) return 1;
        } else if (v.arr == null and (v.integer or v.float != 0 or v.upper or v.lower or v.justify != 0)) {
            _ = S.setVar(nm, a.dupe(u8, v.val) catch "");
        } else if (given.isSet('U')) {
            if (v.arr != null) _ = Z.setList(a, nm, dupList(a, Z.fetch(a, nm).list));
        } else if (!existed) Z.changed(a, nm);
        if (S.vars.getPtr(nm)) |p| {
            if (given.isSet('r')) p.readonly = true;
            if (p.exported and p.arr == null) u.setEnv(nm, p.val);
        }
    }
    _ = &set_to;
    return st;
}
fn has(v: S.Var, ch: u8) bool {
    return switch (ch) {
        'a' => v.arr != null and !v.arr.?.assoc,
        'A' => v.arr != null and v.arr.?.assoc,
        'i' => v.integer,
        'E', 'F' => v.float != 0,
        'u' => v.upper,
        'l' => v.lower,
        'r' => v.readonly,
        'x' => v.exported,
        'U' => v.unique,
        else => true,
    };
}
fn unsetCmd(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var funcs = false;
    var match = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        'f' => funcs = true,
        'm' => match = true,
        else => {},
    };
    if (funcs) return unfunction(a, name, args0[args0.len - args.len ..]);
    var st: u8 = 0;
    for (args) |x| {
        if (match) {
            var p = G.Pattern.init(a, x);
            for (S.sortedVarNames(a)) |n| if (p.matches(n)) {
                _ = S.unsetVar(n);
            };
        } else if (S.splitSubscript(x)) |part| {
            if (single(part.name)) {
                switch (part.name[0]) {
                    'a' => _ = S.aliases.remove(part.sub),
                    'g' => _ = galiases.remove(part.sub),
                    's' => _ = saliases.remove(part.sub),
                    'f' => S.dropFunction(part.sub),
                    'n' => _ = named_dirs.remove(part.sub),
                    else => {},
                }
            } else Z.unsetPart(a, part.name, part.sub);
        } else {
            if (S.vars.get(x)) |v| if (v.readonly) {
                st = warn(name, "read-only variable: {s}", .{x});
                continue;
            };
            for (x) |ch| if (!S.isNameChar(ch) or std.ascii.isDigit(x[0])) {
                _ = warn(name, "{s}: invalid parameter name", .{x});
                S.giveUp(1);
                return 1;
            };
            _ = S.unsetVar(S.resolveRef(x));
        }
    }
    return st;
}
fn shift(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var back = false;
    if (args.len > 0 and same(args[0], "-p")) {
        back = true;
        args = args[1..];
    }
    var n: usize = 1;
    if (args.len > 0 and !P.Parser.validName(args[0])) {
        const v = Z.number(a, args[0]) catch return 1;
        if (v < 0) return warn(name, "argument to shift must be non-negative", .{});
        n = @intCast(v);
        args = args[1..];
    } else if (args.len > 0 and !Z.fetch(a, args[0]).arr) {
        n = @intCast(@max(Z.number(a, args[0]) catch return 1, 0));
        args = args[1..];
    }
    const own_args = [_][]const u8{"argv"};
    var st: u8 = 0;
    for (if (args.len > 0) args else &own_args) |x| {
        const l = Z.fetch(a, x).list;
        if (n > l.len) {
            st = warn(name, "shift count must be <= $#", .{});
            continue;
        }
        _ = Z.setList(a, x, dupList(a, if (back) l[0 .. l.len - n] else l[n..]));
    }
    return st;
}

fn read(a: Allocator, name: []const u8, args: Args) u8 {
    var o = u.Vec([]const u8).init(a);
    o.push("read");
    var i: usize = 0;
    var keys: ?[]const u8 = null;
    var ask = false;
    var array = false;
    var fd: ?[]const u8 = null;
    var line = true;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        const w = args[i];
        if (same(w, "--")) {
            i += 1;
            break;
        }
        var k: usize = 1;
        while (k < w.len) : (k += 1) switch (w[k]) {
            'r', 's' => o.push(if (w[k] == 'r') "-r" else "-s"),
            'q' => ask = true,
            'A' => array = true,
            'k' => {
                keys = "1";
                if (k + 1 < w.len) {
                    keys = w[k + 1 ..];
                    k = w.len;
                } else if (i + 1 < args.len and args[i + 1].len > 0 and std.ascii.isDigit(args[i + 1][0])) {
                    i += 1;
                    keys = args[i];
                }
            },
            'u', 'd', 't' => {
                const ch = w[k];
                var v = w[k + 1 ..];
                k = w.len;
                if (v.len == 0) {
                    if (ch == 't') {
                        // the time is optional
                        if (i + 1 < args.len and args[i + 1].len > 0 and (std.ascii.isDigit(args[i + 1][0]) or args[i + 1][0] == '.')) {
                            i += 1;
                            v = args[i];
                        } else v = "0";
                    } else if (i + 1 < args.len) {
                        i += 1;
                        v = args[i];
                    }
                }
                if (ch == 'u') fd = v;
                if (ch == 'd') line = false;
                o.push(text(a, "-{c}", .{ch}));
                o.push(v);
            },
            'p' => {
                if (S.coproc_ends[0] < 0) return warn(name, "-p: no coprocess", .{});
                fd = S.fmtU(a, S.coproc_ends[0]);
                o.pushSlice(&.{ "-u", fd.? });
            },
            'e', 'E', 'z', 'l', 'c', 'n' => {},
            else => return warn(name, "bad option: -{c}", .{w[k]}),
        };
    }
    var rest = dupList(a, args[i..]);
    var prompt: []const u8 = "";
    if (rest.len > 0) if (std.mem.indexOfScalar(u8, rest[0], '?')) |q| {
        prompt = rest[0][q + 1 ..];
        const first = rest[0][0..q];
        rest = std.mem.concat(a, []const u8, &.{ if (first.len > 0) &.{first} else &.{}, rest[1..] }) catch rest;
    };
    var opened: i32 = -1;
    defer if (opened >= 0) {
        _ = linux.close(opened);
    };
    if (ask or keys != null) {
        if (fd == null) {
            // keys come from the terminal
            const rc = u.open("/dev/tty", .{ .ACCMODE = .RDWR }, 0);
            if (!u.ok(rc)) {
                u.err("not interactive and can't open terminal\n");
                return 1;
            }
            opened = @intCast(rc);
            o.pushSlice(&.{ "-u", S.fmtU(a, opened) });
        }
        o.pushSlice(&.{ if (ask) "-N1" else text(a, "-N{s}", .{keys.?}), "-r" });
        if (ask) o.push("-s");
    }
    if (prompt.len > 0 and (u.isTty(0) or opened >= 0)) u.err(prompt);
    if (array) o.pushSlice(&.{ "-a", if (rest.len > 0) rest[0] else "reply" }) else if (ask) o.push("REPLY") else o.pushSlice(rest);
    const st = S.builtinRead(a, o.items[1..]);
    if (ask) {
        const yes = same(S.getVar("REPLY") orelse "", "y") or same(S.getVar("REPLY") orelse "", "Y");
        u.err(if (yes) "y\n" else "n\n");
        if (rest.len > 0) _ = S.setVar(rest[0], if (yes) "y" else "n");
        return @intFromBool(!yes);
    }
    if (array and rest.len > 0) Z.changed(a, rest[0]);
    return st;
}
fn getln(a: Allocator, _: []const u8, args: Args) u8 {
    return read(a, "getln", args);
}

fn vared(a: Allocator, name: []const u8, args: Args) u8 {
    var prompt: []const u8 = "";
    var right: []const u8 = "";
    var map: []const u8 = "main";
    var vicmd: []const u8 = "vicmd";
    var i: usize = 0;
    var create = false;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        'p', 'r', 'M', 'm', 'i', 'f' => {
            if (i + 1 >= args.len) return 1;
            i += 1;
            if (ch == 'p') prompt = promptMarked(a, args[i]);
            if (ch == 'r') right = promptMarked(a, args[i]);
            if (ch == 'M') map = args[i];
            if (ch == 'm') vicmd = args[i];
            break;
        },
        'c' => create = true,
        else => {},
    };
    if (i >= args.len) return warn(name, "not enough arguments", .{});
    const v = Z.fetch(a, args[i]);
    if (!v.set and !create) return warn(name, "no such variable: {s}", .{args[i]});
    const outer_name = L.vared_name;
    L.vared_name = args[i];
    defer L.vared_name = outer_name;
    const t = switch (L.read(.{ .prompt = prompt, .right = right, .initial = Z.joined(a, v), .keymap = map, .vicmd = vicmd, .vared = true })) {
        .line => |x| x,
        else => return 1,
    };
    return @intFromBool(!(if (v.arr) Z.setList(a, args[i], Z.splitBlank(a, t)) else S.setVar(args[i], t)));
}

// ----- what a name stands for
fn whence(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var verbose = same(name, "type");
    var csh = same(name, "which") or same(name, "where");
    var all = same(name, "where");
    var word = false;
    var path_only = false;
    var show = csh;
    var match = false;
    var links = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        'v' => verbose = true,
        'c' => {
            csh = true;
            show = true;
        },
        'a' => all = true,
        'w' => word = true,
        'p' => path_only = true,
        'f' => show = true,
        'm' => match = true,
        's', 'S' => links = true,
        'x' => {},
        else => return warn(name, "bad option: -{c}", .{ch}),
    };
    var list = u.Vec([]const u8).init(a);
    for (args) |x| {
        if (!match) {
            list.push(x);
            continue;
        }
        var p = G.Pattern.init(a, x);
        for ([_]Args{ sortedKeys(a, S.aliases), &reserved, sortedKeys(a, S.funcs), &builtin_names, special(a, "commands").?.list }) |names| for (names) |n| if (p.matches(u.basename(n))) list.push(n);
    }
    var st: u8 = 0;
    for (list.items) |x| {
        var found = false;
        const say = struct {
            fn say(w: bool, n: []const u8, kind: []const u8) bool {
                if (w) u.outf("{s}: {s}\n", .{ n, kind });
                return w;
            }
        }.say;
        if (!path_only) {
            if (S.aliases.get(x)) |t| if (all or !found) {
                found = true;
                if (!say(word, x, "alias")) {
                    if (csh) u.outf("{s}: aliased to {s}\n", .{ x, t }) else if (verbose) u.outf("{s} is an alias for {s}\n", .{ x, t }) else u.outf("{s}\n", .{t});
                }
            };
            for (reserved) |r| if (same(r, x) and (all or !found)) {
                found = true;
                if (!say(word, x, "reserved")) {
                    if (csh) u.outf("{s}: shell reserved word\n", .{x}) else if (verbose) u.outf("{s} is a reserved word\n", .{x}) else u.outf("{s}\n", .{x});
                }
            };
            if (S.funcs.contains(x) and (all or !found)) {
                found = true;
                if (!say(word, x, "function")) {
                    if (show) printFunction(a, x) else if (verbose) {
                        const from = S.func_source.get(x) orelse "";
                        if (S.funcs.get(x).?.kind == .autoload) u.outf("{s} is an autoload shell function\n", .{x}) else u.outf("{s} is a shell function from {s}\n", .{ x, if (from.len > 0) from else "zsh" });
                    } else u.outf("{s}\n", .{x});
                }
            }
            if (isBuiltin(x) and !S.isDisabled(x) and (all or !found)) {
                found = true;
                if (!say(word, x, "builtin")) {
                    if (csh) u.outf("{s}: shell built-in command\n", .{x}) else if (verbose) u.outf("{s} is a shell builtin\n", .{x}) else u.outf("{s}\n", .{x});
                }
            }
        }
        if (!found or all) {
            const paths = if (std.mem.indexOfScalar(u8, x, '/') != null) blk: {
                break :blk if (u.ok(linux.access(u.zstr(x), 1)) and !u.isDir(x)) @as(Args, &.{x}) else &.{};
            } else if (all) S.findAll(a, x) else if (S.findCmd(a, x, S.getVar("PATH") orelse "")) |p| @as(Args, &.{p}) else if (S.hashed.get(x)) |h| blk: {
                if (verbose and !csh) {
                    u.outf("{s} is hashed to {s}\n", .{ x, h.path });
                    found = true;
                    break :blk &.{};
                }
                break :blk @as(Args, &.{h.path});
            } else &.{};
            for (paths) |p| {
                found = true;
                if (say(word, x, "command")) break;
                const real = if (links) absolute(a, p, true) else p;
                if (verbose and !csh) u.outf("{s} is {s}\n", .{ x, p }) else if (links and !same(real, p)) u.outf("{s} -> {s}\n", .{ p, real }) else u.outf("{s}\n", .{p});
            }
        }
        if (!found) {
            st = 1;
            if (!say(word, x, "none")) if (csh or verbose) u.outf("{s} not found\n", .{x});
        }
    }
    return st;
}
fn command(a: Allocator, _: []const u8, args: Args) u8 {
    if (args.len > 0 and (same(args[0], "-v") or same(args[0], "-V"))) {
        if (args[0][1] == 'V') return whence(a, "type", args[1..]);
        var st: u8 = 0;
        for (args[1..]) |x| {
            if (S.aliases.get(x)) |t| u.outf("alias {s}={s}\n", .{ x, quote(a, t) }) else st |= whence(a, "whence", &.{x});
        }
        return st;
    }
    var rest = args;
    while (rest.len > 0 and (same(rest[0], "--") or same(rest[0], "-p"))) rest = rest[1..];
    return if (rest.len == 0) 0 else S.runExternal(a, rest);
}

fn alias(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var table = &S.aliases;
    var kind: u8 = 0;
    var long = false;
    var match = false;
    while (args.len > 0 and args[0].len > 1 and (args[0][0] == '-' or args[0][0] == '+')) : (args = args[1..]) if (same(args[0], "--")) {
        args = args[1..];
        break;
    } else for (args[0][1..]) |ch| switch (ch) {
        'g', 's' => {
            table = if (ch == 'g') &galiases else &saliases;
            kind = ch;
        },
        'L' => long = true,
        'm' => match = true,
        'r' => kind = 'r',
        else => return warn(name, "bad option: -{c}", .{ch}),
    };
    const Show = struct {
        fn one(al: Allocator, key: []const u8, val: []const u8, l: bool, k: u8) void {
            if (l) u.outf("alias {s}{s}={s}\n", .{ if (k == 'g') "-g " else if (k == 's') "-s " else "", quote(al, key), quote(al, val) }) else u.outf("{s}={s}\n", .{ quote(al, key), quote(al, val) });
        }
    };
    if (args.len == 0) {
        if (kind == 0 and galiases.count() > 0) {
            // both kinds in one list
            var all: @TypeOf(table.*) = .{};
            for ([_]*@TypeOf(table.*){ table, &galiases }) |t| {
                var it = t.iterator();
                while (it.next()) |e| all.put(a, e.key_ptr.*, e.value_ptr.*) catch {};
            }
            for (sortedKeys(a, all)) |k| Show.one(a, k, all.get(k).?, long, if (galiases.contains(k)) 'g' else 0);
            return 0;
        }
        for (sortedKeys(a, table.*)) |k| Show.one(a, k, table.get(k).?, long, kind);
        return 0;
    }
    var st: u8 = 0;
    for (args) |x| {
        if (match) {
            var p = G.Pattern.init(a, x);
            for (sortedKeys(a, table.*)) |k| if (p.matches(k)) Show.one(a, k, table.get(k).?, long, kind);
        } else if (std.mem.indexOfScalar(u8, x, '=')) |e| {
            if (e == 0) return warn(name, "bad assignment", .{});
            put(table, x[0..e], x[e + 1 ..]);
        } else if (table.get(x)) |t| Show.one(a, x, t, long, kind) else if (kind == 0 and galiases.contains(x)) Show.one(a, x, galiases.get(x).?, long, 'g') else st = 1;
    }
    return st;
}
fn unalias(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var suffix = false;
    var match = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        's' => suffix = true,
        'm' => match = true,
        'a' => {
            for ([_]*Texts{ if (suffix) &saliases else &S.aliases, if (suffix) &saliases else &galiases }) |t| t.* = .{};
            return 0;
        },
        else => {},
    };
    var st: u8 = 0;
    for (args) |x| {
        var hit = false;
        for ([_]*Texts{ &S.aliases, &galiases, &saliases }, 0..) |t, k| if ((k == 2) == suffix) {
            if (match) {
                var p = G.Pattern.init(a, x);
                for (sortedKeys(a, t.*)) |key| if (p.matches(key)) {
                    _ = t.remove(key);
                };
                hit = true;
            } else if (t.remove(x)) hit = true;
        };
        if (!hit) st = warn(name, "no such hash table element: {s}", .{x});
    }
    return st;
}
fn hash(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var dirs_mode = false;
    var long = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        'd' => dirs_mode = true,
        'L' => long = true,
        'r', 'f' => {
            if (dirs_mode) named_dirs = .{} else S.hashed.clearRetainingCapacity();
            return 0;
        },
        else => {},
    };
    if (args.len == 0) {
        if (dirs_mode) {
            for (sortedKeys(a, named_dirs)) |k| u.outf("{s}{s}={s}\n", .{ if (long) "hash -d " else "", k, quote(a, named_dirs.get(k).?) });
        } else for (sortedKeys(a, S.hashed)) |k| u.outf("{s}={s}\n", .{ k, S.hashed.get(k).?.path });
        return 0;
    }
    for (args) |x| if (std.mem.indexOfScalar(u8, x, '=')) |e| {
        if (dirs_mode) put(&named_dirs, x[0..e], x[e + 1 ..]) else S.remember(x[0..e], x[e + 1 ..], 0);
    } else if (dirs_mode) {
        if (named_dirs.get(x)) |d| u.outf("{s}={s}\n", .{ x, d }) else return warn(name, "no such directory name: {s}", .{x});
    } else if (S.findCmd(a, x, S.getVar("PATH") orelse "")) |p| S.remember(x, p, 0) else return warn(name, "no such command: {s}", .{x});
    return 0;
}
fn unhash(a: Allocator, name: []const u8, args0: Args) u8 {
    if (same(name, "rehash")) {
        S.hashed.clearRetainingCapacity();
        return 0;
    }
    var args = args0;
    var kind: u8 = 'c';
    while (option(&args)) : (args = args[1..]) kind = args[0][1];
    if (kind == 'f') return unfunction(a, name, args);
    if (kind == 'a' or kind == 's') return unalias(a, name, args0);
    for (args) |x| _ = if (kind == 'd') named_dirs.remove(x) else S.hashed.remove(x);
    return 0;
}
fn enable(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var kind: u8 = 'b';
    var match = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |x| if (x == 'm') {
        match = true;
    } else {
        kind = x;
    };
    const on = name[0] == 'e';
    const none = "no such hash table element: {s}";
    var st: u8 = 0;
    switch (kind) {
        'f' => {
            const from = if (on) &off_funcs else &S.funcs;
            if (args.len == 0) for (sortedKeys(a, from.*)) |x| {
                u.outf("{s} () {{\n", .{x});
                u.outf("{s}\n}}\n", .{bodyText(a, from.get(x).?)});
            };
            for (chosen(a, sortedKeys(a, from.*), args, match)) |x| {
                const body = from.get(x) orelse {
                    st = warn(name, none, .{x});
                    continue;
                };
                const key = S.own(x);
                if (on) {
                    _ = off_funcs.remove(x);
                    S.funcs.put(u.alloc, key, body) catch {};
                } else {
                    S.dropFunction(x);
                    off_funcs.put(u.alloc, key, body) catch {};
                }
            }
        },
        'a', 's' => {
            for ([_]*Texts{ if (on) &off_aliases else &S.aliases, if (on) &off_galiases else &galiases, if (on) &off_saliases else &saliases }, [_]*Texts{ if (on) &S.aliases else &off_aliases, if (on) &galiases else &off_galiases, if (on) &saliases else &off_saliases }, 0..) |from, to, i| {
                if ((kind == 's') != (i == 2)) continue;
                if (args.len == 0) for (sortedKeys(a, from.*)) |x| u.outf("{s}={s}\n", .{ x, quote(a, from.get(x).?) });
                for (chosen(a, sortedKeys(a, from.*), args, match)) |x| if (from.get(x)) |t| {
                    put(to, x, t);
                    _ = from.remove(x);
                } else if (i != 1 and (i == 2 or !(if (on) off_galiases else galiases).contains(x))) {
                    st = warn(name, none, .{x});
                };
            }
        },
        'r', 'p' => {
            const all: Args = if (kind == 'r') &reserved else &pattern_signs;
            const off = if (kind == 'r') &P.words_off else &off_patterns;
            if (args.len == 0) for (all) |x| if (contains(off.items, x) != on) u.outf("{s}\n", .{x});
            for (chosen(a, all, args, match)) |x| if (!contains(all, x)) {
                st = if (kind == 'p') warn(name, "invalid pattern: {s}", .{x}) else warn(name, none, .{x});
            } else if (on) {
                for (off.items, 0..) |y, i| if (same(y, x)) {
                    std.mem.copyForwards([]const u8, off.items[i .. off.items.len - 1], off.items[i + 1 ..]);
                    off.items.len -= 1;
                    break;
                };
            } else if (!contains(off.items, x)) off.push(S.own(x));
        },
        else => {
            if (args.len == 0) for (builtin_names) |x| if (S.isDisabled(x) != on) u.outf("{s}\n", .{x});
            for (chosen(a, &builtin_names, args, match)) |x| if (isBuiltin(x)) {
                if (on) _ = S.disabled.remove(x) else S.disabled.put(u.alloc, S.own(x), {}) catch {};
            } else {
                st = warn(name, none, .{x});
            };
        },
    }
    return st;
}
var off_funcs: @TypeOf(S.funcs) = .{};
var off_aliases: Texts = .{};
var off_galiases: Texts = .{};
var off_saliases: Texts = .{};
var off_patterns = u.Vec([]const u8).init(u.alloc);
const pattern_signs = [_][]const u8{ "|", "~", "(", "?", "*", "[", "<", "^", "#", "?(", "*(", "+(", "!(", "@(" };
fn contains(list: Args, x: []const u8) bool {
    for (list) |y| if (same(x, y)) return true;
    return false;
}
/// The names that are given, or with -m the ones that fit the patterns.
fn chosen(a: Allocator, all: Args, args: Args, match: bool) Args {
    if (!match) return args;
    var o = u.Vec([]const u8).init(a);
    for (args) |x| {
        var p = G.Pattern.init(a, x);
        for (all) |n| if (p.matches(n)) o.push(n);
    }
    return o.items;
}
fn groupNames(a: Allocator) Args {
    var ids: [128]c.gid_t = undefined;
    const n = c.getgroups(ids.len, &ids);
    var o = u.Vec([]const u8).init(a);
    for (ids[0..@intCast(@max(n, 0))]) |id| if (c.getgrgid(id)) |g| o.push(a.dupe(u8, std.mem.span(g.*.gr_name)) catch continue);
    if (o.items.len == 0) if (c.getgrgid(linux.getegid())) |g| o.push(a.dupe(u8, std.mem.span(g.*.gr_name)) catch "");
    return o.items;
}

// ----- directories
fn cd(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var o = u.Vec([]const u8).init(a);
    var quiet = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-' and !std.ascii.isDigit(args[0][1])) : (args = args[1..]) {
        if (same(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |ch| switch (ch) {
            'q' => quiet = true,
            's' => {},
            'P', 'L' => o.push(if (ch == 'P') "-P" else "-L"),
            else => return changeDir(a, name, args[0], quiet, o.items),
        };
    }
    if (Z.opt(.chaselinks)) o.push("-P");
    if (args.len > 2) return warn(name, "too many arguments", .{});
    if (args.len == 2) {
        // the first is replaced by the second in the current path
        const cwd = S.curDir(a);
        const at = std.mem.indexOf(u8, cwd, args[0]) orelse return warn(name, "string not in pwd: {s}", .{args[0]});
        const to = std.mem.concat(a, u8, &.{ cwd[0..at], args[1], cwd[at + args[0].len ..] }) catch return 1;
        const st = changeDir(a, name, to, quiet, o.items);
        if (st == 0 and S.interactive) u.outf("{s}\n", .{tildeName(a, to)});
        return st;
    }
    return changeDir(a, name, if (args.len == 0) S.getVar("HOME") orelse return warn(name, "HOME not set", .{}) else args[0], quiet, o.items);
}
fn pwd(a: Allocator, name: []const u8, args: Args) u8 {
    var real = Z.opt(.chaselinks);
    for (args) |x| if (same(x, "-P") or same(x, "-r")) {
        real = true;
    } else if (same(x, "-L")) {
        real = false;
    } else return if (x.len > 1 and x[0] == '-') warn(name, "bad option: {s}", .{x}) else warn(name, "too many arguments", .{});
    var buf: [4096]u8 = undefined;
    const n = linux.getcwd(&buf, buf.len);
    const cwd = if (u.ok(n) and n > 1) buf[0 .. n - 1] else return warn(name, "cannot find the current directory", .{});
    u.outf("{s}\n", .{if (real) cwd else S.curDir(a)});
    return 0;
}
/// ~1, ~+2, ~-0
pub fn stackDir(spec: []const u8) ?[]const u8 {
    const signed = spec[0] == '+' or spec[0] == '-';
    const n = std.fmt.parseInt(usize, spec[@intFromBool(signed)..], 10) catch return null;
    const l = S.dstack.items;
    if (n > l.len) return null;
    const k = if ((spec[0] == '-') != Z.opt(.pushdminus)) l.len - n else n;
    return if (k == 0) S.getVar("PWD") else l[k - 1];
}
/// {a-c} and {xyz} of braceccl, as {a,b,c}
pub fn braceSets(a: Allocator, words: Args) Args {
    var out = u.Vec([]const u8).init(a);
    for (words) |w| {
        const from = std.mem.indexOfScalar(u8, w, '{') orelse {
            out.push(w);
            continue;
        };
        const to = std.mem.indexOfScalarPos(u8, w, from, '}') orelse w.len;
        const inner = w[from + 1 .. @max(to, from + 1)];
        if (to == w.len or inner.len == 0 or from > 0 and w[from - 1] == '$' or std.mem.indexOfAny(u8, inner, ",$`'\"\\{") != null or std.mem.indexOf(u8, inner, "..") != null) {
            out.push(w);
            continue;
        }
        var chars: std.StaticBitSet(256) = .initEmpty();
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (i + 2 < inner.len and inner[i + 1] == '-' and inner[i] <= inner[i + 2]) {
                for (inner[i]..@as(usize, inner[i + 2]) + 1) |ch| chars.set(ch);
                i += 2;
            } else chars.set(inner[i]);
        }
        var it = chars.iterator(.{});
        while (it.next()) |ch| out.push(std.mem.concat(a, u8, &.{ w[0..from], &.{@intCast(ch)}, w[to + 1 ..] }) catch return words);
    }
    return out.items;
}
fn kill(_: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    var sig: u32 = 15;
    if (same(args[0], "-l")) {
        if (args.len == 1) return listSignals();
        for (args[1..]) |x| {
            if (S.parseInt(x)) |n| {
                const k: usize = @intCast(if (n > 128) n - 128 else @max(n, 0));
                u.outf("{s}\n", .{if (k > 0 and k < u.signals.len) u.signals[k] else x});
            } else u.outf("{d}\n", .{S.sigByName(x) orelse return warn(name, "unknown signal: SIG{s}", .{x})});
        }
        return 0;
    }
    if (args[0].len > 1 and args[0][0] == '-') {
        var spec = args[0][1..];
        args = args[1..];
        if (same(spec, "-")) spec = "TERM" else if ((same(spec, "s") or same(spec, "n")) and args.len > 0) {
            spec = args[0];
            args = args[1..];
        }
        const n = if (std.ascii.isDigit(spec[0])) S.parseInt(spec) else if (S.sigByName(spec)) |s| @as(i64, @intCast(s)) else null;
        sig = @intCast(n orelse {
            _ = warn(name, "unknown signal: SIG{s}", .{if (std.mem.startsWith(u8, spec, "SIG")) spec[3..] else spec});
            return warn(name, "type kill -l for a list of signals", .{});
        });
    }
    if (args.len > 0 and same(args[0], "--")) args = args[1..];
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    var bad: u8 = 0;
    for (args) |x| {
        const job = if (x.len > 0 and x[0] == '%') S.jobBySpec(x) orelse {
            _ = warn(name, "{s}: no such job", .{x});
            bad +|= 1;
            continue;
        } else null;
        const pid = if (job) |k| (if (S.jc) -S.jobs.items[k].pid else S.jobs.items[k].pid) else std.fmt.parseInt(i32, x, 10) catch {
            _ = warn(name, "illegal pid: {s}", .{x});
            bad +|= 1;
            continue;
        };
        const rc = linux.syscall2(.kill, @bitCast(@as(isize, pid)), sig);
        if (!u.ok(rc)) {
            _ = warn(name, "kill {s} failed: {s}", .{ x, S.lowerErr(u.errno(rc)) });
            bad +|= 1;
        } else if (job) |k| {
            // a stopped one has to go on to notice it
            if (S.jobs.items[k].state == .stopped and sig != 19 and sig != 20 and sig != 0) _ = linux.kill(pid, @enumFromInt(18));
        }
    }
    return bad;
}
// ----- zsh/system
fn sysopen(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var flags = linux.O{};
    var how: struct { r: bool = false, w: bool = false } = .{};
    var mode: linux.mode_t = 0o666;
    var into: []const u8 = "";
    while (option(&args)) : (args = args[1..]) for (args[0][1..], 1..) |ch, k| switch (ch) {
        'r' => how.r = true,
        'w' => how.w = true,
        'a' => {
            how.w = true;
            flags.APPEND = true;
        },
        'm', 'o', 'u' => {
            var v = args[0][k + 1 ..];
            if (v.len == 0) {
                if (args.len < 2) return warn(name, "argument expected: -{c}", .{ch});
                args = args[1..];
                v = args[0];
            }
            if (ch == 'u') into = v;
            if (ch == 'm') mode = std.fmt.parseInt(linux.mode_t, v, 8) catch return warn(name, "invalid mode {s}", .{v});
            if (ch == 'o') {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |x0| {
                    const x = if (std.ascii.startsWithIgnoreCase(x0, "O_")) x0[2..] else x0;
                    if (std.ascii.eqlIgnoreCase(x, "cloexec")) flags.CLOEXEC = true else if (std.ascii.eqlIgnoreCase(x, "creat") or std.ascii.eqlIgnoreCase(x, "create")) flags.CREAT = true else if (std.ascii.eqlIgnoreCase(x, "excl")) {
                        flags.EXCL = true;
                        flags.CREAT = true;
                    } else if (std.ascii.eqlIgnoreCase(x, "trunc") or std.ascii.eqlIgnoreCase(x, "truncate")) flags.TRUNC = true else if (std.ascii.eqlIgnoreCase(x, "nofollow")) flags.NOFOLLOW = true else if (std.ascii.eqlIgnoreCase(x, "sync")) flags.SYNC = true else if (std.ascii.eqlIgnoreCase(x, "noatime")) flags.NOATIME = true else if (std.ascii.eqlIgnoreCase(x, "nonblock")) flags.NONBLOCK = true else return warn(name, "unsupported option: {s}", .{x0});
                }
            }
            break;
        },
        else => return warn(name, "bad option: -{c}", .{ch}),
    };
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    if (args.len > 1) return warn(name, "too many arguments", .{});
    if (into.len == 0) return warn(name, "file descriptor not specified", .{});
    flags.ACCMODE = if (how.r and how.w) .RDWR else if (how.w) .WRONLY else .RDONLY;
    const rc = u.open(u.zstr(args[0]), flags, mode);
    if (!u.ok(rc)) return warn(name, "can't open file {s}: {s}", .{ args[0], S.lowerErr(u.errno(rc)) });
    var fd: i32 = @intCast(rc);
    const want: ?i32 = if (into.len == 1 and std.ascii.isDigit(into[0])) into[0] - '0' else null;
    // to the number that was given, or out of the way of those that scripts use
    const moved = if (want) |n| linux.dup3(fd, n, @bitCast(linux.O{ .CLOEXEC = flags.CLOEXEC })) else linux.fcntl(fd, if (flags.CLOEXEC) 1030 else 0, 10);
    if (u.ok(moved) and moved != fd) {
        _ = linux.close(fd);
        fd = @intCast(moved);
    }
    if (want == null) _ = S.setVar(into, S.fmtU(a, fd));
    return 0;
}
fn sysread(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var fd: i32 = 0;
    var to: ?i32 = null;
    var size: usize = 8192;
    var count: []const u8 = "";
    var wait: i32 = -1;
    while (args.len > 1 and args[0].len == 2 and args[0][0] == '-') : (args = args[2..]) switch (args[0][1]) {
        'i' => fd = std.fmt.parseInt(i32, args[1], 10) catch return 1,
        'o' => to = std.fmt.parseInt(i32, args[1], 10) catch return 1,
        's' => size = std.fmt.parseInt(usize, args[1], 10) catch return 1,
        'c' => count = args[1],
        't' => wait = @intFromFloat((std.fmt.parseFloat(f64, args[1]) catch return 1) * 1000),
        else => return warn(name, "bad option: {s}", .{args[0]}),
    };
    if (wait >= 0) {
        var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&pfd, 1, wait);
        if (!u.ok(rc) or rc == 0) return 4;
    }
    const buf = a.alloc(u8, size) catch return 1;
    var rc = linux.read(fd, buf.ptr, size);
    while (u.errno(rc) == .INTR) rc = linux.read(fd, buf.ptr, size);
    if (!u.ok(rc)) return 2;
    if (count.len > 0) _ = S.setVar(count, S.fmtU(a, rc));
    if (to) |t| {
        const f = u.File{ .fd = t };
        if (!f.write(buf[0..rc])) return 3;
    } else _ = S.setReadVar(a, if (args.len > 0) args[0] else "REPLY", buf[0..rc]);
    return if (rc == 0) 5 else 0;
}
fn syswrite(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var fd: i32 = 1;
    var count: []const u8 = "";
    while (args.len > 2 and args[0].len == 2 and args[0][0] == '-') : (args = args[2..]) switch (args[0][1]) {
        'o' => fd = std.fmt.parseInt(i32, args[1], 10) catch return 1,
        'c' => count = args[1],
        else => return warn(name, "bad option: {s}", .{args[0]}),
    };
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    u.flush();
    const f = u.File{ .fd = fd };
    if (!f.write(args[0])) return 2;
    if (count.len > 0) _ = S.setVar(count, S.fmtU(a, args[0].len));
    return 0;
}
fn syserror(a: Allocator, _: []const u8, args0: Args) u8 {
    var args = args0;
    var into: []const u8 = "";
    var lead: []const u8 = "";
    while (args.len > 1 and args[0].len == 2 and args[0][0] == '-') : (args = args[2..]) {
        if (args[0][1] == 'e') into = args[1] else lead = args[1];
    }
    const n = S.parseInt(if (args.len > 0) args[0] else S.getVar("ERRNO") orelse "0") orelse return 1;
    if (n < 0 or n > 200) return 2;
    const t = text(a, "{s}{s}", .{ lead, u.strerr(@enumFromInt(n)) });
    if (into.len > 0) _ = S.setVar(into, t) else u.errf("{s}\n", .{t});
    return 0;
}
fn umask(a: Allocator, _: []const u8, args: Args) u8 {
    if (args.len > 0) return S.runEngine(a, std.mem.concat(a, []const u8, &.{ &.{"umask"}, args }) catch return 1);
    const cur = u.umask(0);
    _ = u.umask(cur);
    u.outf("{s}{o:0>3}\n", .{ if (cur & 0o700 != 0) "0" else "", cur });
    return 0;
}
fn testing(_: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    if (same(name, "[")) {
        if (args.len == 0 or !same(args[args.len - 1], "]")) {
            _ = warn(name, "']' expected", .{});
            return 2;
        }
        args = args[0 .. args.len - 1];
    }
    const T = @import("test.zig");
    T.quiet = true;
    defer T.quiet = false;
    const st = T.run(args);
    if (st != 2) return st;
    if (T.bad_int.len > 0) {
        _ = warn(name, "integer expression expected: {s}", .{T.bad_int});
        return 2;
    }
    const first = args[@min(@intFromBool(same(args[0], "!")), args.len - 1)];
    if (first.len == 2 and first[0] == '-') {
        if (std.mem.indexOfScalar(u8, "abcdefghkGLNOSnoprstuvwxz", first[1]) == null) _ = warn(name, "unknown condition: {s}", .{first}) else _ = warn(name, "{s}", .{if (args.len < 3) "argument expected" else "too many arguments"});
    } else if (same(first, "(")) {
        _ = warn(name, "argument expected", .{});
    } else if (args.len == 2) S.serr("parse error: condition expected: {s}", .{first}) else S.serr("condition expected: {s}", .{args[1]});
    return 2;
}
fn getopts(a: Allocator, name: []const u8, args: Args) u8 {
    if (args.len < 2) return warn(name, "not enough arguments", .{});
    const quiet = args[0].len > 0 and args[0][0] == ':';
    const spec = args[0][@intFromBool(quiet)..];
    const list = if (args.len > 2) args[2..] else S.pos_args.items;
    var ind: usize = @intCast(@max(S.parseInt(S.getVar("OPTIND") orelse "1") orelse 1, 0));
    var pos = S.optind_pos;
    if (ind < 1) {
        ind = 1;
        pos = 0;
    }
    defer {
        S.optind_pos = pos;
        _ = S.setVar("OPTIND", S.fmtU(a, ind));
    }
    if (ind > list.len) return 1;
    var arg = list[ind - 1];
    if (arg.len == 0) return 1;
    if (pos >= arg.len) {
        // the one before was the last of its word
        pos = 0;
        ind += 1;
        if (ind > list.len) return 1;
        arg = list[ind - 1];
    }
    if (pos == 0) {
        if (arg.len < 2 or arg[0] != '-' and arg[0] != '+') return 1;
        if (same(arg, "--")) {
            ind += 1;
            return 1;
        }
        pos = 1;
    }
    const letter = arg[pos .. pos + 1];
    const shown = if (arg[0] == '+') std.mem.concat(a, u8, &.{ "+", letter }) catch letter else letter;
    pos += 1;
    const at = if (letter[0] == ':') null else std.mem.indexOfScalar(u8, spec, letter[0]);
    var given: []const u8 = "";
    var result = shown;
    if (at == null) {
        result = "?";
        if (quiet) given = shown else _ = warn("", "bad option: {c}{s}", .{ arg[0], letter });
    } else if (at.? + 1 < spec.len and spec[at.? + 1] == ':') {
        if (pos < arg.len) given = arg[pos..] else if (ind < list.len) {
            given = list[ind];
            ind += 1;
        } else {
            result = if (quiet) ":" else "?";
            if (quiet) given = shown else _ = warn("", "argument expected after {c}{s} option", .{ arg[0], letter });
            _ = S.setVar("OPTARG", given);
            _ = S.setVar(args[1], result);
            return 0;
        }
        pos = 0;
        ind += 1;
    }
    _ = S.setVar("OPTARG", given);
    return @intFromBool(!S.setVar(args[1], result));
}
pub fn trapIsFunction(a: Allocator, cmd: []const u8) bool {
    if (!std.mem.startsWith(u8, cmd, "TRAP")) return false;
    const name = cmd[0..(std.mem.indexOfScalar(u8, cmd, ' ') orelse return false)];
    if (!S.funcs.contains(name)) return false;
    printFunction(a, name);
    return true;
}
pub fn listSignals() u8 {
    for (1..32) |k| u.outf("{s}{s}", .{ switch (k) {
        6 => "IOT",
        29 => "POLL",
        else => u.signals[k],
    }, if (k < 31) " " else "\n" });
    return 0;
}
/// The choices of `select`, in columns.
pub fn selectList(items: Args) void {
    var wide: usize = 0;
    for (items) |x| wide = @max(wide, term.width(x));
    var digits: usize = 1;
    var k = items.len;
    while (k >= 10) : (k /= 10) digits += 1;
    const each = wide + digits + 4;
    const cols = if (term.size()) |sz| sz.col else 80;
    const across = @max((cols - 1) / each, 1);
    const rows = (items.len + across - 1) / across;
    for (0..rows) |r| {
        var i = r;
        while (i < items.len) : (i += rows) {
            u.errf("{d}) {s}", .{ i + 1, items[i] });
            var pad = each - 2 - term.width(items[i]) - std.fmt.count("{d}", .{i + 1});
            while (pad > 0) : (pad -= 1) u.err(" ");
        }
        u.err("\n");
    }
}
/// -N and +N count in the stack of directories.
fn stackAt(a: Allocator, spec: []const u8) ?usize {
    if (spec.len < 2 or spec[0] != '-' and spec[0] != '+') return null;
    const n = std.fmt.parseInt(usize, spec[1..], 10) catch return null;
    const len = S.dstack.items.len;
    _ = a;
    const from_top = (spec[0] == '+') != Z.opt(.pushdminus);
    if (n > len) return std.math.maxInt(usize);
    return if (from_top) n else len - n;
}
fn changeDir(a: Allocator, name: []const u8, dir0: []const u8, quiet: bool, flags: Args) u8 {
    var dir = dir0;
    const old = a.dupe(u8, S.curDir(a)) catch "";
    var taken: ?usize = null;
    if (stackAt(a, dir)) |n| {
        if (n == 0) return 0;
        if (n > S.dstack.items.len) return warn(name, "no such entry in dir stack", .{});
        taken = n - 1;
        dir = a.dupe(u8, S.dstack.items[n - 1]) catch return 1;
    }
    const back = same(dir, "-");
    if (back) dir = a.dupe(u8, S.getVar("OLDPWD") orelse old) catch return 1;
    if (dir.len == 0) dir = ".";
    if (dir[0] != '/' and !u.isDir(dir) and !back) {
        // cdpath, then a parameter that holds a directory
        const found = for (Z.fetch(a, "cdpath").list) |p| {
            const x = std.mem.concat(a, u8, &.{ p, "/", dir }) catch continue;
            if (u.isDir(x)) break x;
        } else null;
        if (found) |x| {
            dir = x;
            if (S.interactive) u.outf("{s}\n", .{tildeName(a, x)});
        } else if (Z.opt(.cdablevars)) if (S.getVar(dir)) |x| {
            dir = a.dupe(u8, x) catch dir;
        };
    }
    const st = u.stat(dir, true);
    if (st == null or st.?.mode & linux.S.IFMT != linux.S.IFDIR) return warn(name, "{s}: {s}", .{ if (st == null) "no such file or directory" else "not a directory", dir0 });
    var argv = u.Vec([]const u8).init(a);
    argv.pushSlice(flags);
    argv.pushSlice(&.{ "--", dir });
    if (!u.ok(linux.access(u.zstr(dir), 1))) return warn(name, "permission denied: {s}", .{dir0});
    const r = S.builtinCd(a, argv.items);
    if (r != 0) return r;
    if (taken) |k| {
        std.mem.copyForwards([]const u8, S.dstack.items[k..], S.dstack.items[k + 1 ..]);
        S.dstack.items.len -= 1;
    }
    if (Z.opt(.autopushd) or taken != null) pushOld(old);
    if (back and S.interactive) u.outf("{s}\n", .{tildeName(a, dir)});
    if (!quiet) hook("chpwd", &.{});
    return 0;
}
fn pushOld(old: []const u8) void {
    if (Z.opt(.pushdignoredups)) {
        var n: usize = 0;
        for (S.dstack.items) |x| if (!same(x, old)) {
            S.dstack.items[n] = x;
            n += 1;
        };
        S.dstack.items.len = n;
    }
    S.dstack.push(S.own(old));
    const l = S.dstack.items;
    std.mem.rotate([]const u8, l, l.len - 1);
    if (S.parseInt(S.getVar("DIRSTACKSIZE") orelse "")) |max| if (max > 0 and l.len > max) {
        S.dstack.items.len = @intCast(max);
    };
}
fn pushd(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    while (args.len > 0 and (same(args[0], "-q") or same(args[0], "-s"))) args = args[1..];
    if (args.len > 0 and same(args[0], "--")) args = args[1..];
    const old = a.dupe(u8, S.curDir(a)) catch return 1;
    if (args.len == 0 and !Z.opt(.pushdtohome)) {
        if (S.dstack.items.len == 0) return warn(name, "no other directory", .{});
        args = &.{"+1"};
    }
    const auto = Z.opt(.autopushd);
    Z.on[@intFromEnum(Z.Opt.autopushd)] = false;
    const by_number = args.len > 0 and stackAt(a, args[0]) != null;
    const st = changeDir(a, name, if (args.len == 0) S.getVar("HOME") orelse "/" else args[0], false, &.{});
    Z.on[@intFromEnum(Z.Opt.autopushd)] = auto;
    if (st != 0) return st;
    if (!by_number) pushOld(old);
    if (!Z.opt(.pushdsilent) and S.interactive) return dirs(a, "dirs", &.{});
    return 0;
}
fn popd(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    while (args.len > 0 and (same(args[0], "-q") or same(args[0], "-s"))) args = args[1..];
    if (S.dstack.items.len == 0) return warn(name, "directory stack empty", .{});
    const n = if (args.len > 0) stackAt(a, args[0]) orelse 0 else 0;
    if (n > S.dstack.items.len) return warn(name, "no such entry in dir stack", .{});
    const k = if (n == 0) 0 else n - 1;
    const to = a.dupe(u8, S.dstack.items[k]) catch return 1;
    std.mem.copyForwards([]const u8, S.dstack.items[k..], S.dstack.items[k + 1 ..]);
    S.dstack.items.len -= 1;
    if (n > 0) return 0;
    const auto = Z.opt(.autopushd);
    Z.on[@intFromEnum(Z.Opt.autopushd)] = false;
    defer Z.on[@intFromEnum(Z.Opt.autopushd)] = auto;
    const st = changeDir(a, name, to, false, &.{});
    if (st == 0 and !Z.opt(.pushdsilent) and S.interactive) _ = dirs(a, "dirs", &.{});
    return st;
}
fn dirs(a: Allocator, _: []const u8, args0: Args) u8 {
    var args = args0;
    var long = false;
    var lines = false;
    var numbers = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        'l' => long = true,
        'p' => lines = true,
        'v' => numbers = true,
        'c' => {
            S.dstack.items.len = 0;
            return 0;
        },
        else => {},
    };
    if (args.len > 0) {
        _ = setSpecial(a, "dirstack", args);
        return 0;
    }
    for (0..S.dstack.items.len + 1) |k| {
        const d = if (k == 0) S.curDir(a) else S.dstack.items[k - 1];
        const t = if (long) d else tildeName(a, d);
        if (numbers) u.outf("{d}\t{s}\n", .{ k, t }) else u.outf("{s}{s}", .{ t, if (lines or k == S.dstack.items.len) "\n" else " " });
    }
    return 0;
}

// ----- modules
const known_modules = [_][]const u8{
    "attr", "cap", "clone", "compctl", "complete", "complist", "computil", "curses", "datetime", "deltochar", "example", "files", "hlgroup", "langinfo", "main", "mapfile", "mathfunc", "nearcolor",
    "net/socket", "net/tcp", "param/private", "parameter", "pcre", "random", "regex", "rlimits", "sched", "stat", "system", "termcap", "terminfo", "watch", "zftp", "zle", "zleparameter", "zprof", "zpty", "zselect", "zutil",
};
/// The ones whose commands are not there.
const missing_modules = [_][]const u8{ "attr", "cap", "clone", "curses", "example", "zftp" };
pub fn loaded(name: []const u8) bool {
    for (modules.items) |x| if (same(x, name)) return true;
    return false;
}
// what a shell with a line editor has loaded when the first plugin asks
const at_once = std.StaticStringMap(void).initComptime(.{ .{"zsh/zle"}, .{"zsh/parameter"}, .{"zsh/zleparameter"}, .{"zsh/zutil"}, .{"zsh/main"}, .{"zsh/complete"} });
/// Is there a module for this operator of [[ ]]?
pub fn condition(op: []const u8) bool {
    return same(op, "-pcre-match") and loaded("zsh/pcre") or same(op, "-regex-match") and loaded("zsh/regex");
}
pub fn frameName(f: anytype) []const u8 {
    return if (same(f.name, "source")) f.source else if (same(f.name, "main")) S.script_name else f.name;
}
/// Some builtins bring their module with them.
pub fn bring(module: []const u8) void {
    if (!loaded(module)) modules.push(S.own(module));
}
/// zmodload -FL [-P NAME] MODULE: what the module has; only that of zsh/mathfunc is known.
fn moduleFeatures(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var to: ?[]const u8 = null;
    while (option(&args)) {
        if (std.mem.endsWith(u8, args[0], "P") and args.len > 1) {
            to = args[1];
            args = args[1..];
        }
        args = args[1..];
    }
    if (args.len == 0) return warn(name, "-F requires a module name", .{});
    if (!loaded(args[0])) return warn(name, "module `{s}' is not yet loaded", .{args[0]});
    var o = u.Vec([]const u8).init(a);
    if (same(args[0], "zsh/mathfunc")) for (Z.math_functions) |f| o.push(std.mem.concat(a, u8, &.{ "f:", f }) catch return 1);
    if (to) |t| return @intFromBool(!Z.setList(a, t, o.items));
    if (o.items.len > 0) u.outf("zmodload -F {s}", .{args[0]});
    for (o.items) |f| u.outf(" +{s}", .{f});
    if (o.items.len > 0) u.out("\n");
    return 0;
}
fn zmodload(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var flags: std.StaticBitSet(256) = .initEmpty();
    for (args) |x| if (x.len > 1 and x[0] == '-' and std.mem.indexOfScalar(u8, x, 'F') != null and std.mem.indexOfScalar(u8, x, 'L') != null) return moduleFeatures(a, name, args);
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| flags.set(ch);
    if (args.len == 0) {
        for (modules.items) |m| u.outf("{s}\n", .{m});
        return 0;
    }
    if (flags.isSet('a') or flags.isSet('A') or flags.isSet('d')) return 0;
    if (flags.isSet('F')) args = args[0..1];
    var st: u8 = 0;
    for (args) |x| {
        if (flags.isSet('e')) {
            if (!loaded(x) and !(S.interactive and at_once.has(x))) st = 1;
            continue;
        }
        if (flags.isSet('u')) {
            for (modules.items, 0..) |m, k| if (same(m, x)) {
                modules.items[k] = modules.items[modules.items.len - 1];
                modules.pop();
                break;
            };
            continue;
        }
        const short = if (std.mem.startsWith(u8, x, "zsh/")) x[4..] else x;
        const there = for (known_modules) |m| {
            if (same(m, short)) break true;
        } else false;
        const lacking = for (missing_modules) |m| {
            if (same(m, short)) break true;
        } else false;
        if (!there or lacking) {
            st = if (flags.isSet('s')) 1 else warn(name, "module `{s}' is not available", .{x});
            continue;
        }
        if (!loaded(x)) modules.push(S.own(x));
        if (same(short, "mathfunc")) mathfunc = true;
    }
    return st;
}

const Style = struct { pattern: []const u8, name: []const u8, vals: Args, eval: bool = false };
var styles = u.Vec(Style).init(u.alloc);
/// Styles with more parts, and parts that are not patterns, come first.
fn weight(pattern: []const u8) usize {
    var w: usize = 0;
    var it = std.mem.splitScalar(u8, pattern, ':');
    while (it.next()) |part| w += if (same(part, "*")) 1000 else if (std.mem.indexOfAny(u8, part, "*?[(") != null) 1001 else 1002;
    return w;
}
fn findStyle(a: Allocator, context: []const u8, name: []const u8) ?Args {
    var best: ?Style = null;
    for (styles.items) |s| if (same(s.name, name)) {
        var p = G.Pattern.init(a, s.pattern);
        if (p.matches(context) and (best == null or weight(s.pattern) > weight(best.?.pattern))) best = s;
    };
    const s = best orelse return null;
    if (!s.eval) return s.vals;
    S.dropVar("reply");
    _ = S.evalAs("style", std.mem.join(a, " ", s.vals) catch return null);
    return dupList(a, Z.fetch(a, "reply").list);
}
fn isTrue(x: []const u8) bool {
    for ([_][]const u8{ "true", "yes", "on", "1" }) |t| if (same(t, x)) return true;
    return false;
}
fn zstyle(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var kind: u8 = 0;
    if (args.len > 0 and args[0].len == 2 and args[0][0] == '-') {
        if (args[0][1] != '-') kind = args[0][1];
        args = args[1..];
    }
    switch (kind) {
        0, 'e' => {
            if (args.len == 0) {
                for (styles.items) |s| {
                    u.outf("{s}\n        {s} {s}\n", .{ s.pattern, s.name, std.mem.join(a, " ", s.vals) catch "" });
                }
                return 0;
            }
            if (args.len < 2) return warn(name, "not enough arguments", .{});
            var vals = u.Vec([]const u8).init(u.alloc);
            for (args[2..]) |x| vals.push(S.own(x));
            const new = Style{ .pattern = S.own(args[0]), .name = S.own(args[1]), .vals = vals.items, .eval = kind == 'e' };
            for (styles.items) |*s| if (same(s.pattern, new.pattern) and same(s.name, new.name)) {
                s.* = new;
                return 0;
            };
            styles.push(new);
            return 0;
        },
        'L' => {
            for (styles.items) |s| {
                u.outf("zstyle {s}{s} {s}", .{ if (s.eval) "-e " else "", quote(a, s.pattern), quote(a, s.name) });
                for (s.vals) |x| u.outf(" {s}", .{quote(a, x)});
                u.out("\n");
            }
            return 0;
        },
        'd' => {
            var n: usize = 0;
            for (styles.items) |s| {
                const gone = args.len == 0 or same(s.pattern, args[0]) and (args.len == 1 or for (args[1..]) |x| {
                    if (same(x, s.name)) break true;
                } else false);
                if (gone) continue;
                styles.items[n] = s;
                n += 1;
            }
            styles.items.len = n;
            return 0;
        },
        'g' => {
            if (args.len == 0) return warn(name, "not enough arguments", .{});
            var o = u.Vec([]const u8).init(a);
            for (styles.items) |s| {
                if (args.len == 1) o.push(s.pattern) else if (same(s.pattern, args[1])) if (args.len == 2) o.push(s.name) else if (same(s.name, args[2])) o.pushSlice(s.vals);
            }
            _ = Z.setList(a, args[0], o.items);
            return @intFromBool(o.items.len == 0);
        },
        's', 'b', 'a' => {
            if (args.len < 3) return warn(name, "not enough arguments", .{});
            const vals = findStyle(a, args[0], args[1]);
            switch (kind) {
                's' => _ = S.setVar(args[2], if (vals) |v| std.mem.join(a, if (args.len > 3) args[3] else " ", v) catch "" else ""),
                'b' => _ = S.setVar(args[2], if (vals != null and vals.?.len > 0 and isTrue(vals.?[0])) "yes" else "no"),
                else => _ = Z.setList(a, args[2], vals orelse &.{}),
            }
            return @intFromBool(vals == null or kind == 'b' and !(vals.?.len > 0 and isTrue(vals.?[0])));
        },
        't', 'T' => {
            if (args.len < 2) return warn(name, "not enough arguments", .{});
            const vals = findStyle(a, args[0], args[1]) orelse return if (kind == 'T') 0 else 2;
            if (args.len == 2) return @intFromBool(!(vals.len > 0 and isTrue(vals[0])));
            for (args[2..]) |x| for (vals) |v| if (same(x, v)) return 0;
            return 1;
        },
        'm' => {
            if (args.len < 3) return warn(name, "not enough arguments", .{});
            const vals = findStyle(a, args[0], args[1]) orelse return 1;
            var p = G.Pattern.init(a, args[2]);
            for (vals) |v| if (p.matches(v)) return 0;
            return 1;
        },
        else => return warn(name, "bad option: -{c}", .{kind}),
    }
}
const Formatter = struct {
    a: Allocator,
    specs: [256]?[]const u8 = @splat(null),
    presence: bool,
    o: u.Vec(u8),
    f: []const u8,

    /// Text from i to `stop` (0: the end); where that is, or null when it is missing.
    fn part(z: *Formatter, from: usize, stop: u8, skip: bool) ?usize {
        const f = z.f;
        var i = from;
        while (i < f.len and (stop == 0 or f[i] != stop)) : (i += 1) {
            if (f[i] != '%') {
                if (!skip) z.o.push(f[i]);
                continue;
            }
            const start = i;
            i += 1;
            var right = i < f.len and f[i] == '-';
            if (right) i += 1;
            const min = z.number(&i);
            const test_ = i < f.len and f[i] == '(';
            if (test_ and i + 1 < f.len and f[i + 1] == '-') {
                right = true;
                i += 1;
            }
            var max: ?usize = null;
            if (i < f.len and (f[i] == '.' or test_)) {
                i += 1;
                max = z.number(&i);
            }
            if (i >= f.len) {
                if (!skip) z.o.pushSlice(f[start..]);
                return if (stop == 0) f.len else null;
            }
            const spec = z.specs[f[i]];
            if (test_) {
                const want: i64 = @intCast(min orelse max orelse 0);
                var not: bool = undefined;
                if (spec != null and spec.?.len > 0) {
                    if (z.presence) {
                        const have: i64 = if (want != 0) @intCast(term.width(spec.?)) else 1;
                        not = if (right) want < have else want >= have;
                    } else not = (Z.calc(z.a, spec.?) catch return null).int() != (if (right) -want else want);
                } else not = if (z.presence) !right else want != 0;
                i += 1;
                if (i >= f.len) return null;
                i = z.part(i + 1, f[i], skip or not) orelse return null;
                i = z.part(i + 1, ')', skip or !not) orelse return null;
            } else if (skip) {
                continue;
            } else if (spec) |x| {
                const len = @min(x.len, max orelse x.len);
                const pad = (min orelse 0) -| len;
                if (right) z.o.pushN(' ', pad);
                z.o.pushSlice(x[0..len]);
                if (!right) z.o.pushN(' ', pad);
            } else z.o.pushSlice(f[start .. i + 1]);
        }
        return i;
    }
    fn number(z: *Formatter, i: *usize) ?usize {
        const from = i.*;
        while (i.* < z.f.len and std.ascii.isDigit(z.f[i.*])) i.* += 1;
        return if (i.* > from) std.fmt.parseInt(usize, z.f[from..i.*], 10) catch 0 else null;
    }
};
fn zformat(a: Allocator, name: []const u8, args: Args) u8 {
    if (args.len < 3) return warn(name, "not enough arguments", .{});
    if (args[0].len != 2 or args[0][0] != '-') return warn(name, "invalid argument: {s}", .{args[0]});
    const how = args[0][1];
    if (how == 'f' or how == 'F') {
        // %c is replaced by what c:text gives
        var z = Formatter{ .a = a, .presence = how == 'F', .o = u.Vec(u8).init(a), .f = args[2] };
        z.specs['%'] = "%";
        z.specs[')'] = ")";
        for (args[3..]) |x| {
            if (x.len < 2 or x[0] == '-' or x[0] == '.' or std.ascii.isDigit(x[0]) or x[1] != ':') return warn(name, "invalid argument: {s}", .{x});
            z.specs[x[0]] = x[2..];
        }
        _ = z.part(0, 0, false);
        return @intFromBool(!S.setVar(args[1], z.o.items));
    }
    if (how != 'a') return warn(name, "invalid option: -{c}", .{how});
    // -a array separator left:right ...
    const Row = struct { left: []const u8, right: ?[]const u8 };
    var rows = u.Vec(Row).init(a);
    var wide: usize = 0;
    for (args[3..]) |x| {
        var left = u.Vec(u8).init(a);
        var i: usize = 0;
        while (i < x.len and x[i] != ':') : (i += 1) {
            if (x[i] == '\\' and i + 1 < x.len) i += 1;
            left.push(x[i]);
        }
        const more = i + 1 < x.len;
        if (more) wide = @max(wide, term.width(left.items));
        rows.push(.{ .left = left.items, .right = if (more) x[i + 1 ..] else null });
    }
    var o = u.Vec([]const u8).init(a);
    for (rows.items) |r| if (r.right) |right| {
        var line = u.Vec(u8).init(a);
        line.pushSlice(r.left);
        line.pushN(' ', wide - term.width(r.left));
        line.pushSlice(args[2]);
        line.pushSlice(right);
        o.push(line.items);
    } else o.push(r.left);
    return @intFromBool(!Z.setList(a, args[1], o.items));
}

const OptValue = struct { name: []const u8, arg: ?[]const u8 = null, joined: ?[]const u8 = null };
const OptArray = struct { name: []const u8, num: isize = 0, vals: u.Vec(*OptValue) };
const OptSpec = struct {
    name: []const u8,
    arg: bool = false,
    optional: bool = false,
    same: bool = false,
    many: bool = false,
    map: bool = false,
    busy: bool = false,
    to: ?*OptArray = null,
    vals: u.Vec(*OptValue),
};

fn optSpec(specs: []*OptSpec, name: []const u8) ?*OptSpec {
    for (specs) |s| if (same(s.name, name)) return s;
    return null;
}

/// The option that -M sends this one to; null for a cycle.
fn optMapped(specs: []*OptSpec, s: *OptSpec) ?*OptSpec {
    if (!s.map) return s;
    const m = optSpec(specs, s.to.?.name) orelse return s;
    if (m == s) {
        s.map = false;
        return s;
    }
    if (m.busy) return null;
    s.busy = true;
    defer s.busy = false;
    return optMapped(specs, m);
}

fn optAdd(a: Allocator, specs: []*OptSpec, given: *OptSpec, arg: ?[]const u8) void {
    const s = optMapped(specs, given) orelse given;
    var v: *OptValue = undefined;
    const fresh = s.many or s.vals.items.len == 0;
    if (fresh) {
        v = a.create(OptValue) catch return;
        v.* = .{ .name = std.mem.concat(a, u8, &.{ "-", given.name }) catch return };
    } else v = s.vals.items[0];
    v.arg = arg;
    v.joined = null;
    if (arg != null and !(s.arg and !s.optional and !s.same))
        v.joined = std.mem.concat(a, u8, &.{ "-", s.name, arg.? }) catch return;
    if (s.to) |to| {
        to.num += 1;
        if (fresh) to.vals.push(v);
    }
    if (fresh) s.vals.push(v);
}

fn zparseopts(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var remove = false;
    var extract = false;
    var fail = false;
    var keep = false;
    var map = false;
    var default: ?*OptArray = null;
    var assoc: ?[]const u8 = null;
    var from: []const u8 = "argv";
    var arrays = u.Vec(*OptArray).init(a);
    while (args.len > 0 and args[0].len > 0 and args[0][0] == '-') {
        const o = args[0];
        if (o.len == 1 or same(o, "--")) {
            args = args[1..];
            break;
        }
        const ch = o[1];
        if (ch == 'a' or ch == 'A' or ch == 'v') {
            if (ch == 'a' and default != null) return warn(name, "default array given more than once", .{});
            if (ch == 'A' and assoc != null) return warn(name, "associative array given more than once", .{});
            var v = o[2..];
            if (v.len == 0) {
                if (args.len < 2) return warn(name, "missing array name", .{});
                args = args[1..];
                v = args[0];
            }
            if (ch == 'A') assoc = v else if (ch == 'v') from = v else {
                const x = a.create(OptArray) catch return 1;
                x.* = .{ .name = v, .vals = u.Vec(*OptValue).init(a) };
                default = x;
                arrays.push(x);
            }
        } else if (o.len == 2 and std.mem.indexOfScalar(u8, "DEFKM", ch) != null) switch (ch) {
            'D' => remove = true,
            'E' => extract = true,
            'F' => fail = true,
            'K' => keep = true,
            else => map = true,
        } else break;
        args = args[1..];
    }
    if (args.len == 0) return warn(name, "missing option descriptions", .{});
    // the last one defined is looked at first
    var specs: []*OptSpec = a.alloc(*OptSpec, args.len) catch return 1;
    var room = specs.len;
    for (args) |x| {
        const s = a.create(OptSpec) catch return 1;
        s.* = .{ .name = "", .vals = u.Vec(*OptValue).init(a) };
        if (x.len == 0) return warn(name, "invalid option description: {s}", .{x});
        var p: usize = 0;
        while (p < x.len) : (p += 1) {
            if (x[p] == '\\' and p + 1 < x.len) {
                p += 1;
            } else if (p > 0 and (x[p] == '+' or x[p] == ':' or x[p] == '=')) break;
        }
        const raw = x[0..p];
        var t = x[p..];
        if (t.len > 0 and t[0] == '+') {
            s.many = true;
            t = t[1..];
        }
        if (t.len > 0 and t[0] == ':') {
            s.arg = true;
            t = t[1..];
            if (t.len > 0 and t[0] == ':') {
                s.optional = true;
                t = t[1..];
            }
            if (t.len > 0 and t[0] == '-') {
                s.same = true;
                t = t[1..];
            }
        }
        if (t.len > 0 and t[0] == '=') {
            s.map = map;
            for (arrays.items) |y| if (same(y.name, t[1..])) {
                s.to = y;
            };
            if (s.to == null) {
                const y = a.create(OptArray) catch return 1;
                y.* = .{ .name = t[1..], .vals = u.Vec(*OptValue).init(a) };
                arrays.push(y);
                s.to = y;
            }
        } else if (t.len > 0) {
            return warn(name, "invalid option description: {s}", .{x});
        } else {
            s.to = default;
            if (default == null and assoc == null) return warn(name, "no default array defined: {s}", .{x});
        }
        var n = u.Vec(u8).init(a);
        p = 0;
        while (p < raw.len) : (p += 1) {
            if (raw[p] == '\\' and p + 1 < raw.len) p += 1;
            n.push(raw[p]);
        }
        s.name = n.items;
        if (optSpec(specs[room..], s.name) != null) return warn(name, "option defined more than once: {s}", .{s.name});
        room -= 1;
        specs[room] = s;
        if (map and optMapped(specs[room..], s) == null) return warn(name, "cyclic option mapping: {s}", .{x});
    }
    const list = dupList(a, Z.fetch(a, from).list);
    var left = u.Vec([]const u8).init(a);
    var i: usize = 0;
    outer: while (i < list.len) : (i += 1) {
        const w = list[i];
        if (w.len == 0 or w[0] != '-') {
            if (!extract) break;
            left.push(w);
            continue;
        }
        if (w.len == 1 or same(w, "--")) {
            if (extract) left.push(w);
            i += 1;
            break;
        }
        var long: ?*OptSpec = null;
        for (specs) |s| if (if (s.arg) std.mem.startsWith(u8, w[1..], s.name) else same(w[1..], s.name)) {
            long = s;
            break;
        };
        var at: usize = 1;
        while (at < w.len) {
            const s = long orelse optSpec(specs, w[at .. at + 1]) orelse {
                if (fail) {
                    if (w[at] == '-') return warn(name, "bad option: -{s}", .{w[at..]});
                    return warn(name, "bad option: -{c}", .{w[at]});
                }
                if (!extract) break :outer;
                left.push(w);
                continue :outer;
            };
            at += s.name.len;
            if (!s.arg) {
                optAdd(a, specs, s, null);
            } else if (at < w.len) {
                optAdd(a, specs, s, w[at..]);
                break;
            } else if (!s.optional or (i + 1 < list.len and !std.mem.startsWith(u8, list[i + 1], "-"))) {
                if (i + 1 >= list.len) return warn(name, "missing argument for option: -{s}", .{s.name});
                i += 1;
                optAdd(a, specs, s, list[i]);
            } else optAdd(a, specs, s, null);
        }
    }
    left.pushSlice(list[@min(i, list.len)..]);
    for (specs) |s| if (s.map and s.vals.items.len == 0 and s.to.?.num == 0 and optSpec(specs, s.to.?.name) != null) {
        s.to.?.num = -1; // the name of another option, not of an array
    };
    for (arrays.items) |x| if (x.num >= 0 and (!keep or x.num > 0)) {
        var out = u.Vec([]const u8).init(a);
        for (x.vals.items) |v| if (v.joined) |j| out.push(j) else {
            out.push(v.name);
            if (v.arg) |g| out.push(g);
        };
        _ = Z.setList(a, x.name, out.items);
    };
    if (assoc) |x| {
        var any = false;
        for (specs) |s| any = any or s.vals.items.len > 0;
        if (!keep or any) {
            const v = S.getOrCreateVar(x) orelse return 1;
            if (!keep or v.arr == null or !v.arr.?.assoc) S.setArr(v, S.newArr(true));
            for (specs) |s| if (s.vals.items.len > 0) {
                var t = u.Vec(u8).init(a);
                for (s.vals.items) |y| if (y.arg) |g| t.pushSlice(g);
                S.arrPut(v.arr.?, std.mem.concat(a, u8, &.{ "-", s.name }) catch return 1, t.items);
            };
        }
    }
    if (remove) _ = Z.setList(a, from, left.items);
    return 0;
}

fn strftimeCmd(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var newline = true;
    var into: []const u8 = "";
    var reverse = false;
    while (option(&args)) : (args = args[1..]) for (args[0][1..]) |ch| switch (ch) {
        'n' => newline = false,
        'q' => {},
        'r' => reverse = true,
        's' => {
            if (args.len < 2) return warn(name, "argument expected: -s", .{});
            args = args[1..];
            into = args[0];
            break;
        },
        else => return warn(name, "bad option: -{c}", .{ch}),
    };
    if (args.len < 1) return warn(name, "not enough arguments", .{});
    var t: []const u8 = undefined;
    if (reverse) {
        if (args.len < 2) return warn(name, "not enough arguments", .{});
        var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
        tm.tm_isdst = -1;
        if (c.strptime(u.zstr(args[1]).ptr, u.zstr(args[0]).ptr, &tm) == null) return warn(name, "format not matched", .{});
        t = S.fmtU(a, c.mktime(&tm));
    } else t = strftime(a, args[0], if (args.len > 1) Z.number(a, args[1]) catch return 1 else u.nowSecs());
    if (into.len > 0) return @intFromBool(!S.setVar(into, t));
    u.outf("{s}{s}", .{ t, if (newline) "\n" else "" });
    return 0;
}
fn zstat(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var follow = true;
    var into: []const u8 = "";
    var assoc = false;
    var want: []const u8 = "";
    while (args.len > 0 and args[0].len > 1 and (args[0][0] == '-' or args[0][0] == '+')) : (args = args[1..]) {
        if (args[0][0] == '+') {
            want = args[0][1..];
            continue;
        }
        for (args[0][1..]) |ch| switch (ch) {
            'L' => follow = false,
            'A', 'H' => {
                if (args.len < 2) return warn(name, "missing parameter name", .{});
                args = args[1..];
                into = args[0];
                assoc = ch == 'H';
                break;
            },
            else => {},
        };
    }
    var o = u.Vec([]const u8).init(a);
    for (args) |file| {
        const st = u.stat(file, follow) orelse return warn(name, "{s}: no such file or directory", .{file});
        const fields = [_]struct { []const u8, i128 }{
            .{ "device", st.dev }, .{ "inode", st.ino }, .{ "mode", st.mode }, .{ "nlink", st.nlink }, .{ "uid", st.uid }, .{ "gid", st.gid }, .{ "rdev", st.rdev },
            .{ "size", st.size },  .{ "atime", st.atime }, .{ "mtime", st.mtime }, .{ "ctime", st.ctime },
        };
        for (fields) |f| if (want.len == 0 or same(want, f[0])) {
            if (assoc) o.push(f[0]);
            const v = text(a, "{d}", .{@as(i64, @truncate(f[1]))});
            o.push(if (into.len == 0 and want.len == 0) text(a, "{s: <8}{s}", .{ f[0], v }) else v);
        };
    }
    if (into.len > 0) {
        if (assoc) if (S.getOrCreateVar(into)) |v| if (v.arr == null or !v.arr.?.assoc) S.setArr(v, S.newArr(true));
        return @intFromBool(!Z.setList(a, into, o.items));
    }
    for (o.items) |x| u.outf("{s}\n", .{x});
    return 0;
}
fn echoti(_: Allocator, name: []const u8, args: Args) u8 {
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    for (terminfo) |t| if (same(t[0], args[0])) {
        u.out(t[1]);
        return 0;
    };
    if (same(args[0], "setaf") or same(args[0], "setab")) if (args.len > 1) {
        u.outf("\x1b[{s}8;5;{s}m", .{ if (args[0][4] == 'f') "3" else "4", args[1] });
        return 0;
    };
    return warn(name, "no such capability: {s}", .{args[0]});
}

fn addHook(a: Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    var gone = false;
    while (option(&args)) : (args = args[1..]) {
        if (args[0][1] == 'd' or args[0][1] == 'D') gone = true;
        if (args[0][1] == 'L') return 0;
    }
    if (args.len != 2) {
        u.err("Usage: add-zsh-hook hook function\nValid hooks are:\n  chpwd precmd preexec periodic zshaddhistory zshexit zsh_directory_name\n");
        return 1;
    }
    const known = for ([_][]const u8{ "chpwd", "precmd", "preexec", "periodic", "zshaddhistory", "zshexit", "zsh_directory_name" }) |x| {
        if (same(x, args[0])) break true;
    } else false;
    if (!known) return warn(name, "unknown hook: {s}", .{args[0]});
    const array = text(a, "{s}_functions", .{args[0]});
    var o = u.Vec([]const u8).init(a);
    for (Z.fetch(a, array).list) |x| if (!same(x, args[1])) o.push(a.dupe(u8, x) catch "") else if (!gone) return 0;
    if (!gone) {
        o.push(args[1]);
        if (!S.funcs.contains(args[1]) and fileThere(a, args[1])) _ = autoload(a, "autoload", &.{ "-U", args[1] });
    }
    return @intFromBool(!Z.setList(a, array, o.items));
}
fn isAtLeast(_: Allocator, _: []const u8, args: Args) u8 {
    if (args.len == 0) return 1;
    return @intFromBool(u.fileverCmp(args[0], if (args.len > 1) args[1] else Z.version) == .gt);
}
fn history(a: Allocator, _: []const u8, args: Args) u8 {
    return B.zshFc(a, "history", args);
}

// ===================== keys =====================
pub fn keyBytes(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '^' and i + 1 < s.len) {
            i += 1;
            o.push(if (s[i] == '?') 127 else s[i] & 31);
        } else if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'e', 'E' => o.push(27),
                'C', 'M' => if (i + 2 < s.len and s[i + 1] == '-') {
                    if (s[i] == 'M') {
                        o.push(s[i + 2] | 128);
                    } else o.push(if (s[i + 2] == '?') 127 else s[i + 2] & 31);
                    i += 2;
                },
                else => {
                    var stop = false;
                    const from = i - 1;
                    var e = i + 1;
                    if (std.ascii.isDigit(s[i])) while (e < s.len and e < i + 3 and std.ascii.isDigit(s[e])) : (e += 1) {};
                    if (s[i] == 'x') while (e < s.len and e < i + 3 and std.ascii.isHex(s[e])) : (e += 1) {};
                    const t = escapes(a, s[from..e], &stop, true);
                    o.pushSlice(if (t.len > 1 and t[0] == '\\') t[1..] else t);
                    i = e - 1;
                },
            }
        } else o.push(s[i]);
    }
    return o.items;
}
pub fn visible(a: Allocator, s: []const u8) []const u8 {
    return Z.nice(a, s, false);
}

/// The files of `zle -F`, whose functions are called while nothing is typed.
var watch_fds = u.Vec(i32).init(u.alloc);
var watch_widgets = u.Vec(bool).init(u.alloc);
var watch_names = u.Vec([]const u8).init(u.alloc);
pub fn watchedFiles() []const i32 {
    return watch_fds.items;
}
fn watch(fd: i32, f: ?[]const u8, widget: bool) bool {
    const at = std.mem.indexOfScalar(i32, watch_fds.items, fd);
    if (f) |name| {
        if (at) |k| {
            watch_names.items[k] = S.own(name);
            watch_widgets.items[k] = widget;
        } else {
            watch_widgets.push(widget);
            watch_fds.push(fd);
            watch_names.push(S.own(name));
        }
    } else if (at) |k| {
        watch_fds.items[k] = watch_fds.items[watch_fds.items.len - 1];
        watch_names.items[k] = watch_names.items[watch_names.items.len - 1];
        watch_widgets.items[k] = watch_widgets.items[watch_widgets.items.len - 1];
        watch_fds.pop();
        watch_names.pop();
        watch_widgets.pop();
    } else return false;
    return true;
}
pub fn fileReady(fd: i32, trouble: []const u8) void {
    const k = std.mem.indexOfScalar(i32, watch_fds.items, fd) orelse return;
    const f = watch_names.items[k];
    var num: [16]u8 = undefined;
    const n = u.bufPrint(&num, "{d}", .{fd}) catch return;
    const widget = watch_widgets.items[k];
    const known = if (widget) L.isWidget(f) else S.funcs.contains(f);
    const saved = S.last_status;
    if (known) L.callHandler(f, if (trouble.len > 0) &.{ f, n, trouble } else &.{ f, n }, widget);
    S.last_status = saved;
    // a file that is closed would be ready for ever
    if (!known or same(trouble, "nval")) _ = watch(fd, null, false);
}

pub fn watchCommand(name: []const u8, args: Args) u8 {
    var rest = args;
    var widget = false;
    while (rest.len > 0 and (same(rest[0], "-w") or same(rest[0], "-L"))) : (rest = rest[1..]) widget = widget or rest[0][1] == 'w';
    if (rest.len == 0) {
        for (watch_fds.items, watch_names.items, watch_widgets.items) |fd, f, w| u.outf("zle -F {s}{d} {s}\n", .{ if (w) "-w " else "", fd, f });
        return 0;
    }
    const fd: i32 = @intCast(S.parseInt(rest[0]) orelse return warn(name, "Bad file descriptor number for -F: {s}", .{rest[0]}));
    return @intFromBool(!watch(fd, if (rest.len > 1) rest[1] else null, widget));
}

pub fn globalAlias(name: []const u8) ?[]const u8 {
    return galiases.get(name);
}

/// What `time` prints, after $TIMEFMT.
pub fn printTimes(cmd: []const u8, real: i64, user: i64, sys: i64) void {
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    const f = S.getVar("TIMEFMT") orelse "";
    var i: usize = 0;
    while (i < f.len) : (i += 1) {
        if (f[i] != '%' or i + 1 >= f.len) {
            o.push(f[i]);
            continue;
        }
        i += 1;
        const clock = f[i] == '*' and i + 1 < f.len;
        const milli = f[i] == 'm' and i + 1 < f.len;
        if (clock or milli) i += 1;
        const ms = switch (f[i]) {
            'E' => real,
            'U' => user,
            'S' => sys,
            'P' => {
                u.putUint(&o, @intCast(if (real > 0) @divTrunc((user + sys) * 100, real) else 0), 10, 0, '0');
                o.push('%');
                continue;
            },
            'J' => {
                o.pushSlice(cmd);
                continue;
            },
            else => {
                o.push(f[i]);
                continue;
            },
        };
        const secs: u64 = @intCast(@divTrunc(ms, 1000));
        const part: u64 = @intCast(@mod(ms, 1000));
        if (milli) {
            u.putUint(&o, @intCast(ms), 10, 0, '0');
            o.pushSlice("ms");
        } else if (clock) {
            if (secs >= 3600) {
                u.putUint(&o, secs / 3600, 10, 0, '0');
                o.push(':');
            }
            if (secs >= 60) {
                u.putUint(&o, secs / 60 % 60, 10, if (secs >= 3600) 2 else 0, '0');
                o.push(':');
            }
            u.putUint(&o, secs % 60, 10, if (secs >= 60) 2 else 0, '0');
            o.push('.');
            u.putUint(&o, part, 10, 3, '0');
        } else {
            u.putUint(&o, secs, 10, 0, '0');
            o.push('.');
            u.putUint(&o, part / 10, 10, 2, '0');
            o.push('s');
        }
    }
    o.push('\n');
    u.flush();
    u.err(o.items);
}

/// What is still open at the end of the text: if, then, quote ...
fn openParts(a: Allocator, s: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    const words = Z.lexWords(a, std.mem.trimEnd(u8, s, "\n"));
    var first = true; // a command may start here
    var def = false; // name ( )
    const Table = std.StaticStringMap(enum { open, turn, close, go });
    const table = Table.initComptime(.{
        .{ "if", .open },     .{ "for", .open },    .{ "while", .open },   .{ "until", .open }, .{ "select", .open }, .{ "case", .open }, .{ "repeat", .open },
        .{ "foreach", .open }, .{ "function", .open }, .{ "then", .turn },  .{ "elif", .turn },  .{ "else", .turn },   .{ "fi", .close },  .{ "done", .close },
        .{ "esac", .close },  .{ "end", .close },   .{ "}", .close },      .{ "do", .go },      .{ "!", .go },
    });
    for (words, 0..) |w, i| {
        const top = if (o.items.len > 0) o.items[o.items.len - 1] else "";
        if (std.mem.indexOfScalar(u8, ";&|(){}", w[0]) != null and w[0] != '{' and w[0] != '}') {
            if (std.mem.startsWith(u8, w, "((") and w.len > 2) {
                if (!std.mem.endsWith(u8, w, "))")) o.push("math");
                first = false;
                continue;
            }
            if (w[0] == '(') {
                if (first and w.len == 1) o.push("subsh") else def = true;
                first = first or !def or w.len == 2;
                continue;
            }
            if (w[0] == ')' and !def and (same(top, "subsh") or same(top, "array"))) {
                o.pop();
                first = false;
                continue;
            }
            first = true;
            continue;
        }
        if (first and same(w, "{")) {
            o.push(if (def) "function" else if (same(top, "function")) "" else "cursh");
            if (o.items[o.items.len - 1].len == 0) o.pop();
            def = false;
            continue;
        }
        if (same(w, "{") and same(top, "function")) {
            first = true;
            continue;
        }
        def = false;
        if (first) if (table.get(w)) |kind| {
            switch (kind) {
                .open => o.push(w),
                .turn => if (o.items.len > 0) {
                    o.items[o.items.len - 1] = if (same(w, "elif")) "elif" else if (same(w, "then") and same(top, "elif")) "elif-then" else w;
                },
                .close => o.pop(),
                .go => {},
            }
            first = kind == .turn or kind == .go or same(w, "if") or same(w, "while") or same(w, "until");
            continue;
        };
        first = false;
        if (i + 1 < words.len) continue;
        // an open quote or $( in the last word
        var k: usize = 0;
        while (k < w.len) switch (w[k]) {
            '\\' => k += 2,
            '\'', '"', '`' => |q| {
                const e = S.skipQuotedRaw(w, k);
                var closed = e - k > 1 and w[e - 1] == q;
                if (closed and q != '\'') {
                    var n: usize = 0;
                    while (e - 2 - n > k and w[e - 2 - n] == '\\') n += 1;
                    closed = n % 2 == 0;
                }
                if (!closed) {
                    o.push(if (q == '"') "dquote" else if (q == '`') "bquote" else "quote");
                    break;
                }
                k = e;
            },
            '$' => {
                const e = @max(S.skipQuotedRaw(w, k), k + 1);
                if (k + 1 < w.len and (w[k + 1] == '(' or w[k + 1] == '{') and w[e - 1] != ')' and w[e - 1] != '}') {
                    o.push(if (w[k + 1] == '{') "braceparam" else if (k + 2 < w.len and w[k + 2] == '(') "mathsubst" else "cmdsubst");
                    break;
                }
                k = e;
            },
            else => k += 1,
        };
        if (std.mem.endsWith(u8, w, "=(")) o.push("array");
    }
    if (words.len > 0) {
        const last = words[words.len - 1];
        if (same(last, "|") or same(last, "&&") or same(last, "||") or same(last, "|&")) o.push(if (same(last, "|")) "pipe" else if (same(last, "&&")) "cmdand" else if (same(last, "||")) "cmdor" else "errpipe");
        if (last[last.len - 1] == '\\' and o.items.len == 0) return &.{};
    }
    if (std.mem.indexOf(u8, s, "<<") != null and o.items.len == 0) o.push("heredoc");
    return o.items;
}

/// Output that did not end its line gets a mark, and the prompt a line of its own.
pub fn endPartialLine() void {
    if (!Z.opt(.promptsp) or !Z.opt(.promptcr) or !B.editing()) return;
    const cols = if (term.size()) |sz| sz.col else 80;
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    o.pushSlice(if (c.geteuid() == 0) "\x1b[1m\x1b[7m#\x1b[27m\x1b[0m" else "\x1b[1m\x1b[7m%\x1b[27m\x1b[0m");
    o.pushN(' ', cols -| 1);
    o.pushSlice("\r \r");
    u.flush();
    u.err(o.items);
}
