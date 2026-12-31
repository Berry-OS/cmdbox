// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
//
// The rules are those of computil.c of zsh 5.9: Copyright (c) 1999 Sven Wischnowsky, all rights
// reserved; used under the licence of zsh, see packaging/zsh/LICENCE.

// sh_zutil.zig - the commands behind _describe, _arguments, _values, _tags and _path_files of zsh.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const term = @import("term.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const C = @import("sh_zcmd.zig");
const G = @import("sh_glob.zig");
const L = @import("sh_zle.zig");
const X = @import("sh_zcomp.zig");
const M = @import("sh_zmatch.zig");
const Allocator = std.mem.Allocator;
const same = u.same;
const starts = std.mem.startsWith;
const Args = []const []const u8;
const Words = u.Vec([]const u8);
const warn = C.warn;

fn dup(s: []const u8) []const u8 {
    return X.al().dupe(u8, s) catch @panic("oom");
}
fn cat(list: Args) []const u8 {
    return std.mem.concat(X.al(), u8, list) catch @panic("oom");
}
fn fmt(comptime f: []const u8, args: anytype) []const u8 {
    return u.allocPrint(X.al(), f, args) catch "";
}
fn words() Words {
    return Words.init(X.al());
}
fn holds(list: Args, s: []const u8) bool {
    for (list) |x| if (same(x, s)) return true;
    return false;
}
fn number(s: []const u8) i64 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return S.parseInt(s[0..i]) orelse 0;
}
/// The backslashes go away.
fn unslash(a: Allocator, s: []const u8, only: ?u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len and (only == null or s[i + 1] == only.?)) i += 1;
        o.push(s[i]);
    }
    return o.items;
}
/// Starts over with a new completion.
pub fn fresh() void {
    ca_first = null;
    ca_parsed = false;
    cv_parsed = false;
    cd_parsed = false;
    tags.items.len = 0;
    last_level = 0;
}

// ===================== compdescribe =====================
const Str = struct { str: []const u8, desc: ?[]const u8, match: []const u8, width: usize, other: ?*Str = null, kind: u8 = 0, set: *Set };
const Set = struct { opts: Args = &.{}, strs: []*Str = &.{} };
const Run = struct { kind: enum { simple, desc, spec, dummy, expl }, strs: []*Str = &.{}, count: usize = 0 };
var cd_parsed = false;
var cd_sep: []const u8 = "";
var cd_groups = false;
var cd_prew: usize = 0; // width of the widest string
var cd_gprew: usize = 0;
var cd_sets: []*Set = &.{};
var cd_runs: []Run = &.{};

fn describeInit(name: []const u8, hide: []const u8, mlen: []const u8, sep: []const u8, opts: Args, args0: Args, show: bool) u8 {
    const a = X.al();
    var args = args0;
    cd_parsed = false;
    cd_sep = dup(sep);
    const sw = term.width(sep);
    const cols = L.screenCols();
    const max = @max(4, @min(@as(usize, @intCast(std.math.clamp(S.parseInt(mlen) orelse 0, 0, 100000))), cols -| (sw + 4)));
    var grouped = false;
    if (args.len > 0 and same(args[0], "-g")) {
        grouped = true;
        args = args[1..];
    }
    var sets = u.Vec(*Set).init(a);
    while (args.len > 0) {
        const set = a.create(Set) catch return 1;
        set.* = .{};
        sets.push(set);
        const list = X.userList(args[0]) orelse return warn(name, "invalid argument: {s}", .{args[0]});
        args = args[1..];
        const strs = a.alloc(*Str, list.len) catch return 1;
        for (list, strs) |t, *s| {
            var e: usize = 0;
            while (e < t.len and t[e] != ':') e += if (t[e] == '\\' and e + 1 < t.len) 2 else 1;
            e = @min(e, t.len);
            const str = unslash(a, t[0..e], null);
            s.* = a.create(Str) catch return 1;
            s.*.* = .{ .str = str, .match = str, .desc = if (e < t.len) unslash(a, t[e + 1 ..], null) else null, .width = term.width(str), .set = set };
        }
        set.strs = strs;
        if (args.len > 0 and !starts(u8, args[0], "-")) {
            const m = X.userList(args[0]) orelse return warn(name, "invalid argument: {s}", .{args[0]});
            for (strs, 0..) |s, i| if (i < m.len) {
                s.match = m[i];
            };
            args = args[1..];
        }
        if (hide.len > 0) for (strs) |s| {
            if (hide.len > 1 and starts(u8, s.str, "--")) s.str = s.str[2..] else if (s.str.len > 0 and (s.str[0] == '-' or s.str[0] == '+')) s.str = s.str[1..];
        };
        var n: usize = 0;
        while (n < args.len and !same(args[n], "--")) n += 1;
        set.opts = std.mem.concat(a, []const u8, &.{ args[0..n], opts }) catch return 1;
        for (set.opts) |*x| @constCast(x).* = dup(x.*);
        args = args[@min(n + 1, args.len)..];
    }
    cd_sets = sets.items;
    cd_prew = 0;
    for (cd_sets) |set| for (set.strs) |s| {
        cd_prew = @max(cd_prew, term.width(s.str));
    };
    var runs = u.Vec(Run).init(a);
    cd_groups = false;
    if (show and grouped) {
        var mg = cols;
        while (true) {
            const g = gather(mg, max, sw);
            runs.items.len = 0;
            if (columns(&runs, g, max)) break;
            mg = g.most - 1;
        }
    } else if (show) {
        for (cd_sets) |set| {
            var with = u.Vec(*Str).init(a);
            var none = u.Vec(*Str).init(a);
            for (set.strs) |s| if (s.desc != null) with.push(s) else none.push(s);
            if (with.items.len > 0) runs.push(.{ .kind = .desc, .strs = with.items });
            if (none.items.len > 0) runs.push(.{ .kind = .simple, .strs = none.items });
        }
    } else for (cd_sets) |set| if (set.strs.len > 0) runs.push(.{ .kind = .simple, .strs = set.strs });
    cd_runs = runs.items;
    cd_parsed = true;
    return 0;
}
const Gathered = struct { groups: usize = 0, descs: usize = 0, most: usize = 0, wide: usize = 0 };
/// Strings with the same description belong together.
fn gather(most: usize, max: usize, sw: usize) Gathered {
    var r = Gathered{};
    for (cd_sets) |set| for (set.strs) |s| {
        s.kind = 0;
        s.other = null;
    };
    for (cd_sets, 0..) |set, si| for (set.strs, 0..) |s, i| {
        const desc = s.desc orelse continue;
        if (s.kind != 0) continue;
        var n: usize = 1;
        var width = s.width + sw;
        r.wide = @max(r.wide, width);
        var tail = &s.other;
        search: for (cd_sets[si..], 0..) |set2, sk| for (set2.strs[if (sk == 0) i + 1 else 0..]) |t| {
            if (t.desc == null or !same(desc, t.desc.?)) continue;
            width += 2 + t.width;
            if (width > max or n == most) break :search;
            r.wide = @max(r.wide, width);
            s.kind = 1;
            t.kind = 2;
            n += 1;
            tail.* = t;
            tail = &t.other;
        };
        tail.* = null;
        if (n > 1) r.groups += 1 else r.descs += 1;
        r.most = @max(r.most, n);
    };
    return r;
}
fn byText(_: void, x: *Str, y: *Str) bool {
    return G.compareNames(x.str, y.str, false) == .lt;
}
fn columns(runs: *u.Vec(Run), g: Gathered, max: usize) bool {
    const a = X.al();
    cd_groups = g.groups > 0;
    if (!cd_groups) {
        for (cd_sets) |set| {
            var with = u.Vec(*Str).init(a);
            var none = u.Vec(*Str).init(a);
            for (set.strs) |s| if (s.desc != null) with.push(s) else none.push(s);
            if (with.items.len > 0) runs.push(.{ .kind = .desc, .strs = with.items });
            if (none.items.len > 0) runs.push(.{ .kind = .simple, .strs = none.items });
        }
        return true;
    }
    var firsts = u.Vec(*Str).init(a);
    const wids = a.alloc(usize, g.most) catch return true;
    @memset(wids, 0);
    for (cd_sets) |set| for (set.strs) |s| {
        if (s.kind != 1) {
            if (s.kind == 0 and s.desc != null) {
                wids[0] = @max(wids[0], s.width);
                s.other = null;
                firsts.push(s);
            }
            continue;
        }
        // the widest one first
        var head: ?*Str = s;
        s.kind = 2;
        var p = s.other;
        s.other = null;
        while (p) |x| {
            const next = x.other;
            var at: *?*Str = &head;
            while (at.* != null and at.*.?.width > x.width) at = &at.*.?.other;
            x.other = at.*;
            at.* = x;
            p = next;
        }
        p = head;
        var i: usize = 0;
        while (p) |x| : (p = x.other) {
            wids[i] = @max(wids[i], x.width);
            i += 1;
        }
        firsts.push(head.?);
    };
    cd_gprew = 0;
    for (wids) |w| cd_gprew += w + 2;
    if (cd_gprew > max and g.wide > 1 and g.most > 1) return false;
    const list = firsts.items;
    const sorted = sorted: for (cd_sets) |set| {
        for (set.opts) |x| {
            if (starts(u8, x, "-V")) break :sorted false;
            if (starts(u8, x, "-J")) break :sorted true;
        }
    } else true;
    if (sorted) std.mem.sort(*Str, list, {}, byText);
    // equal descriptions next to each other
    var i: usize = 0;
    while (i + 1 < list.len) : (i += 1) {
        var k = i + 1;
        while (k < list.len) : (k += 1) if (same(list[i].desc.?, list[k].desc.?)) {
            const x = list[k];
            std.mem.copyBackwards(*Str, list[i + 2 .. k + 1], list[i + 1 .. k]);
            list[i + 1] = x;
            break;
        };
    }
    const all = a.dupe(*Str, list) catch return true;
    const now = a.alloc(?*Str, list.len) catch return true;
    for (list, now) |s, *n| n.* = s;
    for (0..g.most) |_| {
        var none: usize = 0;
        for (now) |*n| {
            const s = n.* orelse {
                none += 1;
                continue;
            };
            if (none > 0) runs.push(.{ .kind = .dummy, .strs = all, .count = none });
            none = 0;
            runs.push(.{ .kind = .spec, .strs = a.dupe(*Str, &.{s}) catch return true });
            n.* = s.other;
        }
        if (none > 0) runs.push(.{ .kind = .dummy, .strs = all, .count = none });
    }
    runs.push(.{ .kind = .expl, .strs = all, .count = all.len });
    for (cd_sets) |set| {
        var o = u.Vec(*Str).init(a);
        for (set.strs) |s| if (s.kind == 0 and s.desc == null) o.push(s);
        if (o.items.len > 0) runs.push(.{ .kind = .simple, .strs = o.items });
    }
    return true;
}
fn describeNext(params: Args) u8 {
    if (cd_runs.len == 0) return 1;
    const a = X.al();
    const run = cd_runs[0];
    cd_runs = cd_runs[1..];
    var mats = words();
    var dpys = words();
    var opts = words();
    const given = run.strs[0].set.opts;
    const cols = L.screenCols();
    const sw = term.width(cd_sep);
    var how: []const u8 = "packed";
    switch (run.kind) {
        .simple => {
            how = "";
            for (run.strs) |s| {
                mats.push(s.match);
                dpys.push(s.str);
            }
            var i: usize = 0;
            while (i < given.len) : (i += 1) {
                if (cd_groups and starts(u8, given[i], "-X")) {
                    if (given[i].len == 2) i += 1;
                } else opts.push(given[i]);
            }
        },
        .desc => {
            how = "";
            opts.push("-l");
            opts.pushSlice(given);
            for (run.strs) |s| {
                mats.push(s.match);
                var o = u.Vec(u8).init(a);
                o.pushSlice(s.str);
                o.pushN(' ', cd_prew + 2 -| term.width(s.str));
                var left = @as(i64, @intCast(cols)) - @as(i64, @intCast(cd_prew + sw + 3));
                while (left < 0 and cols > 0) left += @intCast(cols);
                if (cd_sep.len < left) {
                    o.pushSlice(cd_sep);
                    o.pushSlice(term.fit(s.desc.?, @as(usize, @intCast(left)) - cd_sep.len));
                }
                dpys.push(o.items);
            }
        },
        .spec => {
            mats.push(run.strs[0].match);
            dpys.push(run.strs[0].str);
            var done = false;
            for (given) |x| {
                if (!done and (starts(u8, x, "-J") or starts(u8, x, "-V"))) {
                    done = true;
                    opts.push(cat(&.{ "-2V", x[2..] }));
                } else opts.push(x);
            }
            if (!done) opts.items = std.mem.concat(a, []const u8, &.{ &.{"-2V-default-"}, opts.items }) catch return 1;
        },
        .dummy => {
            opts.push(fmt("-E{d}", .{run.count}));
            opts.pushSlice(given);
        },
        .expl => {
            opts.push(fmt("-E{d}", .{run.count}));
            opts.pushSlice(given);
            for (run.strs, 0..) |s, i| {
                if (i + 1 < run.strs.len and same(s.desc.?, run.strs[i + 1].desc.?)) {
                    dpys.push("");
                    continue;
                }
                const left = cols -| (cd_gprew + sw + 2);
                const d = term.fit(s.desc.?, left);
                var o = u.Vec(u8).init(a);
                o.pushSlice(cd_sep);
                o.pushSlice(d);
                o.pushN(' ', left -| term.width(d));
                dpys.push(o.items);
            }
        },
    }
    X.put(params[0], how);
    X.putList(params[1], opts.items);
    X.putList(params[2], mats.items);
    X.putList(params[3], dpys.items);
    return 0;
}
pub fn compdescribe(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    if (args.len < 3) return warn(name, "not enough arguments", .{});
    if (args[0].len != 2) return warn(name, "invalid argument: {s}", .{args[0]});
    switch (args[0][1]) {
        'i' => return describeInit(name, args[1], args[2], "", &.{}, args[3..], false),
        'I' => {
            if (args.len < 6) return warn(name, "not enough arguments", .{});
            const opts = X.dataList(args[4], false) orelse return warn(name, "unknown parameter: {s}", .{args[4]});
            return describeInit(name, args[1], args[2], args[3], opts, args[5..], true);
        },
        'g' => {
            if (!cd_parsed) return warn(name, "no parsed state", .{});
            if (args.len != 5) return warn(name, "{s}", .{if (args.len < 5) "not enough arguments" else "too many arguments"});
            return describeNext(args[1..]);
        },
        else => return warn(name, "invalid option: {s}", .{args[0]}),
    }
}

