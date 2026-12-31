// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
//
// The rules are those of compresult.c and complist.c of zsh 5.9: Copyright (c) 1999 Sven Wischnowsky, all rights
// reserved; used under the licence of zsh, see packaging/zsh/LICENCE.

// sh_zlist.zig - the list of matches of zsh: its columns, its colours ($ZLS_COLORS), and where the
// cursor goes when one is chosen from it.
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
const Allocator = std.mem.Allocator;
const same = u.same;
const starts = std.mem.startsWith;

pub const Cell = struct { from: usize, to: usize, num: usize, group: usize };
pub const Row = struct { text: []const u8 = "", cells: []const Cell = &.{} };
pub const List = struct { rows: []Row = &.{}, count: usize = 0, cols: usize = 80 };
pub const Spot = struct { row: usize, col: usize };
pub const Move = enum { up, down, left, right, page_up, page_down, top, bottom, first, last, next_group, prev_group };

// ===================== colours =====================
const names = [_][]const u8{ "no", "fi", "di", "ln", "pi", "so", "bd", "cd", "or", "mi", "su", "sg", "tw", "ow", "st", "ex", "lc", "rc", "ec", "tc", "sp", "ma", "hi", "du", "sa" };
const Col = enum(u8) { no, fi, di, ln, pi, so, bd, cd, or_, mi, su, sg, tw, ow, st, ex, lc, rc, ec, tc, sp, ma, hi, du, sa };
const defaults = [_]?[]const u8{ "0", "0", "1;31", "1;36", "33", "1;35", "1;33", "1;33", null, null, "37;41", "30;43", "30;42", "34;42", "37;44", "1;32", "\x1b[", "m", null, "0", "0", "7", null, null, "0" };
const Named = struct { group: ?G.Pattern, code: []const u8 };
const Ext = struct { group: ?G.Pattern, end: []const u8, code: []const u8 };
const Pat = struct { group: ?G.Pattern, pat: G.Pattern, codes: []const []const u8 };
const Colours = struct {
    a: Allocator,
    set: bool = false,
    named: [names.len]u.Vec(Named),
    exts: u.Vec(Ext),
    pats: u.Vec(Pat),
    follow: bool = false,

    fn load(a: Allocator) Colours {
        var c = Colours{ .a = a, .named = undefined, .exts = u.Vec(Ext).init(a), .pats = u.Vec(Pat).init(a) };
        for (&c.named) |*n| n.* = u.Vec(Named).init(a);
        const s = if (C.loaded("zsh/complist")) S.lookup(a, "ZLS_COLORS") orelse S.lookup(a, "ZLS_COLOURS") else null;
        if (s == null) return c;
        c.set = true;
        const ext = Z.on[@intFromEnum(Z.Opt.extendedglob)];
        Z.on[@intFromEnum(Z.Opt.extendedglob)] = true;
        defer Z.on[@intFromEnum(Z.Opt.extendedglob)] = ext;
        const t = s.?;
        var i: usize = 0;
        while (i < t.len) {
            if (t[i] == ':') i += 1 else i = c.one(t, i);
        }
        for (defaults, 0..) |d, k| if (c.named[k].items.len == 0) if (d) |x| c.named[k].push(.{ .group = null, .code = x });
        if (c.named[@intFromEnum(Col.or_)].items.len == 0) c.named[@intFromEnum(Col.or_)] = c.named[@intFromEnum(Col.ln)];
        return c;
    }
    fn value(c: *Colours, t: []const u8, i: *usize, multi: bool) []const u8 {
        var o = u.Vec(u8).init(c.a);
        while (i.* < t.len and t[i.*] != ':' and !(multi and t[i.*] == '=')) : (i.* += 1) {
            const ch = t[i.*];
            if (ch == '\\' and i.* + 1 < t.len) {
                i.* += 1;
                switch (t[i.*]) {
                    'a' => o.push(7),
                    'n' => o.push('\n'),
                    'b' => o.push(8),
                    't' => o.push('\t'),
                    'v' => o.push(11),
                    'f' => o.push(12),
                    'r' => o.push('\r'),
                    'e' => o.push(27),
                    '_' => o.push(' '),
                    '?' => o.push(127),
                    '0'...'7' => {
                        var n: u32 = 0;
                        var k: usize = 0;
                        while (k < 3 and i.* + k < t.len and t[i.* + k] >= '0' and t[i.* + k] <= '7') : (k += 1) n = n * 8 + t[i.* + k] - '0';
                        o.push(@truncate(n));
                        i.* += k - 1;
                    },
                    else => o.push(t[i.*]),
                }
            } else if (ch == '^' and i.* + 1 < t.len) {
                i.* += 1;
                o.push(if (t[i.*] == '?') 127 else t[i.*] & 0x1f);
            } else o.push(ch);
        }
        return o.items;
    }
    fn one(c: *Colours, t: []const u8, at: usize) usize {
        var i = at;
        var group: ?G.Pattern = null;
        if (t[i] == '(') {
            var depth: usize = 0;
            var k = i;
            while (k < t.len) : (k += 1) {
                if (t[k] == '\\') k += 1 else if (t[k] == '(') depth += 1 else if (t[k] == ')') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (k < t.len) {
                group = G.Pattern.init(c.a, t[i .. k + 1]);
                i = k + 1;
            }
        }
        if (i >= t.len) return t.len;
        if (t[i] == '=') {
            const from = i + 1;
            i = from;
            var depth: i32 = 0;
            while (i < t.len and (depth > 0 or t[i] != '=')) : (i += 1) {
                if (t[i] == '\\') i += 1 else if (t[i] == '(') depth += 1 else if (t[i] == ')') depth -= 1;
            }
            if (i >= t.len) return t.len;
            const pat = t[from..i];
            var codes = u.Vec([]const u8).init(c.a);
            while (i < t.len and t[i] == '=') {
                i += 1;
                codes.push(c.value(t, &i, true));
            }
            c.pats.push(.{ .group = group, .pat = G.Pattern.init(c.a, pat), .codes = codes.items });
            return i;
        }
        const eq = std.mem.indexOfScalarPos(u8, t, i, '=') orelse return t.len;
        const key = t[i..eq];
        i = eq + 1;
        if (key.len > 0 and key[0] == '*') {
            c.exts.push(.{ .group = group, .end = key[1..], .code = c.value(t, &i, false) });
            return i;
        }
        for (names, 0..) |n, k| if (same(n, key)) {
            if (k == @intFromEnum(Col.ln) and starts(u8, t[i..], "target") and (i + 6 == t.len or t[i + 6] == ':')) {
                c.follow = true;
                return i + 6;
            }
            c.named[k].push(.{ .group = if (k == @intFromEnum(Col.ec) or k == @intFromEnum(Col.lc) or k == @intFromEnum(Col.rc)) null else group, .code = c.value(t, &i, false) });
            return i;
        };
        _ = c.value(t, &i, false);
        return i;
    }
    fn wrap(c: *Colours, code: []const u8) []const u8 {
        const lc = c.named[@intFromEnum(Col.lc)].items;
        const rc = c.named[@intFromEnum(Col.rc)].items;
        return std.mem.concat(c.a, u8, &.{ if (lc.len > 0) lc[0].code else "", code, if (rc.len > 0) rc[0].code else "" }) catch "";
    }
    fn get(c: *Colours, group: []const u8, k: Col) ?[]const u8 {
        if (!c.set) return null;
        for (c.named[@intFromEnum(k)].items) |*n| {
            if (n.group) |*p| if (!p.matches(group)) continue;
            return n.code;
        }
        return null;
    }
    /// The start of a colour; empty if there are none.
    fn on(c: *Colours, group: []const u8, k: Col) []const u8 {
        if (!c.set) return if (k == .ma) "\x1b[7m" else "";
        return c.wrap(c.get(group, k) orelse "0");
    }
    fn off(c: *Colours) []const u8 {
        if (!c.set) return "\x1b[27m";
        if (c.named[@intFromEnum(Col.ec)].items.len > 0) return c.named[@intFromEnum(Col.ec)].items[0].code;
        return c.on("", .no);
    }
    fn plain(c: *Colours, code: []const u8) bool {
        _ = c;
        return code.len == 0 or same(code, "\x1b[0m");
    }
    /// The colour of a match by its text; with several, `text` gets them inside.
    fn byText(c: *Colours, group: []const u8, name: []const u8, full: []const u8) ?struct { code: []const u8, text: []const u8 } {
        for (c.pats.items) |*p| {
            if (p.group) |*g| if (!g.matches(group)) continue;
            if (!p.pat.matches(name)) continue;
            if (p.codes.len == 1) return .{ .code = c.wrap(p.codes[0]), .text = full };
            return .{ .code = c.wrap(p.codes[0]), .text = c.inside(p, full) };
        }
        return null;
    }
    fn inside(c: *Colours, p: *Pat, full: []const u8) []const u8 {
        // the colour of each byte: that of the innermost pair of parentheses around it
        const of = c.a.alloc(u8, full.len) catch return full;
        @memset(of, 0);
        const n = @min(p.pat.caps, p.codes.len - 1);
        if (p.pat.plain == null) for (1..n + 1) |k| {
            const x = p.pat.m.caps[k] orelse continue;
            if (x[0] <= full.len and x[1] <= full.len and x[0] < x[1]) @memset(of[x[0]..x[1]], @intCast(k));
        };
        var o = u.Vec(u8).init(c.a);
        var now: u8 = 0;
        for (full, of) |ch, k| {
            if (k != now) {
                o.pushSlice(c.off());
                o.pushSlice(c.wrap(p.codes[k]));
                now = k;
            }
            o.push(ch);
        }
        return o.items;
    }
    fn file(c: *Colours, group: []const u8, m: *const X.Match) []const u8 {
        const mode = if (c.follow) m.fmode else m.mode;
        const I = linux.S;
        const kind = mode & I.IFMT;
        const col: ?Col = if (m.mode != 0 and m.fmode == 0) .or_ else if (kind == I.IFDIR) (if (mode & 0o002 != 0) (if (mode & 0o1000 != 0) Col.tw else .ow) else if (mode & 0o1000 != 0) .st else .di) else if (kind == I.IFLNK) .ln else if (kind == I.IFIFO) .pi else if (kind == I.IFSOCK) .so else if (kind == I.IFBLK) .bd else if (kind == I.IFCHR) .cd else if (mode & 0o4000 != 0) .su else if (mode & 0o2000 != 0) .sg else if (kind == I.IFREG and mode & 0o111 != 0) .ex else null;
        if (col) |k| return c.on(group, k);
        for (c.exts.items) |*e| if (std.mem.endsWith(u8, m.str, e.end)) {
            if (e.group) |*p| if (!p.matches(group)) continue;
            return c.wrap(e.code);
        };
        return c.on(group, .fi);
    }
};

// ===================== text =====================
const Out = struct {
    a: Allocator,
    cols: usize,
    rows: u.Vec(Row),
    text: u.Vec(u8),
    cells: u.Vec(Cell),
    col: usize = 0,

    fn next(o: *Out) void {
        if (o.col < o.cols) o.text.pushSlice("\x1b[K");
        o.rows.push(.{ .text = o.text.items, .cells = o.cells.items });
        o.text = u.Vec(u8).init(o.a);
        o.cells = u.Vec(Cell).init(o.a);
        o.col = 0;
    }
    fn code(o: *Out, s: []const u8) void {
        o.text.pushSlice(s);
    }
    fn char(o: *Out, s: []const u8, width: usize) void {
        if (o.col + width > o.cols) o.next();
        o.text.pushSlice(s);
        o.col += width;
    }
    fn spaces(o: *Out, n: usize) void {
        for (0..n) |_| o.char(" ", 1);
    }
    /// Text that may have escape sequences for colours in it.
    fn nice(o: *Out, s: []const u8) void {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == 27 and i + 1 < s.len and s[i + 1] == '[') {
                var e = i + 2;
                while (e < s.len and !(s[e] >= 0x40 and s[e] < 0x7f)) e += 1;
                e = @min(e + 1, s.len);
                o.code(s[i..e]);
                i = e;
                continue;
            }
            if (s[i] < 32 or s[i] == 127) {
                for (visible(o.a, s[i..][0..1])) |ch| o.char(&.{ch}, 1);
                i += 1;
                continue;
            }
            const ch = term.char(s[i..]);
            o.char(s[i..][0..ch.len], ch.width);
            i += ch.len;
        }
    }
    /// A line with % escapes, for descriptions and prompts.
    fn format(o: *Out, s: []const u8, n: usize, esc: bool, info: ?Info) void {
        var bold = false;
        var out = false;
        var under = false;
        var i: usize = 0;
        while (i < s.len) {
            if (esc and s[i] == '%' and i + 1 < s.len) {
                i += 1;
                var arg: usize = 0;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) arg = arg *| 10 +| (s[i] - '0');
                if (i >= s.len) break;
                const ch = s[i];
                i += 1;
                switch (ch) {
                    '%' => o.char("%", 1),
                    'n' => if (info == null) o.nice(S.fmtU(o.a, n)),
                    'B' => {
                        bold = true;
                        o.code("\x1b[1m");
                    },
                    'S' => {
                        out = true;
                        o.code("\x1b[7m");
                    },
                    'U' => {
                        under = true;
                        o.code("\x1b[4m");
                    },
                    'b', 's', 'u' => {
                        if (ch == 'b') bold = false else if (ch == 's') out = false else under = false;
                        o.code(if (ch == 'b') "\x1b[22m" else if (ch == 's') "\x1b[27m" else "\x1b[24m");
                    },
                    'F', 'K' => {
                        var e = i;
                        if (i < s.len and s[i] == '{') e = @min(s.len, (std.mem.indexOfScalarPos(u8, s, i, '}') orelse s.len - 1) + 1);
                        const spec = if (e > i) u.allocPrint(o.a, "%{c}{s}", .{ ch, s[i..e] }) catch "" else u.allocPrint(o.a, "%{d}{c}", .{ arg, ch }) catch "";
                        o.code(C.promptPlain(o.a, spec));
                        i = e;
                    },
                    'f' => o.code("\x1b[39m"),
                    'k' => o.code("\x1b[49m"),
                    '{' => {
                        const e = std.mem.indexOfPos(u8, s, i, "%}") orelse s.len;
                        o.code(s[i..e]);
                        o.col += arg;
                        i = @min(s.len, e + 2);
                    },
                    'm', 'M', 'l', 'L', 'p', 'P' => if (info) |x| {
                        const wide = std.ascii.isUpper(ch);
                        const t = switch (std.ascii.toLower(ch)) {
                            'm' => u.allocPrint(o.a, "{d}/{d}", .{ x.num, x.count }) catch "",
                            'l' => u.allocPrint(o.a, "{d}/{d}", .{ x.line, x.lines }) catch "",
                            else => if (x.line >= x.lines) "Bottom" else if (x.top) "Top" else u.allocPrint(o.a, "{d}%", .{x.line * 100 / @max(x.lines, 1)}) catch "",
                        };
                        o.nice(t);
                        if (wide) o.spaces((if (ch == 'P') @as(usize, 6) else 9) -| t.len);
                    },
                    else => {},
                }
                continue;
            }
            if (s[i] == '\n') {
                o.next();
                i += 1;
                continue;
            }
            if (s[i] == '\t') {
                o.char(" ", 1);
                i += 1;
                continue;
            }
            const ch = term.char(s[i..]);
            o.char(s[i..][0..ch.len], ch.width);
            i += ch.len;
        }
        if (bold or out or under or std.mem.indexOf(u8, s, "%F") != null or std.mem.indexOf(u8, s, "%K") != null) o.code("\x1b[0m");
    }
};
const Info = struct { num: usize, count: usize, line: usize, lines: usize, top: bool };
fn visible(a: Allocator, s: []const u8) []const u8 {
    return C.visible(a, s);
}
fn niceWidth(s: []const u8) usize {
    var n: usize = 0;
    for (s) |ch| if (ch < 32 or ch == 127) {
        n += 2;
    };
    return if (n == 0) term.width(s) else blk: {
        var w = n;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] < 32 or s[i] == 127) {
                i += 1;
                continue;
            }
            const ch = term.char(s[i..]);
            w += ch.width;
            i += ch.len;
        }
        break :blk w;
    };
}

