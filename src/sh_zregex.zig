//! zregexparse of zsh/zutil: regular expressions over the words of a line, with actions.
//! A port of the one in zsh 5.9 (Src/Modules/zutil.c, (c) 1999 Sven Wischnowsky, zsh licence).
const std = @import("std");
const u = @import("util.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const G = @import("sh_glob.zig");
const C = @import("sh_zcmd.zig");

const Args = []const []const u8;
const Texts = u.Vec([]const u8);
const State = struct {
    cutoff: u8,
    pattern: ?[]const u8 = null,
    guard: ?[]const u8 = null,
    action: ?[]const u8 = null,
    branches: Branches,
};
const Branch = struct { state: *State, actions: Texts };
const Branches = u.Vec(*Branch);
const Result = struct { nullacts: ?Texts, in: Branches, out: Branches };
const Error = error{ Invalid, OutOfMemory };

var a: std.mem.Allocator = undefined;
var words: Args = &.{};

fn same(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
fn next() ?[]const u8 {
    return if (words.len > 0) words[0] else null;
}
fn take() void {
    words = words[1..];
}
fn branch(st: *State) Error!*Branch {
    const b = try a.create(Branch);
    b.* = .{ .state = st, .actions = Texts.init(a) };
    return b;
}
fn connect(out: Branches, in: Branches) Error!void {
    for (out.items) |o| for (in.items) |i| {
        const b = try branch(i.state);
        b.actions.pushSlice(o.actions.items);
        b.actions.pushSlice(i.actions.items);
        o.state.branches.push(b);
    };
}

/// /pattern/ with what belongs to it, or a group. Null: neither.
fn element() Error!?Result {
    const s = next() orelse return null;
    if (same(s, "(")) {
        take();
        const r = try either() orelse return error.Invalid;
        if (next() == null or !same(next().?, ")")) return error.Invalid;
        take();
        return r;
    }
    if (s.len < 2 or s[0] != '/') return null;
    const end = s[s.len - 1];
    if (end != '/' and !(s.len >= 3 and s[s.len - 2] == '/' and (end == '+' or end == '-'))) return null;
    const pattern = s[1 .. s.len - @as(usize, if (end == '/') 1 else 2)];
    take();
    const st = try a.create(State);
    st.* = .{ .cutoff = end, .branches = Branches.init(a) };
    var ahead: ?[]const u8 = null;
    if (next()) |x| if (x.len >= 2 and x[0] == '%' and x[x.len - 1] == '%') {
        ahead = x[1 .. x.len - 1];
        take();
    };
    if (!same(pattern, "[]")) st.pattern = try std.mem.concat(a, u8, &.{ "(#b)((#B)", pattern, ")", if (ahead != null) "(#B)" else "", ahead orelse "", "*" });
    if (next()) |x| if (x.len > 0 and x[0] == '-') {
        st.guard = x[1..];
        take();
    };
    if (next()) |x| if (x.len > 0 and x[0] == ':') {
        st.action = x[1..];
        take();
    };
    var r = Result{ .nullacts = null, .in = Branches.init(a), .out = Branches.init(a) };
    r.in.push(try branch(st));
    r.out.push(try branch(st));
    return r;
}
fn closure() Error!?Result {
    var r = try element() orelse return null;
    var many = false;
    while (next()) |x| {
        if (!same(x, "#")) break;
        take();
        many = true;
    }
    if (many) {
        try connect(r.out, r.in);
        r.nullacts = Texts.init(a);
    }
    return r;
}
fn sequence() Error!Result {
    var r = Result{ .nullacts = Texts.init(a), .in = Branches.init(a), .out = Branches.init(a) };
    while (next()) |s| {
        if (s.len >= 2 and s[0] == '{' and s[s.len - 1] == '}') {
            take();
            const action = s[1 .. s.len - 1];
            if (r.nullacts) |*n| n.push(action);
            for (r.out.items) |b| b.actions.push(action);
            continue;
        }
        const sub = try closure() orelse break;
        try connect(r.out, sub.in);
        if (r.nullacts) |n| {
            for (sub.in.items) |b| {
                var t = Texts.init(a);
                t.pushSlice(n.items);
                t.pushSlice(b.actions.items);
                b.actions = t;
            }
            r.in.pushSlice(sub.in.items);
        }
        if (sub.nullacts) |n| {
            for (r.out.items) |b| b.actions.pushSlice(n.items);
            r.out.pushSlice(sub.out.items);
        } else r.out = sub.out;
        if (r.nullacts != null and sub.nullacts != null) r.nullacts.?.pushSlice(sub.nullacts.?.items) else r.nullacts = null;
    }
    return r;
}
fn either() Error!?Result {
    var r = try sequence();
    while (next()) |x| {
        if (!same(x, "|")) break;
        take();
        const sub = try sequence();
        if (r.nullacts == null) r.nullacts = sub.nullacts;
        r.in.pushSlice(sub.in.items);
        r.out.pushSlice(sub.out.items);
    }
    return r;
}

const groups = [_][]const u8{ "match", "mbegin", "mend" };
fn saved() [3]Args {
    var o: [3]Args = undefined;
    for (groups, &o) |n, *x| {
        var t = Texts.init(a);
        for (Z.fetch(a, n).list) |s| t.push(a.dupe(u8, s) catch "");
        x.* = t.items;
    }
    return o;
}
fn restore(x: [3]Args) void {
    for (groups, x) |n, l| _ = Z.setList(a, n, l);
}
fn runAll(list: Args) void {
    for (list) |x| _ = S.evalString(x);
}
fn setNumber(name: []const u8, n: usize) void {
    _ = S.setVar(name, S.fmtU(a, n));
}

fn match(r: Result, subject: []const u8, var1: []const u8, var2: []const u8, comp: bool) u8 {
    var left = subject;
    var at: usize = 0;
    setNumber(var1, 0);
    setNumber(var2, 0);
    if (!comp and left.len == 0) if (r.nullacts) |n| {
        runAll(n.items);
        return 0;
    };
    var last: ?*State = null;
    var nexts = r.in;
    var tried = u.Vec(Branches).init(a);
    tried.push(nexts);
    walk: while (true) {
        const before = saved();
        for (nexts.items) |b| {
            const st = b.state;
            var p = G.Pattern.init(a, st.pattern orelse continue);
            if (!p.matches(left)) continue;
            p.report(a, left, 0, left.len);
            if (st.guard) |g| if (S.evalString(g) != 0) continue;
            const ends = Z.fetch(a, "mend").list;
            const chars: usize = @intCast(@max(0, S.parseInt(if (ends.len > 0) ends[0] else "0") orelse 0));
            const got = Z.fetch(a, "match").list;
            const len = if (got.len > 0) got[0].len else 0;
            left = left[@min(len, left.len)..];
            const after = saved();
            restore(before);
            runAll(b.actions.items);
            restore(after);
            at += chars;
            setNumber(var2, at);
            last = st;
            nexts = st.branches;
            if (st.cutoff == '-' or st.cutoff == '/' and len > 0) {
                tried = u.Vec(Branches).init(a);
                setNumber(var1, at);
            }
            tried.push(nexts);
            continue :walk;
        }
        break;
    }
    if (!comp and left.len == 0) for (r.out.items) |b| if (b.state == last) {
        runAll(b.actions.items);
        return 0;
    };
    var any = false;
    for (tried.items) |l| {
        any = l.items.len > 0;
        for (l.items) |b| if (b.state.action) |x| {
            _ = S.evalString(x);
        };
    }
    return if (any) 1 else 2;
}

pub fn zregexparse(al: std.mem.Allocator, name: []const u8, args0: Args) u8 {
    var args = args0;
    const comp = args.len > 0 and same(args[0], "-c");
    if (comp) args = args[1..];
    if (args.len < 3) return C.warn(name, "not enough arguments", .{});
    const outer = .{ a, words, Z.opt(.extendedglob) };
    defer {
        a = outer[0];
        words = outer[1];
        Z.setOpt(.extendedglob, outer[2]);
    }
    a = al;
    words = args[3..];
    Z.setOpt(.extendedglob, true);
    const r = either() catch null;
    if (r == null or words.len > 0) {
        if (words.len > 0) return @max(3, C.warn(name, "invalid regex : {s}", .{words[0]}));
        return @max(3, C.warn(name, "not enough regex arguments", .{}));
    }
    return match(r.?, args[2], args[0], args[1], comp);
}