// ===================== comparguments =====================
const OptKind = enum { next, direct, odirect, equal, oequal };
const ArgKind = enum(u8) { normal = 1, opt = 2, rest = 3, rargs = 4, rrest = 5 };
const Arg = struct {
    next: ?*Arg = null,
    descr: []const u8 = "",
    xor: ?Args = null,
    action: []const u8 = "",
    kind: ArgKind = .normal,
    end: ?[]const u8 = null,
    opt: ?[]const u8 = null,
    num: i64 = 0,
    min: i64 = 0,
    direct: bool = false,
    active: bool = true,
    group: ?[]const u8 = null,

    fn isRest(x: *const Arg) bool {
        return @intFromEnum(x.kind) >= 3;
    }
};
const Opt = struct { name: []const u8, descr: ?[]const u8, xor: ?Args, kind: OptKind, args: ?*Arg, active: bool = true, num: usize, group: ?[]const u8, not: bool };
const Def = struct {
    snext: ?*Def = null,
    opts: u.Vec(*Opt),
    args: ?*Arg = null,
    rest: ?*Arg = null,
    single: ?*[188]?*Opt = null,
    match: []const u8,
    args_active: bool = true,
    sep: bool,
    nonarg: ?[]const u8,
};
const Cached = struct { arena: u.Arena, key: Args, def: ?*Def, used: u64 };
var ca_cache: [16]?Cached = @splat(null);
var clock: u64 = 0;