// ===================== the layout =====================
const Plan = struct { g: *X.Group, items: []*X.Match, lines: []*X.Match, widths: []usize, w: []usize, cols: usize = 0, width: usize = 0, lins: usize = 0, packed_: bool = true, by_rows: bool = true, short: usize = 0, files: bool = false, total: usize = 0, multi: ?[]usize = null };
fn shown(m: *const X.Match, all: bool) bool {
    if (m.flags & X.F_HIDE != 0) return false;
    if (m.flags & (X.F_NOLIST | X.F_MULT) == 0) return true;
    return all and m.str.len > 0;
}
fn allText(a: Allocator, groups: []const *X.Group, cols: usize) []const u8 {
    var o = u.Vec(u8).init(a);
    for (groups) |g| for (g.list) |m| {
        if (m.flags & (X.F_ALL | X.F_HIDE) != 0 or m.str.len == 0) continue;
        if (o.items.len > 0) o.push(' ');
        o.pushSlice(m.str);
        if (o.items.len > cols) return std.mem.concat(a, u8, &.{ term.fit(o.items, cols -| 5), "..." }) catch "";
    };
    return o.items;
}
fn plan(a: Allocator, groups: []const *X.Group, all: bool, cols: usize) []Plan {
    const out = a.alloc(Plan, groups.len) catch return &.{};
    var max: usize = 0;
    for (groups, out) |g, *p| {
        var items = u.Vec(*X.Match).init(a);
        var lines_ = u.Vec(*X.Match).init(a);
        var w = u.Vec(usize).init(a);
        p.* = .{ .g = g, .items = &.{}, .lines = &.{}, .widths = &.{}, .w = &.{} };
        var long: usize = 1;
        var short: usize = cols;
        for (g.list) |m| {
            if (m.flags & X.F_FILE != 0) p.files = true;
            if (!shown(m, all)) continue;
            if (m.flags & X.F_PACKED == 0) p.packed_ = false;
            if (m.flags & X.F_ROWS == 0) p.by_rows = false;
            if (m.flags & X.F_ALL != 0 and (m.disp == null or m.disp.?.len == 0)) m.disp = allText(a, groups, cols);
            if (m.disp != null and m.flags & X.F_DISPLINE != 0) {
                lines_.push(m);
                continue;
            }
            items.push(m);
            const n = niceWidth(m.disp orelse m.str) + @intFromBool(m.kind != 0);
            w.push(n);
            long = @max(long, n);
            short = @min(short, n);
        }
        if (!Z.opt(.listtypes)) p.files = false;
        p.items = items.items;
        p.lines = lines_.items;
        p.w = w.items;
        p.width = long + 2;
        p.short = short + 2;
        p.cols = @min(cols / p.width, items.items.len);
        if (p.cols > 0) max = @max(max, p.cols * p.width - 2);
    }
    for (out) |*p| {
        const n = p.items.len;
        if (n == 0) continue;
        if (p.cols > 0) {
            p.lins = (n + p.cols - 1) / p.cols;
            if (p.cols > 1) p.width += (max -| (p.width * p.cols - 2)) / p.cols;
        } else {
            p.cols = 1;
            p.width = 0;
            p.lins = n;
        }
    }
    for (out) |*p| {
        const n = p.items.len;
        if (!p.packed_ or n == 0 or p.width == 0) continue;
        var tcols = cols / (p.short + 2);
        const ws = a.alloc(usize, @max(tcols, 1)) catch continue;
        var tlines: usize = p.lins;
        var width: usize = 0;
        while (tcols > p.cols) : (tcols -= 1) {
            @memset(ws, 0);
            width = 0;
            tlines = if (p.by_rows) (n + tcols - 1) / tcols else @max(1, (n + tcols - 1) / tcols);
            var used: usize = 0;
            for (p.w, 0..) |w0, k| {
                const col = if (p.by_rows) k % tcols else k / tlines;
                used = @max(used, col + 1);
                const len = w0 + @as(usize, if (col == tcols - 1) 0 else 2);
                if (len > ws[col]) {
                    width += len - ws[col];
                    ws[col] = len;
                }
                if (width >= cols) break;
            }
            if (width < cols) {
                if (!p.by_rows) tcols = @min(tcols, used);
                break;
            }
        }
        if (tcols <= p.cols or tlines == p.lins) continue;
        p.lins = tlines;
        p.cols = tcols;
        p.total = width;
        p.multi = ws[0..tcols];
        max = @max(max, width -| 2);
    }
    for (out) |*p| {
        if (p.multi) |ws| {
            const more = (max + 2 -| p.total) / p.cols;
            for (ws) |*w| w.* += more;
        } else if (p.width > 0 and p.cols > 1) p.width += (max -| (p.width * p.cols - 2)) / p.cols;
    }
    return out;
}
fn explShown(e: *const X.Expl, only: u8) bool {
    if (e.count == 0 and !e.always) return false;
    return only == 0 or only & @as(u8, if (e.always) 2 else 1) != 0;
}