const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,

    fn at(p: *Parser, k: usize) u8 {
        return if (p.i + k < p.s.len) p.s[p.i + k] else 0;
    }
    /// Up to one of these characters that has no backslash.
    fn until(p: *Parser, ch: u8) []const u8 {
        const from = p.i;
        while (p.i < p.s.len and p.s[p.i] != ch) p.i += if (p.s[p.i] == '\\' and p.i + 1 < p.s.len) 2 else 1;
        return p.s[from..p.i];
    }
    /// (a b c) at the start.
    fn exclusions(p: *Parser, more: ?[]const u8) ?Args {
        var o = Words.init(p.a);
        p.i += 1;
        while (true) {
            while (p.at(0) == ' ' or p.at(0) == '\t') p.i += 1;
            if (p.i >= p.s.len) return null;
            if (p.s[p.i] == ')') break;
            const from = p.i;
            p.i += 1;
            while (p.i < p.s.len and p.s[p.i] != ')' and p.s[p.i] != ' ' and p.s[p.i] != '\t') p.i += 1;
            o.push(p.s[from..p.i]);
        }
        p.i += 1;
        if (more) |x| o.push(x);
        return o.items;
    }
    /// description:action; `many`: something may follow.
    fn arg(p: *Parser, more: bool, kind: ArgKind, num: i64, opts: i64, name: ?[]const u8, group: ?[]const u8) *Arg {
        const r = p.a.create(Arg) catch @panic("oom");
        r.* = .{ .kind = kind, .num = num, .min = num - opts, .opt = name, .group = group };
        r.descr = unslash(p.a, p.until(':'), ':');
        if (p.i < p.s.len) {
            p.i += 1;
            if (more) r.action = unslash(p.a, p.until(':'), ':') else {
                r.action = unslash(p.a, p.s[p.i..], ':');
                p.i = p.s.len;
            }
        }
        return r;
    }
};
fn singleIndex(pre: u8, ch: u8) ?usize {
    if (ch <= 0x20 or ch > 0x7e) return null;
    return @as(usize, ch - 0x21) + @as(usize, if (pre == '-') 0 else 94);
}
fn fixMin(d: *Def) void {
    var p = d.args;
    var n: i64 = 0;
    while (p) |x| : (p = x.next) {
        if (!x.direct) x.min = x.num - n;
        if (x.kind == .opt) n += 1;
    }
}
const Exclusive = struct { name: []const u8, axor: ?[]const u8 };
fn setName(a: Allocator, t: []const u8) Exclusive {
    if (t.len > 1 and t[0] == '(' and t[t.len - 1] == ')') {
        // (name): its parts exclude each other
        const n = t[1 .. t.len - 1];
        return .{ .name = std.mem.concat(a, u8, &.{ n, "-" }) catch "", .axor = n };
    }
    return .{ .name = std.mem.concat(a, u8, &.{ t, "-" }) catch "", .axor = null };
}
fn parseDefs(a: Allocator, name: []const u8, args0: Args) ?*Def {
    var args = args0;
    var pre: ?[]const u8 = null;
    var suf: []const u8 = "";
    if (std.mem.indexOf(u8, args[0], "%d")) |k| {
        pre = args[0][0..k];
        suf = args[0][k + 2 ..];
    }
    args = args[1..];
    var match: []const u8 = "r:|[_-]=* r:|=*";
    var nonarg: ?[]const u8 = null;
    var single = false;
    var sep = false;
    options: while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        for (args[0][1..]) |ch| {
            if (ch == 'M' or ch == 'A') break;
            if (ch != 's' and ch != 'S') break :options;
        }
        var k: usize = 1;
        while (k < args[0].len) : (k += 1) switch (args[0][k]) {
            's' => single = true,
            'S' => sep = true,
            else => |ch| {
                var v = args[0][k + 1 ..];
                if (v.len == 0) {
                    if (args.len < 2) break :options;
                    args = args[1..];
                    v = args[0];
                }
                if (ch == 'M') match = v else nonarg = v;
                break;
            },
        };
        args = args[1..];
    }
    if (args.len > 0 and same(args[0], ":")) args = args[1..];
    if (args.len == 0) return null;
    const make = struct {
        fn f(a_: Allocator, m: []const u8, s: bool, sep_: bool, non: ?[]const u8) *Def {
            const d = a_.create(Def) catch @panic("oom");
            d.* = .{ .opts = u.Vec(*Opt).init(a_), .match = m, .sep = sep_, .nonarg = non };
            if (s) {
                d.single = a_.create([188]?*Opt) catch @panic("oom");
                d.single.?.* = @splat(null);
            }
            return d;
        }
    }.f;
    const all = make(a, match, single, sep, nonarg);
    var ret = all;
    var pending: ?usize = null;
    var current: ?usize = null;
    var group: ?[]const u8 = null;
    var axor: ?[]const u8 = null;
    var foreign = false;
    var anum: i64 = 1;
    var i: usize = 0;
    while (i < args.len or pending != null) : (i += 1) {
        if (i >= args.len) {
            // the next set, with what all of them have in common
            i = 0;
            group = null;
            axor = null;
            fixMin(ret);
            ret.snext = make(a, match, single, sep, nonarg);
            ret = ret.snext.?;
            anum = 1;
            foreign = false;
            current = pending;
            pending = null;
        }
        const t = args[i];
        if (same(t, "-") and i + 1 < args.len) {
            foreign = current != null and i != current.? - 1;
            if (foreign) {
                if (pending == null and i > current.? - 1) pending = i + 1;
                i += 1;
            } else {
                i += 1;
                const x = setName(a, args[i]);
                if (x.name.len < 2) {
                    _ = warn(name, "empty set name", .{});
                    return null;
                }
                group = x.name;
                axor = x.axor;
                current = i;
            }
            continue;
        }
        if (same(t, "+") and i + 1 < args.len) {
            foreign = false;
            i += 1;
            const x = setName(a, args[i]);
            if (x.name.len < 2) {
                _ = warn(name, "empty group name", .{});
                return null;
            }
            group = x.name;
            axor = x.axor;
            continue;
        }
        if (foreign) continue;
        var p = Parser{ .a = a, .s = t };
        const not = p.at(0) == '!';
        if (not) p.i += 1;
        var xor: ?Args = null;
        if (p.at(0) == '(') {
            xor = p.exclusions(if (group != null) axor else null) orelse {
                _ = warn(name, "invalid argument: {s}", .{t});
                return null;
            };
        } else if (group != null and axor != null) xor = a.dupe([]const u8, &.{axor.?}) catch null;
        const ch = p.at(0);
        if (ch == '-' or ch == '+' or ch == '*' and (p.at(1) == '-' or p.at(1) == '+')) {
            const multi = ch == '*';
            if (multi) p.i += 1;
            const special = p.at(2) != 0 and std.mem.indexOfScalar(u8, ":[=-+", p.at(2)) == null;
            const both = (p.at(0) == '-' and p.at(1) == '+' or p.at(0) == '+' and p.at(1) == '-') and special;
            for ([_]u8{ '+', '-' }) |sign| {
                if (!both and sign == '+') continue;
                var q = p;
                if (!option(a, ret, &q, .{ .t = t, .cmd = name, .multi = multi, .sign = if (both) sign else null, .xor = xor, .group = group, .not = not, .pre = pre, .suf = suf })) return null;
            }
            continue;
        }
        if (ch == '*') {
            if (not) continue;
            var kind: ArgKind = .rest;
            p.i += 1;
            if (p.at(0) != ':') {
                _ = warn(name, "invalid rest argument definition: {s}", .{t});
                return null;
            }
            if (ret.rest != null) {
                _ = warn(name, "doubled rest argument definition: {s}", .{t});
                return null;
            }
            p.i += 1;
            if (p.at(0) == ':') {
                p.i += 1;
                kind = .rargs;
                if (p.at(0) == ':') {
                    p.i += 1;
                    kind = .rrest;
                }
            }
            ret.rest = p.arg(false, kind, -1, 0, null, group);
            ret.rest.?.xor = xor;
            continue;
        }
        if (not) continue;
        const direct = std.ascii.isDigit(ch);
        if (direct) {
            anum = 0;
            while (std.ascii.isDigit(p.at(0))) : (p.i += 1) anum = anum *| 10 +| (p.at(0) - '0');
        }
        anum += 1;
        if (p.at(0) != ':') {
            _ = warn(name, "invalid argument: {s}", .{t});
            return null;
        }
        p.i += 1;
        const optional = p.at(0) == ':';
        if (optional) p.i += 1;
        const x = p.arg(false, if (optional) .opt else .normal, anum - 1, 0, null, group);
        x.xor = xor;
        x.direct = direct;
        var link = &ret.args;
        while (link.* != null and link.*.?.num < anum - 1) link = &link.*.?.next;
        if (link.* != null and link.*.?.num == anum - 1) {
            _ = warn(name, "doubled argument definition: {s}", .{t});
            return null;
        }
        x.next = link.*;
        link.* = x;
    }
    fixMin(ret);
    return all;
}
const About = struct { t: []const u8, cmd: []const u8, multi: bool, sign: ?u8, xor: ?Args, group: ?[]const u8, not: bool, pre: ?[]const u8, suf: []const u8 };
fn option(a: Allocator, d: *Def, p: *Parser, b: About) bool {
    var from = p.i;
    var sign: []const u8 = "";
    if (b.sign) |s| {
        sign = a.dupe(u8, &.{s}) catch "";
        p.i += 1;
        from = p.i + 1;
    } else if (p.at(0) == '-' and p.at(1) == '-') p.i += 1;
    if (p.at(1) == 0) {
        _ = warn(b.cmd, "invalid argument: {s}", .{b.t});
        return false;
    }
    p.i += 1;
    while (p.i < p.s.len) {
        const ch = p.at(0);
        const n = p.at(1);
        if (ch == ':' or ch == '[' or (ch == '-' or ch == '+') and (n == ':' or n == '[') or ch == '=' and (n == ':' or n == '[' or n == '-')) break;
        p.i += if (ch == '\\' and n != 0) 2 else 1;
    }
    p.i = @min(p.i, p.s.len);
    const name = unslash(a, std.mem.concat(a, u8, &.{ sign, p.s[from..p.i] }) catch "", ':');
    var kind: OptKind = .next;
    switch (p.at(0)) {
        '-' => {
            kind = .direct;
            p.i += 1;
        },
        '+' => {
            kind = .odirect;
            p.i += 1;
        },
        '=' => {
            kind = .oequal;
            p.i += 1;
            if (p.at(0) == '-') {
                kind = .equal;
                p.i += 1;
            }
        },
        else => {},
    }
    var descr: ?[]const u8 = null;
    if (p.at(0) == '[') {
        p.i += 1;
        descr = p.until(']');
        if (p.i >= p.s.len) {
            _ = warn(b.cmd, "invalid option definition: {s}", .{b.t});
            return false;
        }
        p.i += 1;
    }
    if (p.i < p.s.len and p.at(0) != ':') {
        _ = warn(b.cmd, "invalid option definition: {s}", .{b.t});
        return false;
    }
    var xor = b.xor;
    if (!b.multi) xor = std.mem.concat(a, []const u8, &.{ b.xor orelse &.{}, &.{name} }) catch null;
    var first: ?*Arg = null;
    var tail = &first;
    var num: i64 = 1;
    var opts: i64 = 0;
    while (p.at(0) == ':') {
        p.i += 1;
        var end: ?[]const u8 = null;
        var k: ArgKind = .normal;
        var rest = false;
        if (p.at(0) == ':') {
            k = .opt;
            p.i += 1;
        } else if (p.at(0) == '*') {
            p.i += 1;
            if (p.at(0) != ':') end = p.until(':');
            if (p.at(0) != ':') {
                _ = warn(b.cmd, "invalid option definition: {s}", .{b.t});
                return false;
            }
            p.i += 1;
            k = .rest;
            if (p.at(0) == ':') {
                p.i += 1;
                k = .rargs;
                if (p.at(0) == ':') {
                    p.i += 1;
                    k = .rrest;
                }
            }
            rest = true;
        }
        const x = p.arg(!rest, k, num, opts, name, b.group);
        num += 1;
        if (k == .opt) opts += 1;
        x.end = end;
        tail.* = x;
        tail = &x.next;
        if (rest) break;
    }
    if (descr == null and b.pre != null and first != null and first.?.next == null and std.mem.trim(u8, first.?.descr, " \t").len > 0)
        descr = std.mem.concat(a, u8, &.{ b.pre.?, first.?.descr, b.suf }) catch null;
    const o = a.create(Opt) catch return false;
    o.* = .{ .name = name, .descr = descr, .xor = xor, .kind = kind, .args = first, .num = d.opts.items.len, .group = b.group, .not = b.not };
    d.opts.push(o);
    if (d.single) |s| if (name.len == 2 and name[1] != '-') if (singleIndex(name[0], name[1])) |k| {
        s[k] = o;
    };
    return true;
}
fn equalArgs(x: Args, y: Args) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!same(p, q)) return false;
    return true;
}
/// The place for definitions: found, or one that can be used for new ones.
fn slot(cache: *[16]?Cached, key: Args) struct { c: *?Cached, hit: bool } {
    clock += 1;
    var old: *?Cached = &cache[0];
    for (cache) |*c| if (c.*) |*x| {
        if (equalArgs(x.key, key)) {
            x.used = clock;
            return .{ .c = c, .hit = true };
        }
        if (old.* != null and x.used < old.*.?.used) old = c;
    } else {
        old = c;
    };
    if (old.*) |*x| x.arena.deinit();
    old.* = .{ .arena = u.Arena.init(u.alloc), .key = &.{}, .def = null, .used = clock };
    return .{ .c = old, .hit = false };
}
fn keep(c: *Cached, key: Args) void {
    const a = c.arena.allocator();
    const k = a.alloc([]const u8, key.len) catch return;
    for (key, k) |x, *y| y.* = a.dupe(u8, x) catch "";
    c.key = k;
}

fn getOpt(d: *Def, t: []const u8, full: bool, end: ?*usize) ?*Opt {
    for (d.opts.items) |p| if (p.active and same(p.name, t)) {
        if (end) |e| e.* = t.len;
        return p;
    };
    if (full) return null;
    for (d.opts.items) |p| if (p.active and (if (p.args == null or p.kind == .next) same(p.name, t) else starts(u8, t, p.name))) {
        var n = p.name.len;
        const eq = p.kind == .oequal or p.kind == .equal;
        if (eq and n < t.len and t[n] != '=') continue;
        if (eq and n < t.len) n += 1;
        if (end) |e| e.* = n;
        return p;
    };
    return null;
}
/// Several single letters in one word; those that want an argument after it go to `later`.
fn getSingle(d: *Def, t: []const u8, end: *usize, later: *?*u.Vec(*Opt)) ?*Opt {
    var r: ?*Opt = null;
    later.* = null;
    var i: usize = 1;
    while (i < t.len) : (i += 1) {
        const p: ?*Opt = if (singleIndex(t[0], t[i])) |k| d.single.?[k] else null;
        const o = p orelse return null;
        if (!o.active) return null;
        if (o.args != null) {
            if (o.kind != .next) {
                i += 1;
                if ((o.kind == .oequal or o.kind == .equal) and i < t.len and t[i] == '=') i += 1;
                end.* = i;
                return o;
            }
            if (later.* == null) {
                later.* = X.al().create(u.Vec(*Opt)) catch return null;
                later.*.?.* = u.Vec(*Opt).init(X.al());
            }
            later.*.?.push(o);
        }
        r = if (o.name[0] == t[0]) o else null;
    }
    if (r != null) end.* = t.len;
    return r;
}
fn foreignOpt(now: *Def, all: *Def, t: []const u8) bool {
    var p: ?*Def = all;
    while (p) |d| : (p = d.snext) {
        if (d == now) continue;
        for (d.opts.items) |o| if (same(o.name, t)) return true;
    }
    return false;
}
fn getArg(d: *Def, n0: i64) ?*Arg {
    if (!d.args_active) return null;
    var n = n0;
    var p = d.args;
    while (p) |x| : (p = x.next) {
        if (x.active and n >= x.min and n <= x.num) return x;
        if (!x.active) n += 1;
    }
    return if (d.rest != null and d.rest.?.active) d.rest else null;
}
fn inGroup(name: ?[]const u8, grp: ?[]const u8, whole: usize) bool {
    const g = grp orelse return true;
    const n = name orelse return false;
    return starts(u8, n, g) and n.len == g.len + whole;
}
/// What is on the line takes other options away.
fn inactive(d: *Def, xor: ?Args, cur: usize, options_: bool) void {
    const at: usize = @intCast(@max(X.current(), 0));
    if (xor == null and !options_ or cur > at) return;
    const single = !options_ and cur == at;
    for (if (options_) &[_][]const u8{"-"} else xor.?) |x0| {
        var x = x0;
        var whole: usize = 0;
        var grp: ?[]const u8 = null;
        var sep: usize = 0;
        while (sep < x.len and std.mem.indexOfScalar(u8, "+-:*", x[sep]) == null and !std.ascii.isDigit(x[sep])) {
            const k = std.mem.indexOfScalarPos(u8, x, sep, '-');
            if (k == null or k.? + 1 >= x.len) {
                whole = 1;
                sep = x.len;
                break;
            }
            sep = k.? + 1;
        }
        if (sep > 0) {
            grp = x[0..sep];
            x = x[sep..];
        }
        if (whole == 1 or same(x, ":")) {
            if (grp != null) {
                var p = d.args;
                while (p) |q| : (p = q.next) if (inGroup(q.group, grp, whole)) {
                    q.active = false;
                };
                if (d.rest) |q| if (inGroup(q.group, grp, whole)) {
                    q.active = false;
                };
            } else d.args_active = false;
        }
        if (whole == 1 or same(x, "-")) for (d.opts.items) |p| if (inGroup(p.group, grp, whole) and !(single and p.name.len > 2)) {
            p.active = false;
        };
        if (whole == 1 or same(x, "*")) if (d.rest) |q| if (inGroup(q.group, grp, whole)) {
            q.active = false;
        };
        if (whole == 1) continue;
        if (x.len > 0 and std.ascii.isDigit(x[0])) {
            const n = number(x);
            var p = d.args;
            while (p != null and p.?.num < n) p = p.?.next;
            if (p) |q| if (q.num == n and (grp == null or q.group != null and starts(u8, q.group.?, grp.?))) {
                q.active = false;
            };
        } else if (getOpt(d, x, true, null)) |o| if ((grp == null or o.group != null and starts(u8, o.group.?, grp.?)) and !(single and o.name.len > 2)) {
            o.active = false;
        };
    }
}
const State = struct {
    snext: ?*State = null,
    d: *Def,
    def: ?*Arg = null,
    ddef: ?*Arg = null,
    curopt: ?*Opt = null,
    dopt: ?*Opt = null,
    opt: i64 = 1,
    arg: bool = true,
    argbeg: i64 = 1,
    optbeg: i64 = 1,
    nargbeg: i64 = 1,
    restbeg: i64 = 1,
    curpos: i64,
    argend: i64,
    inopt: i64 = 0,
    inarg: bool = true,
    nth: i64 = 1,
    singles: bool = false,
    oopt: i64 = 0,
    actopts: usize = 1,
    args: *Words,
    oargs: []?*Words,
};
var ca_first: ?*State = null;
var ca_parsed = false;
var ca_last: State = undefined;
var ca_doff: usize = 0;