/// The whole list, as rows of the screen. `only`: 1 for descriptions, 2 for messages, 0 for all.
pub fn make(a: Allocator, groups: []const *X.Group, only: u8, current: usize, all: bool) List {
    const cols = @max(L.screenCols(), 4);
    var o = Out{ .a = a, .cols = cols, .rows = u.Vec(Row).init(a), .text = u.Vec(u8).init(a), .cells = u.Vec(Cell).init(a) };
    var c = Colours.load(a);
    var count: usize = 0;
    for (plan(a, groups, all, cols), 0..) |p, gi| {
        const name = p.g.name;
        for (p.g.expls.items) |e| if (explShown(e, only)) {
            o.format(e.str, if (e.always) 0 else e.count, true, null);
            o.next();
        };
        if (only != 0) continue;
        count += p.items.len + p.lines.len;
        for (p.lines) |m| {
            const text_ = m.disp.?;
            const r0 = o.rows.items.len;
            var t = text_;
            var code: []const u8 = "";
            if (m.num == current) code = c.on(name, .ma) else if (m.flags & X.F_NOLIST != 0 and c.get(name, .hi) != null) code = c.on(name, .hi) else if (all and m.flags & (X.F_MULT | X.F_FMULT) != 0 and c.get(name, .du) != null) code = c.on(name, .du) else if (c.byText(name, text_, text_)) |x| {
                code = x.code;
                t = x.text;
            } else code = c.on(name, .no);
            const bare = c.plain(code);
            if (!bare) o.code(code);
            if (t.ptr == text_.ptr) o.format(t, 0, false, null) else o.nice(t);
            if (m.num == current) o.spaces(cols - o.col);
            if (!bare) o.code(c.off());
            o.next();
            for (o.rows.items[r0..]) |*r| r.cells = a.dupe(Cell, &.{.{ .from = 0, .to = cols, .num = if (m.flags & X.F_DUMMY != 0) 0 else m.num, .group = gi }}) catch &.{};
        }
        const n = p.items.len;
        for (0..if (n > 0) p.lins else 0) |r| {
            for (0..p.cols) |k| {
                const at = if (p.by_rows) r * p.cols + k else k * p.lins + r;
                if (at >= n) break;
                const m = p.items[at];
                const last = k + 1 == p.cols;
                const width = if (p.multi) |ws| ws[k] else p.width;
                const from = o.col;
                const row0 = o.rows.items.len;
                const text0 = m.disp orelse m.str;
                var t = visible(a, text0);
                var code: []const u8 = "";
                const here = m.num == current;
                if (here) code = c.on(name, .ma) else if (m.flags & X.F_NOLIST != 0 and c.get(name, .hi) != null) code = c.on(name, .hi) else if (all and m.flags & (X.F_MULT | X.F_FMULT) != 0 and c.get(name, .du) != null) code = c.on(name, .du) else if (c.byText(name, if (m.mode != 0) m.str else text0, text0)) |x| {
                    code = x.code;
                    if (x.text.ptr != text0.ptr) t = x.text;
                } else if (m.mode != 0 and c.set) code = c.file(name, m) else code = c.on(name, .no);
                const bare = c.plain(code);
                if (!bare) o.code(code);
                o.nice(t);
                var len = niceWidth(text0);
                const kind = if (c.follow) m.fkind else m.kind;
                if (!here and !bare) o.code(c.off());
                if (p.files and kind != 0) {
                    const tc = if (here) "" else c.on(name, .tc);
                    if (!c.plain(tc)) o.code(tc);
                    o.char(&.{kind}, 1);
                    if (!c.plain(tc)) o.code(c.off());
                    len += 1;
                }
                const sp = if (here) "" else c.on(name, .sp);
                if (!c.plain(sp)) o.code(sp);
                if (!last or here or !c.plain(sp)) o.spaces(@min(width -| len -| 2, cols - @min(cols, o.col)));
                if (here or !c.plain(sp)) o.code(c.off());
                if (!last) o.spaces(@min(2, cols - @min(cols, o.col)));
                const cell = Cell{ .from = if (o.rows.items.len == row0) from else 0, .to = if (last and k == 0) cols else @min(cols, from + @max(width, 1)), .num = if (m.flags & X.F_DUMMY != 0) 0 else m.num, .group = gi };
                for (o.rows.items[row0..]) |*x| x.cells = std.mem.concat(a, Cell, &.{ x.cells, &.{cell} }) catch x.cells;
                o.cells.push(cell);
            }
            o.next();
        }
    }
    return .{ .rows = o.rows.items, .count = count, .cols = cols };
}
/// How many rows the list would have.
pub fn lines(groups: []const *X.Group, only: u8) usize {
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const cols = @max(L.screenCols(), 4);
    var n: usize = 0;
    for (plan(a, groups, false, cols)) |p| {
        for (p.g.expls.items) |e| if (explShown(e, only)) {
            var o = Out{ .a = a, .cols = cols, .rows = u.Vec(Row).init(a), .text = u.Vec(u8).init(a), .cells = u.Vec(Cell).init(a) };
            o.format(e.str, e.count, true, null);
            n += o.rows.items.len + 1;
        };
        if (only != 0) continue;
        for (p.lines) |m| n += std.mem.count(u8, m.disp.?, "\n") + @max(1, (term.width(m.disp.?) + cols - 1) / cols);
        if (p.items.len > 0) n += p.lins;
        if (p.width == 0) for (p.w) |w| {
            n += (w -| 1) / cols;
        };
    }
    return n;
}
pub fn text(a: Allocator, rows: []const Row) []const u8 {
    var o = u.Vec(u8).init(a);
    for (rows, 0..) |r, i| {
        if (i > 0) o.pushSlice("\r\n");
        o.pushSlice(r.text);
    }
    return o.items;
}
/// $LISTPROMPT or $MENUPROMPT after `line` rows.
pub fn status(a: Allocator, f: []const u8, line: usize, total: usize, num: usize, count: usize, top: bool) []const u8 {
    var o = Out{ .a = a, .cols = 100000, .rows = u.Vec(Row).init(a), .text = u.Vec(u8).init(a), .cells = u.Vec(Cell).init(a) };
    o.format(f, 0, true, .{ .num = num, .count = count, .line = line, .lines = total, .top = top });
    o.code("\x1b[K");
    return o.text.items;
}