fn optArg(o: *Opt, t: []const u8) []const u8 {
    var k: usize = 0;
    var i: usize = 0;
    while (true) {
        if (k < o.name.len and o.name[k] == '\\') k += 1;
        if (i < t.len and (t[i] == '\\' or t[i] == '\'' or t[i] == '"')) i += 1;
        if (k >= o.name.len or i >= t.len or o.name[k] != t[i]) break;
        k += 1;
        i += 1;
    }
    if (i < t.len and (o.kind == .equal or o.kind == .oequal)) {
        if (t[i] == '\\') i += 1;
        if (i < t.len and t[i] == '=') i += 1;
    }
    return t[@min(i, t.len)..];
}
fn takesHere(o: *Opt, t: []const u8, pe: usize) bool {
    return o.kind == .direct or o.kind == .equal or o.kind == .odirect and pe < t.len or o.kind == .oequal and (pe < t.len or pe > 0 and t[pe - 1] == '=');
}
/// Go through the words of the line; true: this set does not fit.
fn parseLine(d: *Def, all: *Def, multi: bool) bool {
    const a = X.al();
    const line_words = X.wordList();
    const list = a.alloc([]const u8, line_words.len) catch return true;
    for (line_words, list) |x, *y| y.* = dup(x);
    const current: i64 = X.current();
    for (d.opts.items) |o| o.active = true;
    d.args_active = true;
    if (d.rest) |r| r.active = true;
    var p = d.args;
    while (p) |x| : (p = x.next) x.active = true;
    const argend: i64 = @as(i64, @intCast(list.len)) - 1;
    const args = a.create(Words) catch return true;
    args.* = words();
    const oargs = a.alloc(?*Words, d.opts.items.len) catch return true;
    @memset(oargs, null);
    const begin = struct {
        fn f(o: []?*Words, k: usize) *Words {
            if (o[k] == null) {
                o[k] = X.al().create(Words) catch @panic("oom");
                o[k].?.* = words();
            }
            return o[k].?;
        }
    }.f;
    var st = State{ .d = d, .curpos = current, .argend = argend, .args = args, .oargs = oargs };
    ca_last = st;
    defer {
        ca_last.actopts = 0;
        for (d.opts.items) |o| if (o.active) {
            ca_last.actopts += 1;
        };
    }
    if (list.len < 2) {
        ca_last.opt = 0;
        ca_last.arg = false;
        return false;
    }
    var nonarg: ?G.Pattern = if (d.nonarg) |x| G.Pattern.init(a, x) else null;
    var endpat: ?G.Pattern = null;
    var sopts: ?*u.Vec(*Opt) = null;
    var argxor: ?Args = null;
    var doff: usize = 0;
    var k: usize = 1;
    while (k < list.len) : (k += 1) {
        const line = list[k];
        const cur: i64 = @intCast(k + 1);
        const ucur: usize = k + 1;
        var ddef: ?*Arg = null;
        var adef: ?*Arg = null;
        var dopt: ?*Opt = null;
        var wasopt: ?*Opt = null;
        var arglast = false;
        st.singles = false;
        const sign = line.len > 0 and (line[0] == '-' or line[0] == '+');
        if (argxor) |x| {
            inactive(d, x, ucur - 1, false);
            argxor = null;
        }
        if (d.sep and cur != current and st.actopts > 0 and same(line, "--")) {
            inactive(d, null, ucur, true);
            st.actopts = 0;
            continue;
        }
        handled: {
            if (st.def) |def| {
                st.arg = false;
                if (st.curopt) |o| begin(oargs, o.num).push(line);
                st.opt = @intFromBool(def.kind == .opt);
                if (st.opt != 0 and def.opt != null) st.oopt += 1;
                if (def.isRest()) {
                    if (def.end != null and endpat != null and endpat.?.matches(line)) {
                        st.def = null;
                        st.curopt = null;
                        st.opt = 1;
                        st.arg = true;
                        st.argend = cur - 1;
                        ca_last.argend = cur - 1;
                        break :handled;
                    }
                } else if (def.next) |n| {
                    st.def = n;
                    st.argbeg = cur;
                    st.argend = argend;
                } else if (sopts != null and sopts.?.items.len > 0) {
                    const o = sopts.?.items[0];
                    sopts.?.items = sopts.?.items[1..];
                    st.curopt = o;
                    st.def = o.args;
                    st.opt = 0;
                    st.argbeg = cur;
                    st.optbeg = cur;
                    st.inopt = cur;
                    st.argend = argend;
                    doff = 0;
                    st.singles = true;
                    _ = begin(oargs, o.num);
                    break :handled;
                } else {
                    st.def = null;
                    st.curopt = null;
                    st.opt = 1;
                }
            } else {
                st.opt = 1;
                st.arg = true;
                st.curopt = null;
            }
            if (st.opt != 0) st.opt = @intCast(@min(line.len, 2));
            var pe: usize = 0;
            var found: ?*Opt = null;
            if (st.opt == 2 and sign) {
                if (getOpt(d, line, false, &pe)) |o| {
                    const eq = pe > 0 and line[pe - 1] == '=';
                    if (switch (o.kind) {
                        .oequal => k + 1 < list.len or eq,
                        .equal => eq or pe >= line.len,
                        else => true,
                    }) found = o else st.curopt = o;
                }
            }
            if (found) |o| {
                st.curopt = o;
                st.def = if (o.kind != .equal or pe > 0 and line[pe - 1] == '=') o.args else null;
                ddef = st.def;
                if (ddef != null) dopt = o;
                doff = pe;
                st.optbeg = cur;
                st.argbeg = cur;
                st.inopt = cur;
                st.argend = argend;
                st.singles = d.single != null and pe >= line.len and o.name.len == 2 and o.name[1] != '-';
                _ = begin(oargs, o.num);
                inactive(d, o.xor, ucur, false);
                if (st.def) |def| if (takesHere(o, line, pe)) {
                    if (!def.isRest()) st.def = def.next;
                    begin(oargs, o.num).push(optArg(o, line));
                };
                if (st.def != null) st.opt = 0 else {
                    if (d.single == null or o.name.len > 2) wasopt = o;
                    st.curopt = null;
                }
                break :handled;
            }
            if (st.opt == 2 and d.single != null and sign) {
                var o = getSingle(d, line, &pe, &sopts);
                if (cur != current and sopts != null and sopts.?.items.len > 0) {
                    o = sopts.?.items[0];
                    sopts.?.items = sopts.?.items[1..];
                    pe = line.len;
                }
                st.curopt = o;
                if (o) |x| {
                    _ = begin(oargs, x.num);
                    st.def = x.args;
                    ddef = if (x.kind == .next and cur == current) null else st.def;
                    dopt = x;
                    doff = pe;
                    st.optbeg = cur;
                    st.argbeg = cur;
                    st.inopt = cur;
                    st.argend = argend;
                    st.singles = pe >= line.len;
                    for (line[1..@max(1, pe)]) |ch| if (singleIndex(line[0], ch)) |n| if (d.single.?[n]) |y| {
                        _ = begin(oargs, y.num);
                        inactive(d, y.xor, ucur, false);
                    };
                    if (st.def) |def| if (takesHere(x, line, pe)) {
                        if (!def.isRest()) st.def = def.next;
                        begin(oargs, x.num).push(optArg(x, line));
                    };
                    if (st.def != null) st.opt = 0 else st.curopt = null;
                    break :handled;
                }
            }
            if (multi and sign and cur != current and foreignOpt(d, all, line)) return true;
            if (st.arg and cur <= current) {
                if (nonarg != null and cur < current and st.actopts > 0) {
                    if (nonarg.?.matches(line)) continue;
                    inactive(d, null, ucur + 1, true);
                    st.actopts = 0;
                }
                arglast = true;
                if (st.inopt != 0) {
                    st.inopt = 0;
                    st.nargbeg = cur - 1;
                    st.argend = argend;
                }
                if (d.args == null and d.rest == null and line.len > 0 and !sign) {
                    if (!multi and cur > current) break;
                    return true;
                }
                adef = getArg(d, st.nth);
                st.def = adef;
                if (adef) |def| if (def.kind == .rrest or def.kind == .rargs) {
                    if (ca_last.def != null) break;
                    st.opt = @intFromBool(cur == st.nargbeg + 1 and (!multi or line.len == 0 or sign));
                    st.optbeg = st.nargbeg;
                    st.argbeg = cur - 1;
                    st.argend = argend;
                    args.pushSlice(list[k..]);
                    ca_last = st;
                    ca_last.ddef = null;
                    ca_last.dopt = null;
                    break;
                };
                args.push(line);
                if (adef) |x| st.oopt = x.num - st.nth;
                if (st.def) |def| if (cur != current) {
                    argxor = def.xor;
                };
                if (st.def != null and st.def.?.isRest() and st.inarg) {
                    st.restbeg = cur;
                    st.inarg = false;
                } else if (st.def == null or !st.def.?.isRest()) st.inarg = true;
                st.nth += 1;
                st.def = null;
            }
        }
        if (st.def) |def| {
            if (st.curopt != null and (def.kind == .rrest or def.kind == .rargs) and def.end == null and k + 1 <= list.len and st.opt == 0 and st.inopt == cur) {
                if (cur < current) ca_last = st;
                begin(oargs, st.curopt.?.num).pushSlice(list[k..]);
                ca_last.ddef = null;
                ca_last.dopt = null;
                break;
            }
            if (def.end) |x| endpat = G.Pattern.init(a, x);
        }
        if (cur + 1 == current) {
            ca_last = st;
            ca_last.ddef = null;
            ca_last.dopt = null;
        } else if (cur == current and ca_last.def == null) {
            ca_last.def = ddef;
            if (ddef != null) {
                ca_last.singles = st.singles;
                if (st.curopt != null and st.curopt.?.kind == .next) {
                    ca_last.ddef = ddef;
                    ca_last.dopt = dopt;
                    ca_last.def = null;
                    ca_last.opt = 1;
                    st.curopt.?.active = true;
                } else {
                    ca_doff = doff;
                    ca_last.opt = 0;
                }
            } else {
                ca_last.def = adef;
                ca_last.opt = @intFromBool(!arglast or !multi or line.len == 0 or sign);
                ca_last.ddef = null;
                ca_last.dopt = null;
                ca_last.optbeg = st.nargbeg;
                ca_last.argbeg = st.restbeg;
                ca_last.argend = st.argend;
                ca_last.singles = st.singles;
                ca_last.oopt = st.oopt;
                if (wasopt) |o| o.active = true;
            }
        }
    }
    return false;
}
const Data = struct { descr: Words, act: Words, sub: Words };
fn addData(o: *Data, opt0: ?[]const u8, arg0: ?*Arg, optdef: ?*Opt, single: bool) void {
    var opt = opt0;
    var arg = arg0;
    var restr = false;
    var miss = false;
    var oopt: i64 = 1;
    var lopt = false;
    const st = &ca_last;
    const rest_arg = if (st.d.rest != null and st.d.rest.?.active) st.d.rest else null;
    while (true) {
        const add: i64 = if (opt != null) 0 else st.oopt;
        while (arg) |x| {
            if (opt == null and x.num >= 0 and !(x.min <= st.nth + add and x.num >= st.nth)) break;
            lopt = x.kind == .opt;
            if (opt == null and !lopt and oopt > 0) oopt = 0;
            const known = for (o.descr.items, o.act.items) |p, q| {
                if (same(p, x.descr) and same(q, x.action)) break true;
            } else false;
            if (single and x.opt == null) return;
            if (!known) {
                o.descr.push(x.descr);
                o.act.push(x.action);
                if (!restr) {
                    restr = x.kind == .rargs or x.kind == .rrest;
                    if (restr) X.restrict(if (x.kind == .rargs) st.optbeg else st.argbeg, st.argend);
                }
                const g = x.group orelse "";
                o.sub.push(if (x.opt) |n| (if (x.num > 0 and !x.isRest()) fmt("{s}option{s}-{d}", .{ g, n, x.num }) else fmt("{s}option{s}-rest", .{ g, n })) else if (x.num > 0) fmt("{s}argument-{d}", .{ g, x.num }) else fmt("{s}argument-rest", .{g}));
            }
            if (x.kind == .normal and opt != null and optdef != null and (optdef.?.kind == .next or optdef.?.kind == .odirect or optdef.?.kind == .oequal)) return;
            if (single) break;
            if (opt == null) {
                if (x.num >= 0 and x.next == null and miss) arg = rest_arg else {
                    const num = x.num;
                    const rest = num != x.min and num == st.nth;
                    arg = x.next;
                    if (arg) |y| {
                        if (y.num != num + 1) miss = true;
                    } else if (rest or oopt > 0) {
                        arg = rest_arg;
                        oopt = -1;
                    }
                }
            } else {
                if (!lopt) break;
                arg = x.next;
            }
        }
        if (!single and opt != null and (lopt or st.oopt != 0)) {
            opt = null;
            arg = getArg(st.d, st.nth);
            continue;
        }
        if (opt == null and oopt > 0) {
            oopt = -1;
            arg = rest_arg;
            continue;
        }
        return;
    }
}
fn escapeColons(s: []const u8) []const u8 {
    var o = u.Vec(u8).init(X.al());
    for (s) |ch| {
        if (ch == ':') o.push('\\');
        o.push(ch);
    }
    return o.items;
}
fn counted(name: []const u8, args: Args, comptime spec: []const struct { u8, usize, usize }) bool {
    const n = args.len - 1;
    inline for (spec) |s| if (args[0][1] == s[0]) {
        if (n < s[1]) {
            _ = warn(name, "not enough arguments", .{});
            return false;
        }
        if (n > s[2]) {
            _ = warn(name, "too many arguments", .{});
            return false;
        }
        return true;
    };
    _ = warn(name, "invalid option: {s}", .{args[0]});
    return false;
}
const many = 1 << 30;
pub fn comparguments(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    if (args[0].len != 2 or args[0][0] != '-') return warn(name, "invalid argument: {s}", .{args[0]});
    if (args[0][1] != 'i' and !ca_parsed) return warn(name, "no parsed state", .{});
    if (!counted(name, args, &.{ .{ 'i', 2, many }, .{ 'D', 3, 3 }, .{ 'O', 4, 4 }, .{ 'L', 3, 4 }, .{ 's', 1, 1 }, .{ 'M', 1, 1 }, .{ 'a', 0, 0 }, .{ 'W', 3, 3 }, .{ 'n', 1, 1 } })) return 1;
    switch (args[0][1]) {
        'i' => {
            if (X.current() <= 1 or X.wordList().len == 0) return 1;
            const got = slot(&ca_cache, args[1..]);
            const c = &got.c.*.?;
            if (!got.hit) {
                keep(c, args[1..]);
                c.def = parseDefs(c.arena.allocator(), name, c.key);
            }
            const all = c.def orelse {
                c.key = &.{};
                return 1;
            };
            ca_doff = 0;
            const multi = all.snext != null;
            var states: ?*State = null;
            var d: ?*Def = all;
            var used = false;
            while (d) |x| : (d = x.snext) {
                if (parseLine(x, all, multi)) {
                    if (x.snext == null) break;
                    continue;
                }
                used = true;
                const s = X.al().create(State) catch return 1;
                s.* = ca_last;
                s.snext = states;
                states = s;
            }
            var ret: u8 = 0;
            if (!used) {
                ret = 1;
                states = X.al().create(State) catch return 1;
                states.?.* = ca_last;
                states.?.snext = null;
            }
            ca_first = states;
            ca_last = states.?.*;
            ca_parsed = true;
            return ret;
        },
        'D', 'L' => {
            var o = Data{ .descr = words(), .act = words(), .sub = words() };
            var ret: u8 = 1;
            const by_name = args[0][1] == 'L';
            if (!by_name) X.ignorePrefix(ca_doff);
            var s = ca_first;
            while (s) |x| : (s = x.snext) {
                if (by_name) {
                    const opt = getOpt(x.d, args[1], true, null) orelse continue;
                    if (opt.args == null) continue;
                    ret = 0;
                    addData(&o, opt.name, opt.args, opt, true);
                } else if (x.def) |def| {
                    ret = 0;
                    addData(&o, def.opt, def, x.curopt, ca_doff > 0);
                }
            }
            if (ret == 0) {
                const to = args[if (by_name) 2 else 1..];
                X.putList(to[0], o.descr.items);
                X.putList(to[1], o.act.items);
                if (to.len > 2) X.putList(to[2], o.sub.items);
            }
            return ret;
        },
        'O' => {
            var lists: [4]Words = .{ words(), words(), words(), words() };
            var ret: u8 = 1;
            var s = ca_first;
            while (s) |x| : (s = x.snext) {
                if (x.actopts == 0) continue;
                const def = x.def;
                if (!(x.opt != 0 or ca_doff > 0 and def != null or def != null and def.?.opt != null and (def.?.kind == .opt or @intFromEnum(def.?.kind) >= 4 and def.?.num < 0))) continue;
                if (def) |y| if (@intFromEnum(y.kind) >= 4) {
                    if (!(if (y.kind == .rargs) x.curpos == x.argbeg + 1 else X.current() == 1)) continue;
                };
                ret = 0;
                for (x.d.opts.items) |o| if (o.active and !o.not) {
                    const t = if (o.descr) |y| cat(&.{ escapeColons(o.name), ":", y }) else escapeColons(o.name);
                    const l = &lists[
                        switch (o.kind) {
                            .next => 0,
                            .direct => 1,
                            .odirect => 2,
                            else => 3,
                        }
                    ];
                    if (!holds(l.items, t)) l.push(t);
                };
            }
            if (ret == 0) {
                for (lists, args[1..5]) |l, n| X.putList(n, l.items);
                return 0;
            }
            return if (ca_first.?.singles) 2 else 1;
        },
        's' => {
            var s = ca_first;
            while (s) |x| : (s = x.snext) if (x.d.single != null and x.singles and x.actopts > 0) {
                X.put(args[1], if (x.ddef != null and x.dopt != null) switch (x.dopt.?.kind) {
                    .direct => "direct",
                    .oequal, .equal => "equal",
                    else => "next",
                } else "");
                return 0;
            };
            return 1;
        },
        'M' => X.put(args[1], ca_first.?.d.match),
        'a' => {
            var s = ca_first;
            while (s) |x| : (s = x.snext) if (x.d.args != null or x.d.rest != null) return 0;
            return 1;
        },
        'W' => {
            var line = words();
            var opts = words();
            const nul = !starts(u8, args[3], "0");
            var s = ca_first;
            while (s) |x| : (s = x.snext) {
                line.pushSlice(x.args.items);
                for (x.d.opts.items, x.oargs) |o, l| if (l) |list| {
                    opts.push(cat(&.{ o.group orelse "", o.name }));
                    var t = u.Vec(u8).init(X.al());
                    for (list.items, 0..) |y, i| {
                        if (i > 0) t.push(if (nul) 0 else ':');
                        for (y) |ch| {
                            if (!nul and (ch == ':' or ch == '\\')) t.push('\\');
                            t.push(ch);
                        }
                    }
                    opts.push(t.items);
                };
            }
            X.putList(args[1], line.items);
            X.putList(args[2], opts.items);
        },
        'n' => X.put(args[1], fmt("{d}", .{ca_first.?.optbeg + @intFromBool(!Z.opt(.ksharrays))})),
        else => {},
    }
    return 0;
}

// ===================== compvalues =====================
const Value = struct { name: []const u8, descr: ?[]const u8, xor: ?Args, kind: enum { none, arg, opt }, arg: ?*Arg, active: bool = true };
const Values = struct { descr: []const u8, has_sep: bool, sep: ?u8, argsep: ?u8, vals: u.Vec(*Value), words: bool };
var cv_def: ?*Values = null;
var cv_arena: ?u.Arena = null;
var cv_key: Args = &.{};
var cv_parsed = false;
var cv_arg: ?*Arg = null;
var cv_vals: Words = undefined;

fn parseValues(a: Allocator, name: []const u8, args0: Args) ?*Values {
    var args = args0;
    var sep: ?u8 = null;
    var has_sep = false;
    var asep: ?u8 = '=';
    var with_words = false;
    while (args.len > 1 and args[0].len == 2 and args[0][0] == '-' and std.mem.indexOfScalar(u8, "sSw", args[0][1]) != null) {
        const first: ?u8 = if (args[1].len > 0) args[1][0] else null;
        switch (args[0][1]) {
            's' => {
                has_sep = true;
                sep = first;
            },
            'S' => asep = first,
            else => {
                with_words = true;
                args = args[1..];
                continue;
            },
        }
        args = args[2..];
    }
    if (args.len < 2) {
        _ = warn(name, "not enough arguments", .{});
        return null;
    }
    const d = a.create(Values) catch return null;
    d.* = .{ .descr = args[0], .has_sep = has_sep, .sep = sep, .argsep = asep, .vals = u.Vec(*Value).init(a), .words = with_words };
    for (args[1..]) |t| {
        var p = Parser{ .a = a, .s = t };
        var xor: ?Args = null;
        if (p.at(0) == '(') xor = p.exclusions(null) orelse {
            _ = warn(name, "invalid argument: {s}", .{t});
            return null;
        };
        const multi = p.at(0) == '*';
        if (multi) p.i += 1;
        const from = p.i;
        while (p.i < p.s.len and p.at(0) != ':' and p.at(0) != '[') p.i += if (p.at(0) == '\\' and p.at(1) != 0) 2 else 1;
        const n = unslash(a, p.s[from..p.i], null);
        if (has_sep and sep == null and n.len > 1) {
            _ = warn(name, "no multi-letter values with empty separator allowed", .{});
            return null;
        }
        var descr: ?[]const u8 = null;
        if (p.at(0) == '[') {
            p.i += 1;
            descr = p.until(']');
            if (p.i >= p.s.len) {
                _ = warn(name, "invalid value definition: {s}", .{t});
                return null;
            }
            p.i += 1;
        }
        if (p.i < p.s.len and p.at(0) != ':') {
            _ = warn(name, "invalid value definition: {s}", .{t});
            return null;
        }
        const v = a.create(Value) catch return null;
        v.* = .{ .name = n, .descr = descr, .xor = xor, .kind = .none, .arg = null };
        if (p.at(0) == ':') {
            if (has_sep and sep == null) {
                _ = warn(name, "no value with argument with empty separator allowed", .{});
                return null;
            }
            p.i += 1;
            v.kind = .arg;
            if (p.at(0) == ':') {
                p.i += 1;
                v.kind = .opt;
            }
            v.arg = p.arg(false, .normal, 0, 0, n, null);
        }
        if (!multi) v.xor = std.mem.concat(a, []const u8, &.{ xor orelse &.{}, &.{n} }) catch null;
        d.vals.push(v);
    }
    return d;
}
fn valueOf(d: *Values, name: []const u8) ?*Value {
    for (d.vals.items) |v| if (same(v.name, name)) return v;
    return null;
}
fn valueIn(d: *Values, s: []const u8) ?*Value {
    return valueOf(d, Z.unquoted(X.al(), s));
}
const Step = struct { v: ?*Value, arg: ?usize = null, next: ?usize = null };
/// The value at `from`: where its argument starts, and the next value.
fn nextValue(d: *Values, s: []const u8, from: usize) Step {
    const t = s[from..];
    if (t.len == 0) return .{ .v = null };
    if (d.has_sep and d.sep == null or d.argsep == null) {
        const stop = if (d.has_sep and d.sep != null) d.sep else d.argsep;
        var i: usize = 0;
        var r: ?*Value = null;
        while (true) {
            i += 1;
            r = valueIn(d, t[0..i]);
            if (r != null or i >= t.len or stop != null and t[i] == stop.?) break;
        }
        var out = Step{ .v = r };
        if (d.has_sep and d.sep != null) {
            if (std.mem.indexOfScalarPos(u8, t, i, d.sep.?)) |k| out.next = from + k + 1;
        } else out.next = from + i;
        if (d.argsep != null and i < t.len and t[i] == d.argsep.?) {
            out.arg = from + i + 1;
            out.next = null;
        } else if (r != null and r.?.kind != .none) out.arg = from + i;
        return out;
    }
    const as = std.mem.indexOfScalar(u8, t, d.argsep.?);
    if (!d.has_sep) {
        return .{ .v = valueIn(d, t[0 .. as orelse t.len]), .arg = if (as) |k| from + k + 1 else null };
    }
    var ns = std.mem.indexOfScalar(u8, t, d.sep.?);
    var end = ns;
    var out = Step{ .v = null };
    var skip = false;
    if (as != null and (ns == null or as.? <= ns.?)) {
        out.arg = from + as.? + 1;
        ns = std.mem.indexOfScalarPos(u8, t, as.? + 1, d.sep.?);
        skip = true;
        end = as;
    }
    out.v = valueIn(d, t[0 .. end orelse t.len]);
    if (skip and (out.v == null or out.v.?.kind == .none)) ns = as;
    if (ns != null and !(ns == as and out.v != null and out.v.?.kind != .none)) out.next = from + ns.? + 1;
    return out;
}
fn excludeValues(d: *Values, v: *Value) void {
    for (v.xor orelse return) |x| if (valueOf(d, x)) |y| {
        y.active = false;
    };
}
fn parseWord(d: *Values) void {
    for (d.vals.items) |v| v.active = true;
    cv_vals = words();
    cv_arg = null;
    if (d.words) for (X.wordList(), 0..) |w0, i| {
        if (i == 0 or i + 1 == X.current()) continue;
        const w = dup(w0);
        var at: ?usize = 0;
        while (at != null and at.? < w.len) {
            const s = nextValue(d, w, at.?);
            if (s.v) |v| {
                cv_vals.push(v.name);
                cv_vals.push(if (s.arg) |b| w[b..@max(b, if (s.next) |n| n - 1 else w.len)] else "");
                if (i + 1 < X.current()) excludeValues(d, v);
            }
            at = s.next;
        }
    };
    const pre = dup(X.get("PREFIX"));
    const suf = dup(X.get("SUFFIX"));
    var ign: usize = 0;
    var no_suffix = false;
    var val: ?*Value = null;
    var arg: ?usize = null;
    var at: ?usize = 0;
    while (at != null and at.? < pre.len) {
        const s = nextValue(d, pre, at.?);
        val = s.v;
        arg = s.arg;
        if (s.v) |v| {
            cv_vals.push(v.name);
            if (s.arg) |b| {
                if (s.next) |n| cv_vals.push(pre[b..@max(b, n - 1)]) else {
                    cv_vals.push(cat(&.{ pre[b..], suf }));
                    no_suffix = true;
                }
            } else cv_vals.push("");
            excludeValues(d, v);
            if (s.next) |n| ign = n else v.active = true;
        }
        at = s.next;
    }
    if (at == null and val != null and arg != null) cv_arg = val.?.arg;
    if (!no_suffix and d.has_sep) {
        X.ignorePrefix(ign);
        var cut: usize = 0;
        var more: []const u8 = "";
        if (d.sep == null and (val == null or val.?.kind == .none)) {
            cut = suf.len;
            more = suf;
        } else {
            const ns = if (d.sep) |c| std.mem.indexOfScalar(u8, suf, c) else null;
            const as = if (d.argsep) |c| std.mem.indexOfScalar(u8, suf, c) else null;
            if (as != null and (ns == null or as.? <= ns.?)) cut = suf.len - as.? else if (ns) |k| cut = suf.len - k;
            if (ns) |k| more = suf[k + 1 ..];
        }
        if (cut > 0) X.ignoreSuffix(cut);
        at = 0;
        while (at != null and at.? < more.len) {
            const s = nextValue(d, more, at.?);
            if (s.v) |v| {
                cv_vals.push(v.name);
                cv_vals.push(if (s.arg) |b| more[b..@max(b, if (s.next) |n| n - 1 else more.len)] else "");
                excludeValues(d, v);
            }
            at = s.next;
        }
    } else X.ignorePrefix(arg orelse ign);
}
pub fn compvalues(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    if (args[0].len != 2 or args[0][0] != '-') return warn(name, "invalid argument: {s}", .{args[0]});
    if (args[0][1] != 'i' and !cv_parsed) return warn(name, "no parsed state", .{});
    if (!counted(name, args, &.{ .{ 'i', 2, many }, .{ 'D', 2, 2 }, .{ 'C', 1, 1 }, .{ 'V', 3, 3 }, .{ 's', 1, 1 }, .{ 'S', 1, 1 }, .{ 'd', 1, 1 }, .{ 'L', 3, 4 }, .{ 'v', 1, 1 } })) return 1;
    if (args[0][1] == 'i') {
        if (cv_def == null or !equalArgs(cv_key, args[1..])) {
            if (cv_arena) |*x| x.deinit();
            cv_arena = u.Arena.init(u.alloc);
            const a = cv_arena.?.allocator();
            const key = a.alloc([]const u8, args.len - 1) catch return 1;
            for (args[1..], key) |x, *y| y.* = a.dupe(u8, x) catch return 1;
            cv_key = key;
            cv_def = parseValues(a, name, key);
        }
        cv_parsed = false;
        parseWord(cv_def orelse return 1);
        cv_parsed = true;
        return 0;
    }
    const d = cv_def.?;
    switch (args[0][1]) {
        'D' => {
            const x = cv_arg orelse return 1;
            X.put(args[1], x.descr);
            X.put(args[2], x.action);
        },
        'C' => X.put(args[1], (cv_arg orelse return 1).opt orelse ""),
        'V' => {
            var lists: [3]Words = .{ words(), words(), words() };
            for (d.vals.items) |v| if (v.active) lists[@intFromEnum(v.kind)].push(if (v.descr) |x| cat(&.{ v.name, ":", x }) else v.name);
            for (lists, args[1..4]) |l, n| X.putList(n, l.items);
        },
        's' => {
            if (!d.has_sep) return 1;
            X.put(args[1], if (d.sep) |c| fmt("{c}", .{c}) else "");
        },
        'S' => X.put(args[1], if (d.argsep) |c| fmt("{c}", .{c}) else ""),
        'd' => X.put(args[1], d.descr),
        'L' => {
            const v = valueOf(d, args[1]) orelse return 1;
            const x = v.arg orelse return 1;
            X.put(args[2], x.descr);
            X.put(args[3], x.action);
            if (args.len > 4) X.put(args[4], v.name);
        },
        'v' => X.putList(args[1], cv_vals.items),
        else => {},
    }
    return 0;
}