// ===================== moving =====================
pub fn find(l: List, num: usize) ?Spot {
    for (l.rows, 0..) |r, i| for (r.cells) |c| if (c.num == num) return .{ .row = i, .col = c.from };
    return null;
}
const Grid = struct {
    l: List,
    fn cell(g: Grid, row: usize, col: usize) ?Cell {
        for (g.l.rows[row].cells) |c| if (col >= c.from and col < c.to) return if (c.num == 0) null else c;
        return null;
    }
    fn num(g: Grid, row: usize, col: usize) usize {
        return if (g.cell(row, col)) |c| c.num else 0;
    }
    /// The column of the row that is the nearest to the one wanted.
    fn near(g: Grid, row: usize, wish: usize, now: usize) ?usize {
        var p: ?usize = @min(wish, g.l.cols - 1);
        while (p) |x| {
            if (g.num(row, x) != 0) break;
            p = if (x == 0) null else x - 1;
        }
        var n = @min(wish, g.l.cols - 1);
        while (n < g.l.cols and g.num(row, n) == 0) n += 1;
        if (n == g.l.cols) return p;
        const q = p orelse return n;
        _ = now;
        return if (wish - q <= n - wish) q else n;
    }
};
/// The number of the match that the cursor goes to.
pub fn move(l: List, from: Spot, how0: Move, wish: *?usize, page: usize) usize {
    const g = Grid{ .l = l };
    const n = l.rows.len;
    var row = from.row;
    var col = from.col;
    var how = how0;
    const start = g.num(row, col);
    // at an edge it goes on in the next column or row, but only once
    var wrapped = false;
    var w = wish.* orelse col;
    while (true) {
        switch (how) {
            .down, .up => {
                var over = false;
                var tries: usize = 0;
                while (tries <= 2 * n) : (tries += 1) {
                    if (how == .down) {
                        if (row + 1 == n) {
                            if (wrapped) return start;
                            row = 0;
                            over = true;
                        } else row += 1;
                    } else if (row == 0) {
                        if (wrapped) return start;
                        row = n - 1;
                        over = true;
                    } else row -= 1;
                    if (g.near(row, w, col)) |c| {
                        col = c;
                        break;
                    }
                }
                if (over and !wrapped) {
                    wrapped = true;
                    if (how == .down) {
                        how = .right;
                        continue;
                    }
                    if (col == w) {
                        how = .left;
                        continue;
                    }
                    w = col;
                }
            },
            .right, .left => {
                const was = g.num(row, col);
                const col0 = col;
                var over = false;
                while (true) {
                    if (how == .right) {
                        if (col + 1 >= l.cols) {
                            if (wrapped) {
                                col = col0;
                                break;
                            }
                            col = 0;
                            over = true;
                        } else col += 1;
                    } else if (col == 0) {
                        if (wrapped) {
                            col = col0;
                            break;
                        }
                        col = l.cols - 1;
                        over = true;
                    } else col -= 1;
                    const x = g.num(row, col);
                    if (x != 0 and (x != was or col == col0)) break;
                }
                w = col;
                if (over and !wrapped) {
                    wrapped = true;
                    if (how == .left) {
                        w = l.cols - 1;
                        col = g.near(row, w, col) orelse col;
                    }
                    how = if (how == .right) .down else .up;
                    continue;
                }
            },
            .page_down, .page_up => {
                var left = @max(page, 2) - 1;
                var best = start;
                while (left > 0) {
                    if (how == .page_down) {
                        if (row + 1 == n) break;
                        row += 1;
                    } else {
                        if (row == 0) break;
                        row -= 1;
                    }
                    if (g.near(row, w, col)) |c| {
                        col = c;
                        best = g.num(row, col);
                        left -= 1;
                    }
                }
                if (best == start) {
                    how = if (how == .page_down) .top else .bottom;
                    continue;
                }
                wish.* = w;
                return best;
            },
            .top, .bottom => {
                var best = start;
                for (0..n) |k| {
                    const r = if (how == .top) k else n - 1 - k;
                    if (g.near(r, w, col)) |c| {
                        best = g.num(r, c);
                        break;
                    }
                }
                wish.* = w;
                return best;
            },
            .first, .last => {
                w = if (how == .first) 0 else l.cols - 1;
                col = g.near(row, w, col) orelse col;
            },
            .next_group, .prev_group => {
                const now = if (g.cell(row, col)) |c| c.group else 0;
                for (0..n) |_| {
                    row = if (how == .next_group) (row + 1) % n else (row + n - 1) % n;
                    const c = g.near(row, w, col) orelse continue;
                    if (g.cell(row, c).?.group != now) {
                        col = c;
                        break;
                    }
                }
            },
        }
        break;
    }
    wish.* = w;
    const got = g.num(row, col);
    return if (got == 0) start else got;
}
/// The next match with this text; `next`: not the one at the cursor.
pub fn search(l: List, want: []const u8, from: Spot, back: bool, next: bool) ?usize {
    var all = u.Vec(usize).init(X.al());
    var at: usize = 0;
    const start = (Grid{ .l = l }).num(from.row, from.col);
    for (l.rows) |r| for (r.cells) |c| if (c.num != 0 and std.mem.indexOfScalar(usize, all.items, c.num) == null) {
        if (c.num == start) at = all.items.len;
        all.push(c.num);
    };
    const n = all.items.len;
    for (0..n) |k0| {
        const k = k0 + @intFromBool(next);
        const i = if (back) (at + 2 * n - k) % n else (at + k) % n;
        const m = X.flat[all.items[i] - 1];
        if (std.mem.indexOf(u8, m.disp orelse m.str, want) != null) return all.items[i];
    }
    return null;
}