// ===================== compquote, compgroups =====================
pub fn compquote(_: Allocator, name: []const u8, args0: Args) u8 {
    if (!X.inFunction(name)) return 1;
    var args = args0;
    var prefix = false;
    while (args.len > 0 and starts(u8, args[0], "-")) : (args = args[1..]) {
        if (same(args[0], "-p")) prefix = true else if (!same(args[0], "--")) return warn(name, "bad option: {s}", .{args[0]});
    }
    const q = struct {
        fn f(s: []const u8, p: bool) []const u8 {
            if (p and s.len > 0 and s[0] == '=') return cat(&.{ "=", X.innerQuote(s[1..]) });
            return X.innerQuote(s);
        }
    }.f;
    for (args) |n| {
        const v = Z.fetch(X.al(), n);
        if (!v.set) {
            _ = warn(name, "unknown parameter: {s}", .{n});
            continue;
        }
        if (!v.arr) {
            X.put(n, q(v.s, prefix));
            continue;
        }
        const o = X.al().alloc([]const u8, v.list.len) catch return 1;
        for (v.list, o) |x, *y| y.* = q(x, prefix);
        X.putList(n, o);
    }
    return 0;
}
pub fn compgroups(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    for (args) |n| for ([_]u8{ X.G_NOSORT | X.G_UNIQCON, X.G_UNIQALL, X.G_NOSORT, 0 }) |f| X.beginGroup(n, f);
    return 0;
}

// ===================== tags =====================
const TagSet = struct { tags: Args, tag: ?[]const u8 = null, at: usize = 0 };
const Tags = struct { level: u32, all: Args, context: []const u8, first: bool = true, sets: u.Vec(*TagSet) };
var tags = u.Vec(Tags).init(u.alloc);
var last_level: u32 = 0;
fn tagsOf(level: u32) ?*Tags {
    for (tags.items) |*t| if (t.level == level) return t;
    return null;
}
/// The same up to the first colon?
fn holdsTag(list: Args, s: []const u8) bool {
    const n = std.mem.indexOfScalar(u8, s, ':') orelse s.len;
    for (list) |x| if (same(x[0 .. std.mem.indexOfScalar(u8, x, ':') orelse x.len], s[0..n])) return true;
    return false;
}
fn braces(a: Allocator, s: []const u8) Args {
    var o = Words.init(a);
    S.braceExpand(a, s, &o);
    return o.items;
}
fn dupAll(list: Args) Args {
    const o = X.al().alloc([]const u8, list.len) catch return &.{};
    for (list, o) |x, *y| y.* = dup(x);
    return o;
}
pub fn comptags(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    if (args.len == 0) return warn(name, "not enough arguments", .{});
    const o = args[0];
    if (o.len < 2 or o[0] != '-' or o.len > 2 and !same(o[2..], "-")) return warn(name, "invalid argument: {s}", .{o});
    const level = S.func_depth - @intFromBool(o.len > 2);
    if (o[1] != 'i' and tagsOf(level) == null) return warn(name, "no tags registered", .{});
    if (!counted(name, args, &.{ .{ 'i', 2, many }, .{ 'C', 1, 1 }, .{ 'T', 0, 0 }, .{ 'N', 0, 0 }, .{ 'R', 1, 1 }, .{ 'S', 1, 1 }, .{ 'A', 2, 3 } })) return 1;
    if (o[1] == 'i') {
        const t = Tags{ .level = level, .context = dup(args[1]), .all = dupAll(args[2..]), .sets = u.Vec(*TagSet).init(X.al()) };
        if (tagsOf(level)) |x| x.* = t else tags.push(t);
        last_level = level;
        return 0;
    }
    const t = tagsOf(level).?;
    switch (o[1]) {
        'C' => X.put(args[1], t.context),
        'T' => return @intFromBool(t.sets.items.len == 0),
        'N' => {
            if (t.first) t.first = false else if (t.sets.items.len > 0) t.sets.items = t.sets.items[1..];
            return @intFromBool(t.sets.items.len == 0);
        },
        else => {
            if (t.sets.items.len == 0) return 1;
            const s = t.sets.items[0];
            if (o[1] == 'R') return @intFromBool(!holdsTag(s.tags, args[1]));
            if (o[1] == 'S') {
                X.putList(args[1], s.tags);
                return 0;
            }
            if (s.tag == null or !same(s.tag.?, args[1])) {
                s.tag = dup(args[1]);
                s.at = 0;
            }
            while (s.at < s.tags.len) {
                const x = s.tags[s.at];
                s.at += 1;
                if (!starts(u8, x, args[1]) or x.len > args[1].len and x[args[1].len] != ':') continue;
                const from = if (x.len > args[1].len) args[1].len + 1 else 0;
                const v = x[from..];
                X.put(args[2], if (starts(u8, v, "-")) cat(&.{ args[1], v }) else v);
                if (args.len > 3) X.put(args[3], x[0 .. std.mem.indexOfScalarPos(u8, x, from, ':') orelse x.len]);
                return 0;
            }
            s.tag = null;
            return 1;
        },
    }
    return 0;
}
pub fn comptry(_: Allocator, name: []const u8, args0: Args) u8 {
    if (!X.inFunction(name)) return 1;
    const t = if (last_level > 0) tagsOf(last_level) else null;
    const x = t orelse return warn(name, "no tags registered", .{});
    const a = X.al();
    var args = args0;
    if (args.len == 0) return 0;
    const add = struct {
        fn f(to: *Tags, list: Args) void {
            const s = X.al().create(TagSet) catch return;
            s.* = .{ .tags = list };
            to.sets.push(s);
        }
    }.f;
    const tried = struct {
        fn f(to: *Tags, s: []const u8) bool {
            for (to.sets.items) |y| if (holds(y.tags, s)) return true;
            return false;
        }
    }.f;
    if (same(args[0], "-m")) {
        for (args[1..]) |line| {
            var list = words();
            var i: usize = 0;
            while (true) {
                while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\n')) i += 1;
                if (i >= line.len) break;
                var w = u.Vec(u8).init(a);
                var colon: ?usize = null;
                while (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != '\n') : (i += 1) {
                    if (colon == null and line[i] == ':') colon = w.items.len;
                    if (line[i] == '\\' and i + 1 < line.len) i += 1;
                    w.push(line[i]);
                }
                const q = w.items[0 .. colon orelse w.items.len];
                const rest = w.items[colon orelse w.items.len ..];
                if (std.mem.indexOfAny(u8, q, "*?[(<|{^#~") != null) {
                    for (braces(a, q)) |pat| {
                        var p = G.Pattern.init(a, pat);
                        for (x.all) |tag| if (!holdsTag(list.items, tag) and p.matches(tag)) list.push(cat(&.{ tag, rest }));
                    }
                } else if (holds(x.all, q) and !tried(x, q)) list.push(w.items);
            }
            if (list.items.len > 0) add(x, list.items);
        }
        return 0;
    }
    const each = same(args[0], "-s");
    if (each) args = args[1..];
    var list = words();
    for (args) |w| if (holdsTag(x.all, w) and !tried(x, w)) list.push(dup(w));
    if (list.items.len == 0) return 0;
    if (each) {
        for (list.items) |w| add(x, a.dupe([]const u8, &.{w}) catch return 1);
    } else add(x, list.items);
    return 0;
}

// ===================== compfiles =====================
fn patternQuote(s: []const u8) []const u8 {
    var o = u.Vec(u8).init(X.al());
    for (s) |ch| {
        if (std.mem.indexOfScalar(u8, "*?[]<>()|#^~\\", ch) != null) o.push('\\');
        o.push(ch);
    }
    return o.items;
}
fn onlyBool(list: Args, comptime yes: bool) bool {
    if (list.len != 1) return false;
    for (if (yes) [_][]const u8{ "true", "yes", "on", "1" } else [_][]const u8{ "false", "no", "off", "0" }) |x| if (same(x, list[0])) return true;
    return false;
}
fn exactFiles(names: Args, accept: Args, skipped: []const u8) ?Args {
    const pre = X.get("PREFIX");
    const suf = X.get("SUFFIX");
    if (pre.len + suf.len == 0 or accept.len == 0 or onlyBool(accept, false)) return null;
    const a = X.al();
    var pats: ?[]G.Pattern = null;
    if (!onlyBool(accept, true) and !holds(accept, "*")) {
        const p = a.alloc(G.Pattern, accept.len) catch return null;
        for (accept, p) |x, *y| y.* = G.Pattern.init(a, x);
        pats = p;
    }
    const end = cat(&.{ skipped, unslash(a, cat(&.{ pre, suf }), null) });
    var o = words();
    for (names) |n| {
        const f = cat(&.{ n, end });
        if (u.stat(f, true) == null) {
            if (u.stat(unslash(a, f, null), true) == null) continue;
        }
        if (pats) |l| {
            if (!for (l) |*p| {
                if (p.matches(f)) break true;
            } else false) continue;
        }
        o.push(f);
    }
    return if (o.items.len > 0) o.items else null;
}
fn setText(o: *u.Vec(u8), p: M.Pat) void {
    for (p.set) |r| {
        if (r.class != .none) {
            o.pushSlice("[:");
            o.pushSlice(switch (r.class) {
                .ident => "IDENT",
                .word => "WORD",
                .ifs => "IFS",
                .ifsspace => "IFSSPACE",
                else => @tagName(r.class),
            });
            o.pushSlice(":]");
            continue;
        }
        M.encode(o, r.lo);
        if (r.hi > r.lo) {
            o.push('-');
            M.encode(o, r.hi);
        }
    }
}
/// A pattern that lets every character of `add` be one that the matchers take for it, too.
fn matcherPattern(spec: []const u8, add0: []const u8) []const u8 {
    var add = add0;
    var err: []const u8 = "";
    const ms = M.parse(spec, &err) orelse return add;
    if (ms.len == 0) return add;
    const a = X.al();
    const per = a.alloc(?*M.Matcher, add.len + 1) catch return add;
    @memset(per, null);
    for (ms) |m| {
        if (add.len == 0) break;
        var stop: ?[]const M.Pat = null;
        const side = m.flags & (M.LEFT | M.RIGHT);
        if (side == 0) {
            if (m.line.len == 1 and m.wlen == 1) {
                var i: usize = 0;
                while (i < add.len) : (i += M.charAt(add[i..]).len) if (M.fit(m.line, add[i..])) {
                    if (per[i] != null) {
                        add = add[0..i];
                        break;
                    }
                    per[i] = m;
                };
            } else stop = m.line;
        } else if (m.flags & M.RIGHT != 0) {
            if (m.wlen < 0 and m.line.len == 0 and m.right.len == 1) {
                var i: usize = 0;
                while (i < add.len) : (i += M.charAt(add[i..]).len) if (M.fit(m.right, add[i..])) {
                    if (per[i] != null or i == 0 and add[0] == '.') {
                        add = add[0..i];
                        break;
                    }
                    per[i] = m;
                };
            } else stop = if (m.line.len > 0) m.line else m.right;
        } else {
            if (m.left.len == 0) return "";
            stop = m.left;
        }
        if (stop) |p| {
            var i: usize = 0;
            while (i < add.len) : (i += M.charAt(add[i..]).len) if (add.len - i >= p.len and M.fit(p, add[i..])) {
                add = add[0..i];
                break;
            };
        }
    }
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < add.len) {
        const ch = M.charAt(add[i..]);
        const t = add[i..][0..ch.len];
        const m = per[i] orelse {
            o.pushSlice(t);
            i += ch.len;
            continue;
        };
        i += ch.len;
        if (m.flags & M.RIGHT != 0) {
            o.push('*');
            o.pushSlice(t);
            continue;
        }
        const w = m.word[0];
        var class: M.Class = .none;
        if (m.line[0].kind == .equiv and w.kind == .equiv) {
            o.push('[');
            o.pushSlice(t);
            const k = M.match1(m.line[0], ch.v, &class);
            if (k != 0) if (M.equivalent(w, k, class, ch.v)) |x| M.encode(&o, x);
            o.push(']');
            continue;
        }
        switch (w.kind) {
            .any => o.push('?'),
            .not_class => {
                o.pushSlice("[^");
                setText(&o, w);
                o.push(']');
            },
            else => {
                const more = M.match1(w, ch.v, &class) == 0;
                o.push('[');
                if (more and t[0] == ']') o.pushSlice(t);
                if (w.kind == .char) M.encode(&o, w.ch) else setText(&o, w);
                if (more and t[0] != ']') o.pushSlice(t);
                o.push(']');
            },
        }
    }
    return o.items;
}
/// What is typed already goes into the patterns, so that fewer names are read.
fn narrow(pats: [][]const u8, spec: []const u8) void {
    const pre = X.get("PREFIX");
    if (pre.len == 0) return;
    const a = X.al();
    if (X.state("pattern_match").len > 0 and X.wild(cat(&.{ pre, X.get("SUFFIX") }))) return;
    const special = "*?<>()[]|#^~=";
    var o = u.Vec(u8).init(a);
    for (pre, 0..) |ch, i| {
        const sp = std.mem.indexOfScalar(u8, special, ch) != null;
        if (ch == '\\' and i + 1 < pre.len and std.mem.indexOfScalar(u8, special, pre[i + 1]) == null) continue;
        if (sp and (i == 0 or pre[i - 1] != '\\')) o.push('\\');
        o.push(ch);
    }
    var add: []const u8 = o.items;
    const cut = struct {
        fn f(s: []const u8, ch: u8) []const u8 {
            return s[0 .. std.mem.indexOfScalar(u8, s, ch) orelse s.len];
        }
    }.f;
    for (pats) |p| {
        if (add.len == 0) break;
        var q = p;
        // without glob qualifiers
        if (q.len > 1 and q[q.len - 1] == ')') {
            var k = q.len - 2;
            while (k > 0 and std.mem.indexOfScalar(u8, ")|~(", q[k]) == null) k -= 1;
            if (k > 0 and q[k] == '(') q = q[0..k];
        }
        var i: usize = 0;
        while (i < q.len and add.len > 0) : (i += 1) switch (q[i]) {
            '\\' => if (i + 1 < q.len) {
                i += 1;
                add = cut(add, q[i]);
            },
            '<' => {
                var k: usize = 0;
                while (k < add.len and !std.ascii.isDigit(add[k])) k += 1;
                add = add[0..k];
            },
            '[' => {
                i += 1;
                if (i < q.len and (q[i] == '!' or q[i] == '^')) i += 1;
                while (i < q.len) : (i += 1) {
                    if (i + 2 < q.len and q[i + 1] == '-') {
                        for (add, 0..) |ch, k| if (ch >= q[i] and ch <= q[i + 2]) {
                            add = add[0..k];
                            break;
                        };
                    } else add = cut(add, q[i]);
                }
            },
            '?', '*', '(', ')', '|', '~', '#' => {},
            else => add = cut(add, q[i]),
        };
    }
    if (add.len > 0 and add[add.len - 1] == '\\' and (add.len == 1 or add[add.len - 2] != '\\')) add = add[0 .. add.len - 1];
    if (add.len == 0) return;
    if (spec.len > 0) add = matcherPattern(spec, add);
    for (pats) |*p| if (starts(u8, p.*, "*")) {
        p.* = cat(&.{ add, p.* });
    };
}
fn moreDirs(o: *Words, names: Args, skipped: []const u8, sdirs: []const u8, fake: Args) void {
    const a = X.al();
    var add: u8 = 0;
    if (Z.opt(.globdots) or starts(u8, X.get("PREFIX"), ".")) {
        if (onlyBool(&.{sdirs}, true)) add = 2 else if (same(sdirs, "..")) add = 1;
    }
    if (add > 0) for (names) |n| {
        o.push(cat(&.{ n, skipped, ".." }));
        if (add == 2) o.push(cat(&.{ n, skipped, "." }));
    };
    for (fake) |f0| {
        var p = Parser{ .a = a, .s = f0 };
        const dir = unslash(a, p.until(':'), ':');
        if (p.i + 1 >= f0.len) continue;
        var pat = G.Pattern.init(a, dir);
        for (names) |n| {
            const hit = pat.matches(n) or blk: {
                const x = u.stat(dir, true) orelse break :blk false;
                const y = u.stat(if (n.len > 0) n else ".", true) orelse break :blk false;
                break :blk x.dev == y.dev and x.ino == y.ino;
            };
            if (!hit) continue;
            var i = p.i + 1;
            while (true) {
                while (i < f0.len and (f0[i] == ' ' or f0[i] == '\t')) i += 1;
                if (i >= f0.len) break;
                const from = i;
                while (i < f0.len and f0[i] != ' ' and f0[i] != '\t') i += if (f0[i] == '\\' and i + 1 < f0.len) 2 else 1;
                o.push(cat(&.{ n, skipped, unslash(a, f0[from..@min(i, f0.len)], null) }));
            }
        }
    }
}
pub fn compfiles(_: Allocator, name: []const u8, args: Args) u8 {
    if (!X.inFunction(name)) return 1;
    if (args.len == 0 or args[0].len < 2 or args[0][0] != '-') return warn(name, "missing option: {s}", .{if (args.len > 0) args[0] else ""});
    const a = X.al();
    const kind = args[0][1];
    switch (kind) {
        'p', 'P' => {
            if (args[0].len > 2 and !same(args[0][2..], "-")) return warn(name, "invalid option: {s}", .{args[0]});
            if (args.len < 7 or kind == 'p' and args.len < 8) return warn(name, "too few arguments", .{});
            const given = X.dataList(args[1], false) orelse {
                _ = warn(name, "unknown parameter: {s}", .{args[1]});
                return 0;
            };
            const names = a.alloc([]const u8, given.len) catch return 1;
            for (given, names) |x, *y| y.* = patternQuote(x);
            const skipped = args[3];
            const fake = X.dataList(args[6], false) orelse &.{};
            var o = words();
            if (exactFiles(names, X.dataList(args[2], false) orelse &.{}, skipped)) |l| o.pushSlice(l) else {
                const pats = a.dupe([]const u8, if (kind == 'P') &.{"*(-/)"} else args[7..]) catch return 1;
                if (args[0].len == 2) narrow(pats, args[4]);
                const dot = !Z.opt(.globdots) and starts(u8, X.get("PREFIX"), ".");
                for (names) |n| for (pats) |p| {
                    o.push(cat(&.{ n, skipped, p }));
                    if (dot and !starts(u8, p, ".")) o.push(cat(&.{ n, skipped, ".", p }));
                };
            }
            moreDirs(&o, names, skipped, args[5], fake);
            X.putList(args[1], o.items);
            return 0;
        },
        'i' => {
            if (args.len != 5) return warn(name, "too {s} arguments", .{if (args.len < 5) "few" else "many"});
            var o = words();
            o.pushSlice(X.dataList(args[2], false) orelse &.{});
            const names = X.dataList(args[1], false) orelse {
                _ = warn(name, "unknown parameter: {s}", .{args[1]});
                return 0;
            };
            const parent = std.mem.indexOf(u8, args[3], "parent") != null;
            const here = if (std.mem.indexOf(u8, args[3], "pwd") != null) u.stat(".", false) else null;
            if (!parent and here == null) return 0;
            for (names) |n| {
                const st = u.stat(n, false) orelse continue;
                if (st.mode & linux.S.IFMT != linux.S.IFDIR) continue;
                if (here) |h| if (h.dev == st.dev and h.ino == st.ino) {
                    o.push(X.backQuote(n));
                    continue;
                };
                if (!parent or !starts(u8, n, args[4])) continue;
                var c = n;
                while (std.mem.lastIndexOfScalar(u8, c, '/')) |k| {
                    if (k <= args[4].len) break;
                    c = c[0..k];
                    const x = u.stat(c, true) orelse continue;
                    if (x.dev == st.dev and x.ino == st.ino) {
                        o.push(X.backQuote(n));
                        break;
                    }
                }
            }
            X.putList(args[2], o.items);
            return 0;
        },
        'r' => {
            if (args.len != 3) return warn(name, "too {s} arguments", .{if (args.len < 3) "few" else "many"});
            const names = X.dataList(args[1], false) orelse {
                _ = warn(name, "unknown parameter: {s}", .{args[1]});
                return 0;
            };
            if (std.mem.indexOfScalar(u8, args[2], '/')) |k| {
                const pre = args[2][0 .. k + 1];
                var o = words();
                for (names) |n| if (starts(u8, n, pre)) o.push(n);
                if (o.items.len > 0) {
                    X.putList(args[1], o.items);
                    return 0;
                }
                if (names.len == 0) return 0;
                const p = cat(&.{ names[0][0 .. std.mem.indexOfScalar(u8, names[0], '/') orelse names[0].len], "/" });
                for (names[1..]) |n| if (!starts(u8, n, p)) return 1;
                return 0;
            }
            for (names) |n| if (!same(n, names[0])) return 1;
            return 0;
        },
        else => return warn(name, "invalid option: {s}", .{args[0]}),
    }
}
