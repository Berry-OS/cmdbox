// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zle.zig - the line editor of zsh: keymaps, widgets, vi mode, highlighting
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const term = @import("term.zig");
const S = @import("sh.zig");
const Z = @import("sh_zsh.zig");
const G = @import("sh_glob.zig");
const B = @import("sh_bash.zig");
const C = @import("sh_zcmd.zig");
const X = @import("sh_zcomp.zig");
const Allocator = std.mem.Allocator;
const same = u.same;
const Args = []const []const u8;
const gpa = u.alloc;

fn fmt(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return u.allocPrint(a, f, args) catch "";
}
fn starts(s: []const u8, lead: []const u8) bool {
    return std.mem.startsWith(u8, s, lead);
}
/// Memory for the time of one line.
var arena = u.Arena.init(gpa);
fn tmp() Allocator {
    return arena.allocator();
}

// ===================== keymaps =====================
const Bind = union(enum) { widget: []const u8, text: []const u8 };
pub const Keymap = struct {
    binds: std.StringHashMapUnmanaged(Bind) = .{},

    fn put(m: *Keymap, keys: []const u8, b: Bind) void {
        const e = m.binds.getOrPut(gpa, keys) catch return;
        if (!e.found_existing) e.key_ptr.* = S.own(keys);
        e.value_ptr.* = b;
    }
    fn get(m: *const Keymap, keys: []const u8) ?Bind {
        return m.binds.get(keys);
    }
    fn longer(m: *const Keymap, keys: []const u8) bool {
        var it = m.binds.keyIterator();
        while (it.next()) |k| if (k.*.len > keys.len and starts(k.*, keys)) return true;
        return false;
    }
    fn copy(m: *const Keymap) *Keymap {
        const n = gpa.create(Keymap) catch @panic("oom");
        n.* = .{};
        var it = m.binds.iterator();
        while (it.next()) |e| n.put(e.key_ptr.*, e.value_ptr.*);
        return n;
    }
};
var maps: std.StringHashMapUnmanaged(*Keymap) = .{};
var ready = false;

fn setup() void {
    if (ready) return;
    ready = true;
    resetMaps();
    // what tells the terminal to mark a paste; without the parameter it does not
    if (S.interactive) _ = Z.setList(tmp(), "zle_bracketed_paste", &.{ "\x1b[?2004h", "\x1b[?2004l" });
}
fn pasteMode(on: bool) []const u8 {
    const v = S.vars.get("zle_bracketed_paste") orelse return "";
    if (v.arr == null) return "";
    const l = Z.fetch(tmp(), "zle_bracketed_paste").list;
    return if (l.len == 2) l[@intFromBool(!on)] else "";
}
fn resetMaps() void {
    maps.clearRetainingCapacity();
    var cur: *Keymap = undefined;
    var it = std.mem.tokenizeScalar(u8, @embedFile("sh_zkeys.txt"), '\n');
    while (it.next()) |line| {
        if (line[0] == '@') {
            cur = gpa.create(Keymap) catch return;
            cur.* = .{};
            maps.put(gpa, line[1..], cur) catch return;
            continue;
        }
        const sp = std.mem.indexOfScalar(u8, line, ' ').?;
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        const key = line[0..sp];
        const what = line[sp + 1 ..];
        const bind: Bind = if (what[0] == '"') .{ .text = S.own(std.fmt.hexToBytes(&b2, what[1..]) catch "") } else .{ .widget = what };
        if (std.mem.indexOfScalar(u8, key, '-')) |d| {
            const from = std.fmt.parseInt(u8, key[0..d], 16) catch 0;
            const to = std.fmt.parseInt(u8, key[d + 1 ..], 16) catch 0;
            var ch: usize = from;
            while (ch <= to) : (ch += 1) cur.put(&.{@intCast(ch)}, bind);
        } else cur.put(std.fmt.hexToBytes(&b1, key) catch "", bind);
    }
    const vi = for ([_][]const u8{ "VISUAL", "EDITOR" }) |n| {
        if (S.getVar(n)) |v| if (v.len > 0) break std.mem.indexOf(u8, v, "vi") != null;
    } else false;
    maps.put(gpa, "main", maps.get(if (vi) "viins" else "emacs").?) catch {};
}
/// The name behind "main".
fn mainName() []const u8 {
    const m = maps.get("main") orelse return "main";
    for ([_][]const u8{ "emacs", "viins", "vicmd" }) |n| if (maps.get(n) == m) return n;
    var it = maps.iterator();
    while (it.next()) |e| if (e.value_ptr.* == m and !same(e.key_ptr.*, "main")) return e.key_ptr.*;
    return "main";
}
pub fn keymapNames(a: Allocator) Args {
    setup();
    var o = u.Vec([]const u8).init(a);
    var it = maps.keyIterator();
    while (it.next()) |k| o.push(k.*);
    o.push(".safe");
    u.sort([]const u8, o.items, {}, u.lessText);
    return o.items;
}

fn escapedFor(a: Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    o.push('"');
    for (s) |ch0| {
        var ch = ch0;
        if (ch >= 128) {
            o.pushSlice("\\M-");
            ch &= 127;
        }
        if (ch < 32) {
            o.pushSlice(&.{ '^', ch | 64 });
            if (ch | 64 == '\\') o.push('\\');
        } else if (ch == 127) o.pushSlice("^?") else {
            if (std.mem.indexOfScalar(u8, "\\\"$`^", ch) != null) o.push('\\');
            o.push(ch);
        }
    }
    o.push('"');
    return o.items;
}
fn showBind(a: Allocator, name: []const u8, keys: []const u8, to: []const u8, b: Bind, as_command: bool) void {
    if (as_command) {
        u.out("bindkey ");
        if (to.len > 0) u.out("-R ");
        if (b == .text) u.out("-s ");
        if (same(name, "vicmd")) u.out("-a ") else if (!same(name, "main")) u.outf("-M {s} ", .{name});
        if (keys[0] == '-') u.out("-- ");
    }
    u.out(escapedFor(a, keys));
    if (to.len > 0) u.outf("-{s}", .{escapedFor(a, to)});
    u.outf(" {s}\n", .{switch (b) {
        .widget => |w| w,
        .text => |t| escapedFor(a, t),
    }});
}

pub fn bindkey(a: Allocator, name: []const u8, args0: Args) u8 {
    setup();
    var args = args0;
    var kname: []const u8 = "main";
    var f = std.StaticBitSet(256).initEmpty();
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        if (same(args[0], "--")) {
            args = args[1..];
            break;
        }
        var k: usize = 1;
        const w = args[0];
        while (k < w.len) : (k += 1) switch (w[k]) {
            'e', 'v', 'a', 'l', 'L', 'd', 'D', 'A', 'N', 'm', 's', 'r', 'R', 'p' => f.set(w[k]),
            'M' => {
                if (k + 1 < w.len) kname = w[k + 1 ..] else {
                    if (args.len < 2) return C.warn(name, "argument expected: -M", .{});
                    args = args[1..];
                    kname = args[0];
                }
                f.set('M');
                break;
            },
            else => return C.warn(name, "bad option: -{c}", .{w[k]}),
        };
    }
    if (f.isSet('e')) kname = "emacs";
    if (f.isSet('v')) kname = "viins";
    if (f.isSet('a')) kname = "vicmd";
    if (f.isSet('d')) {
        resetMaps();
        return 0;
    }
    if (f.isSet('l')) {
        if (args.len > 0) {
            for (args) |x| if (maps.contains(x) or same(x, ".safe")) {
                if (f.isSet('L')) u.outf("bindkey -N {s}\n", .{x}) else u.outf("{s}\n", .{x});
            } else return C.warn(name, "no such keymap: `{s}'", .{x});
            return 0;
        }
        for (keymapNames(a)) |x| if (!C.loaded("zsh/complist") and (same(x, "menuselect") or same(x, "listscroll"))) {} else if (f.isSet('L')) {
            if (same(x, "main")) u.outf("bindkey -A {s} main\n", .{mainName()}) else if (!same(x, ".safe")) u.outf("bindkey -N {s}\n", .{x});
        } else u.outf("{s}\n", .{x});
        return 0;
    }
    if (f.isSet('D')) {
        for (args) |x| {
            if (same(x, "main") or same(x, ".safe") or !maps.contains(x)) return C.warn(name, "no such keymap `{s}'", .{x});
            _ = maps.remove(x);
        }
        return 0;
    }
    if (f.isSet('A')) {
        if (args.len < 2) return C.warn(name, "not enough arguments for -A", .{});
        const m = maps.get(args[0]) orelse return C.warn(name, "no such keymap `{s}'", .{args[0]});
        maps.put(gpa, S.own(args[1]), m) catch {};
        return 0;
    }
    if (f.isSet('N')) {
        if (args.len < 1) return C.warn(name, "not enough arguments for -N", .{});
        const from = if (args.len > 1) maps.get(args[1]) orelse return C.warn(name, "no such keymap `{s}'", .{args[1]}) else &Keymap{};
        maps.put(gpa, S.own(args[0]), from.copy()) catch {};
        return 0;
    }
    var km = maps.get(kname) orelse if (same(kname, ".safe")) maps.get("emacs").? else return C.warn(name, "no such keymap `{s}'", .{kname});
    if (f.isSet('e') or f.isSet('v')) {
        maps.put(gpa, "main", km) catch {};
        if (args.len == 0) return 0;
        km = maps.get("main").?;
    }
    if (f.isSet('L') or args.len == 0) {
        listMap(a, kname, km, if (f.isSet('p') and args.len > 0) C.keyBytes(a, args[0]) else if (args.len > 0) null else "", f.isSet('L'));
        if (args.len > 0 and !f.isSet('p')) for (args) |x| {
            const k = C.keyBytes(a, x);
            showBind(a, kname, k, "", km.get(k) orelse .{ .widget = "undefined-key" }, true);
        };
        return 0;
    }
    if (f.isSet('r')) {
        for (args) |x| {
            const k = C.keyBytes(a, x);
            if (f.isSet('p')) {
                var gone = u.Vec([]const u8).init(a);
                var it = km.binds.keyIterator();
                while (it.next()) |e| if (e.*.len > k.len and starts(e.*, k)) gone.push(e.*);
                for (gone.items) |g| _ = km.binds.remove(g);
            } else if (f.isSet('R')) {
                const r = range(k);
                var ch: usize = r[0];
                while (ch <= r[1]) : (ch += 1) _ = km.binds.remove(&.{@intCast(ch)});
            } else _ = km.binds.remove(k);
        }
        return 0;
    }
    if (args.len == 1) {
        const k = C.keyBytes(a, args[0]);
        showBind(a, kname, k, "", km.get(k) orelse .{ .widget = "undefined-key" }, false);
        return 0;
    }
    if (args.len % 2 != 0) return C.warn(name, "even number of arguments required", .{});
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const k = C.keyBytes(a, args[i]);
        if (k.len == 0) continue;
        const b: Bind = if (f.isSet('s')) .{ .text = S.own(C.keyBytes(a, args[i + 1])) } else .{ .widget = S.own(args[i + 1]) };
        if (f.isSet('R')) {
            const r = range(k);
            var ch: usize = r[0];
            while (ch <= r[1]) : (ch += 1) km.put(&.{@intCast(ch)}, b);
        } else km.put(k, b);
        if (f.isSet('m') and k.len == 2 and k[0] == 27) km.put(&.{k[1] | 128}, b);
    }
    return 0;
}
fn range(k: []const u8) [2]u8 {
    if (k.len == 3 and k[1] == '-') return .{ k[0], k[2] };
    return .{ k[0], k[k.len - 1] };
}
fn listMap(a: Allocator, name: []const u8, km: *Keymap, lead: ?[]const u8, as_command: bool) void {
    const start = lead orelse return;
    var keys = u.Vec([]const u8).init(a);
    var it = km.binds.keyIterator();
    while (it.next()) |k| if (starts(k.*, start)) keys.push(k.*);
    u.sort([]const u8, keys.items, {}, u.lessText);
    var i: usize = 0;
    while (i < keys.items.len) : (i += 1) {
        const k = keys.items[i];
        const b = km.get(k).?;
        // neighbours that do the same
        var last = i;
        if (k.len == 1 and b == .widget) while (last + 1 < keys.items.len) : (last += 1) {
            const n = keys.items[last + 1];
            if (n.len != 1 or n[0] != keys.items[last][0] + 1 or km.get(n).? != .widget or !same(km.get(n).?.widget, b.widget)) break;
            if (n[0] == 128) break;
        };
        showBind(a, name, k, if (last > i) keys.items[last] else "", b, as_command);
        i = last;
    }
}

// ===================== widgets =====================
const Widget = union(enum) {
    native: []const u8,
    user: []const u8, // a function
    comp: struct { as: []const u8, func: []const u8 },
};
pub var widgets: std.StringHashMapUnmanaged(Widget) = .{};

pub fn isWidget(name: []const u8) bool {
    return findWidget(name) != null;
}
fn findWidget(name: []const u8) ?Widget {
    if (widgets.get(name)) |w| return w;
    const n = if (name.len > 1 and name[0] == '.') name[1..] else name;
    return if (nativeFn(n) != null) .{ .native = n } else null;
}
pub fn widgetText(a: Allocator, name: []const u8) ?[]const u8 {
    return switch (findWidget(name) orelse return null) {
        .native => "builtin",
        .user => |f| fmt(a, "user:{s}", .{f}),
        .comp => |x| fmt(a, "completion:{s}:{s}", .{ x.as, x.func }),
    };
}
pub fn widgetNames(a: Allocator) Args {
    var o = u.Vec([]const u8).init(a);
    for (table.keys()) |k| {
        o.push(fmt(a, ".{s}", .{k}));
        if (!widgets.contains(k)) o.push(k);
    }
    var it = widgets.keyIterator();
    while (it.next()) |k| o.push(k.*);
    u.sort([]const u8, o.items, {}, u.lessText);
    return o.items;
}

// ===================== state =====================
const Style = struct {
    fg: []const u8 = "", // what goes into the escape sequence
    bg: []const u8 = "",
    bold: bool = false,
    under: bool = false,
    standout: bool = false,
    faint: bool = false,
    italic: bool = false,

    fn plain(s: Style) bool {
        return s.fg.len == 0 and s.bg.len == 0 and !s.bold and !s.under and !s.standout and !s.faint and !s.italic;
    }
    fn over(s: *Style, n: Style) void {
        if (n.fg.len > 0) s.fg = n.fg;
        if (n.bg.len > 0) s.bg = n.bg;
        s.bold = s.bold or n.bold;
        s.under = s.under or n.under;
        s.standout = s.standout or n.standout;
        s.faint = s.faint or n.faint;
        s.italic = s.italic or n.italic;
    }
    fn eql(x: Style, y: Style) bool {
        return same(x.fg, y.fg) and same(x.bg, y.bg) and x.bold == y.bold and x.under == y.under and x.standout == y.standout and x.faint == y.faint and x.italic == y.italic;
    }
    fn write(s: Style, o: *u.Vec(u8)) void {
        o.pushSlice("\x1b[0m");
        if (s.bold) o.pushSlice("\x1b[1m");
        if (s.faint) o.pushSlice("\x1b[2m");
        if (s.italic) o.pushSlice("\x1b[3m");
        if (s.under) o.pushSlice("\x1b[4m");
        if (s.standout) o.pushSlice("\x1b[7m");
        for ([_][]const u8{ s.fg, s.bg }) |x| if (x.len > 0) {
            o.pushSlice("\x1b[");
            o.pushSlice(x);
            o.push('m');
        };
    }
    fn color(a: Allocator, v: []const u8, bg: bool) []const u8 {
        const base: u32 = if (bg) 40 else 30;
        for ([_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }, 0..) |n, i| {
            if (same(n, v)) return fmt(a, "{d}", .{base + i});
            if (starts(v, "bright-") and same(n, v[7..])) return fmt(a, "{d}", .{base + 60 + i});
        }
        if (same(v, "default")) return fmt(a, "{d}", .{base + 9});
        if (v.len == 7 and v[0] == '#') {
            const n = std.fmt.parseInt(u32, v[1..], 16) catch return "";
            return fmt(a, "{d};2;{d};{d};{d}", .{ base + 8, n >> 16, n >> 8 & 255, n & 255 });
        }
        if (v.len == 4 and v[0] == '#') {
            const n = std.fmt.parseInt(u32, v[1..], 16) catch return "";
            return fmt(a, "{d};2;{d};{d};{d}", .{ base + 8, (n >> 8) * 17, (n >> 4 & 15) * 17, (n & 15) * 17 });
        }
        const n = std.fmt.parseInt(u32, v, 10) catch return "";
        if (n > 255 or n > 7 and n >= C.colorCount()) return "";
        return if (n < 8) fmt(a, "{d}", .{base + n}) else if (n < 16) fmt(a, "{d}", .{base + 52 + n}) else fmt(a, "{d};5;{d}", .{ base + 8, n });
    }
    fn parse(a: Allocator, spec: []const u8) Style {
        var s = Style{};
        var it = std.mem.splitScalar(u8, spec, ',');
        while (it.next()) |x| {
            if (starts(x, "fg=")) s.fg = color(a, x[3..], false) else if (starts(x, "bg=")) s.bg = color(a, x[3..], true) else if (same(x, "bold")) s.bold = true else if (same(x, "underline")) s.under = true else if (same(x, "standout")) s.standout = true else if (same(x, "faint")) s.faint = true else if (same(x, "italic")) s.italic = true;
        }
        return s;
    }
};
const Mark = struct { from: i64, to: i64, pre: bool, spec: []const u8 }; // of region_highlight, in characters

/// Text of the line and all that belongs to it. It outlives the line itself: cut text, searches.
var buf = u.Vec(u8).init(gpa);
var cs: usize = 0;
var mark: usize = 0;
var region: u8 = 0; // 1: characters, 2: lines
var predisplay: []const u8 = "";
var postdisplay: []const u8 = "";
var marks = u.Vec(Mark).init(gpa);
var prebuffer: []const u8 = "";
pub var active: u32 = 0; // lines being edited
var in_widget: u32 = 0;
pub var tty: i32 = 0;

var mult: i64 = 1;
var have_mult = false;
var prefix_flag = false; // the widget was one that sets the number
var neg_only = false; // ESC - without digits
var this_widget: []const u8 = "";
var last_widget: []const u8 = "";
var bound_widget: []const u8 = "";
var last_keys: []const u8 = "";
var retval: u8 = 0;

var cut: []const u8 = "";
var cut_line = false;
var ring = u.Vec([]const u8).init(gpa);
var ring_at: usize = 0;
var kill_run: u8 = 0;
var registers: [37][]const u8 = @splat("");
var register_line: [37]bool = @splat(false);
var register: ?usize = null;
var register_add = false;
var yank_from: usize = 0;
var yank_to: usize = 0;
var yanked = false;
var pasted = false;

var map: *Keymap = undefined;
var map_name: []const u8 = "main";
var overwrite = false;

var hist: usize = 0;
var edits: std.AutoHashMapUnmanaged(usize, []const u8) = .{};
var search_text: []const u8 = "";
var search_back = true;
var vi_find: struct { ch: []const u8 = "", back: bool = false, skip: bool = false } = .{};
var vi_marks: [27]?struct { at: usize, hist: usize } = @splat(null);

const State = struct { text: []const u8, cs: usize, after: usize, no: u32, joined: bool };
var states = u.Vec(State).init(gpa);
var state_at: usize = 0;
var change_no: u32 = 0;
var undo_limit: i64 = 0;
var insertion = false; // vi: changes belong together until command mode
var insertion_first = false;

const Ending = enum { no, line, eof, interrupt };
var ending: Ending = .no;
var queue = u.Vec(u8).init(gpa); // keys to read before those of the terminal, last first
var status_line: []const u8 = "";
var msg: []const u8 = ""; // zle -M
var below: []const u8 = ""; // a list under the line; rows end with \r\n
var below_rows: usize = 0;
pub var suffix_len: usize = 0; // a suffix that goes away with what is typed next
pub var suffix_chars: ?[]const u8 = null;
pub var suffix_func: []const u8 = "";
var suffix_not = false; // the class is negated
pub var suffix_any = false; // and a command takes it away, too

// changes of vi for the key "."
var recorded = u.Vec(u8).init(gpa);
var change_keys: []const u8 = "";
var recording = false;
var replaying = false;

// what is on the screen
var row: usize = 0;
var cols: usize = 80;
var rows: usize = 24;
var drawn = u.Vec(u8).init(gpa);
var drawn_ok = false;
var drawn_col: usize = 0;
var prompt_text: []const u8 = "";
var right_text: []const u8 = "";
var right_set = false; // there was a right prompt when the line began: only then can a widget change it
var first_line = true;
var prompt_fixed = false;

// ===================== text =====================
fn eol(from: usize) usize {
    return std.mem.indexOfScalarPos(u8, buf.items, @min(from, buf.items.len), '\n') orelse buf.items.len;
}
fn bol(from: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, buf.items[0..@min(from, buf.items.len)], '\n')) |k| k + 1 else 0;
}
fn next(at: usize) usize {
    const t = buf.items;
    if (at >= t.len) return t.len;
    var i = at + 1;
    while (i < t.len and t[i] & 0xC0 == 0x80) i += 1;
    // what has no width belongs to the character before it
    while (i < t.len and t[i] >= 0x80 and Z.opt(.combiningchars) and term.char(t[i..]).width == 0) i += term.char(t[i..]).len;
    return i;
}
fn prev(at: usize) usize {
    const t = buf.items;
    var i = at;
    while (i > 0) {
        i -= 1;
        if (t[i] & 0xC0 == 0x80) continue;
        if (t[i] >= 0x80 and i > 0 and Z.opt(.combiningchars) and term.char(t[i..]).width == 0) continue;
        break;
    }
    return i;
}
fn chars(s: []const u8) i64 {
    var n: i64 = 0;
    for (s) |ch| n += @intFromBool(ch & 0xC0 != 0x80);
    return n;
}
fn offset(s: []const u8, n: i64) usize {
    var k = n;
    var i: usize = 0;
    while (i < s.len and k > 0) {
        i += 1;
        while (i < s.len and s[i] & 0xC0 == 0x80) i += 1;
        k -= 1;
    }
    return i;
}
/// The one place where the text changes.
fn replace(from: usize, to: usize, with0: []const u8) void {
    const with = gpa.dupe(u8, with0) catch return;
    defer gpa.free(with);
    const at_chars = chars(buf.items[0..from]);
    const gone = chars(buf.items[from..to]);
    const came = chars(with);
    const old = buf.items.len;
    const tail = old - to;
    if (with.len > to - from) {
        const more = with.len - (to - from);
        buf.pushN(0, more);
        std.mem.copyBackwards(u8, buf.items[to + more ..], buf.items[to..old]);
    } else {
        std.mem.copyForwards(u8, buf.items[from + with.len ..], buf.items[to..old]);
        buf.items.len = from + with.len + tail;
    }
    @memcpy(buf.items[from..][0..with.len], with);
    for ([_]*usize{ &cs, &mark }) |p| p.* = moved(p.*, from, to, with.len);
    for (&vi_marks) |*m| if (m.*) |*x| if (x.hist == hist) {
        x.at = moved(x.at, from, to, with.len);
    };
    for (marks.items) |*m| if (!m.pre) for ([_]*i64{ &m.from, &m.to }) |p| {
        if (p.* >= at_chars + gone) p.* += came - gone else if (p.* > at_chars) p.* = at_chars;
    };
}
fn moved(p: usize, from: usize, to: usize, n: usize) usize {
    return if (p >= to and !(p == from and to == from)) p - (to - from) + n else if (p > from) from else p;
}
fn insert(s: []const u8) void {
    const at = cs;
    replace(at, at, s);
    cs = at + s.len;
}
fn setText(s: []const u8, at: usize) void {
    marks.items.len = 0;
    const m = mark;
    replace(0, buf.items.len, s);
    cs = @min(at, buf.items.len);
    mark = @min(m, buf.items.len);
}
fn setOwned(p: *[]const u8, s: []const u8) void {
    const new = S.own(s);
    if (p.len > 0) gpa.free(p.*);
    p.* = new;
}
fn isWord(at: usize) bool {
    const ch = buf.items[at];
    if (std.ascii.isAlphanumeric(ch) or ch >= 0x80) return true;
    return std.mem.indexOfScalar(u8, S.getVar("WORDCHARS") orelse "*?_-.[]~=/&;!#$%^(){}<>", ch) != null;
}
fn viClass(at: usize) u8 {
    const ch = buf.items[at];
    return if (ch == ' ' or ch == '\t' or ch == '\n') 0 else if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80) 1 else 2;
}
fn blankAt(at: usize) bool {
    return viClass(at) == 0;
}
fn wordLeft(from: usize) usize {
    var i = from;
    while (i > 0 and !isWord(prev(i))) i = prev(i);
    while (i > 0 and isWord(prev(i))) i = prev(i);
    return i;
}
fn wordEnd(from: usize) usize {
    var i = from;
    while (i < buf.items.len and !isWord(i)) i = next(i);
    while (i < buf.items.len and isWord(i)) i = next(i);
    return i;
}

/// Text that is cut goes to the register that was named, else to CUTBUFFER and the kill ring.
fn keep(text: []const u8, front: bool, lines: bool, replaces: bool) void {
    if (register) |r| {
        if (r == 36) return; // "_
        const add = register_add;
        const joined = if (add) std.mem.concat(gpa, u8, &.{ registers[r], if (lines and registers[r].len > 0) "\n" else "", text }) catch return else S.own(text);
        registers[r] = joined;
        register_line[r] = lines or add and register_line[r];
        register = null;
        return;
    }
    if (inVi()) {
        // "1 to "9 are the last ones
        var i: usize = 35;
        while (i > 27) : (i -= 1) {
            registers[i] = registers[i - 1];
            register_line[i] = register_line[i - 1];
        }
        registers[27] = S.own(text);
        register_line[27] = lines;
    }
    if (kill_run > 0 and !replaces and !lines) {
        cut = std.mem.concat(gpa, u8, if (front) &.{ text, cut } else &.{ cut, text }) catch return;
    } else {
        if (cut.len > 0) {
            ring.push(cut);
            const max = 8;
            if (ring.items.len > max) {
                std.mem.copyForwards([]const u8, ring.items[0..], ring.items[1..]);
                ring.items.len -= 1;
            }
        }
        cut = S.own(text);
    }
    cut_line = lines;
    kill_run = 2;
}
fn kill(from: usize, to: usize, front: bool) void {
    if (from >= to) return;
    keep(buf.items[from..to], front, false, false);
    replace(from, to, "");
}
fn inVi() bool {
    return maps.get("main") == maps.get("viins") or same(map_name, "vicmd");
}
fn inCommand() bool {
    return same(map_name, "vicmd");
}

// ===================== parameters =====================
const params = std.StaticStringMap(void).initComptime(.{
    .{"BUFFER"},      .{"LBUFFER"},     .{"RBUFFER"},    .{"CURSOR"},            .{"MARK"},           .{"REGION_ACTIVE"}, .{"PREBUFFER"},      .{"PREDISPLAY"},
    .{"POSTDISPLAY"}, .{"CUTBUFFER"},   .{"KEYS"},       .{"KEYMAP"},            .{"WIDGET"},         .{"WIDGETFUNC"},    .{"WIDGETSTYLE"},    .{"LASTWIDGET"},
    .{"NUMERIC"},     .{"HISTNO"},      .{"PENDING"},    .{"KEYS_QUEUED_COUNT"}, .{"BUFFERLINES"},    .{"LASTSEARCH"},    .{"YANK_START"},     .{"YANK_END"},
    .{"YANK_ACTIVE"}, .{"UNDO_CHANGE_NO"}, .{"UNDO_LIMIT_NO"}, .{"CONTEXT"},      .{"ZLE_STATE"},      .{"ZLE_RECURSIVE"}, .{"ISEARCHMATCH_START"}, .{"ISEARCHMATCH_END"},
    .{"ISEARCHMATCH_ACTIVE"}, .{"SUFFIX_START"}, .{"SUFFIX_END"}, .{"SUFFIX_ACTIVE"}, .{"LASTABORTEDSEARCH"}, .{"killring"}, .{"registers"},
});
var match_from: usize = 0;
var match_to: usize = 0;
var match_on = false;
var aborted_search: []const u8 = "";

pub fn owns(name: []const u8) bool {
    return in_widget > 0 and params.has(name) and !S.vars.contains(name);
}
pub fn get(a: Allocator, name: []const u8) ?[]const u8 {
    if (!owns(name)) return null;
    const t = buf.items;
    const eq = same;
    const num = struct {
        fn f(al: Allocator, n: anytype) []const u8 {
            return fmt(al, "{d}", .{n});
        }
    }.f;
    if (eq(name, "BUFFER")) return a.dupe(u8, t) catch null;
    if (eq(name, "LBUFFER")) return a.dupe(u8, t[0..cs]) catch null;
    if (eq(name, "RBUFFER")) return a.dupe(u8, t[cs..]) catch null;
    if (eq(name, "CURSOR")) return num(a, chars(t[0..cs]));
    if (eq(name, "MARK")) return num(a, chars(t[0..@min(mark, t.len)]));
    if (eq(name, "REGION_ACTIVE")) return num(a, region);
    if (eq(name, "PREBUFFER")) return prebuffer;
    if (eq(name, "PREDISPLAY")) return predisplay;
    if (eq(name, "POSTDISPLAY")) return postdisplay;
    if (eq(name, "CUTBUFFER")) return cut;
    if (eq(name, "KEYS")) return last_keys;
    if (eq(name, "KEYMAP")) return map_name;
    if (eq(name, "WIDGET")) return bound_widget;
    if (eq(name, "WIDGETFUNC")) return if (findWidget(bound_widget)) |w| switch (w) {
        .native => "",
        .user => |f| f,
        .comp => |x| x.func,
    } else "";
    if (eq(name, "WIDGETSTYLE")) return if (findWidget(bound_widget)) |w| (if (w == .comp) w.comp.as else "") else "";
    if (eq(name, "LASTWIDGET")) return last_widget;
    if (eq(name, "NUMERIC")) return if (have_mult) num(a, mult) else null;
    if (eq(name, "HISTNO")) return num(a, histNumber(hist));
    if (eq(name, "PENDING") or eq(name, "KEYS_QUEUED_COUNT")) return num(a, if (name[0] == 'K') queue.items.len else waitingBytes() + queue.items.len);
    if (eq(name, "BUFFERLINES")) return num(a, std.mem.count(u8, t, "\n") + 1);
    if (eq(name, "LASTSEARCH")) return search_text;
    if (eq(name, "LASTABORTEDSEARCH")) return aborted_search;
    if (eq(name, "YANK_START")) return num(a, chars(t[0..@min(yank_from, t.len)]));
    if (eq(name, "YANK_END")) return num(a, chars(t[0..@min(yank_to, t.len)]));
    if (eq(name, "YANK_ACTIVE")) return num(a, @as(u8, if (pasted) 2 else @intFromBool(yanked)));
    if (eq(name, "UNDO_CHANGE_NO")) {
        noteChange();
        return num(a, states.items[state_at].no);
    }
    if (eq(name, "UNDO_LIMIT_NO")) return num(a, undo_limit);
    if (eq(name, "CONTEXT")) return if (in_vared) "vared" else if (prebuffer.len > 0) "cont" else "start";
    if (eq(name, "ZLE_STATE")) return if (overwrite) "globalhistory:overwrite" else "globalhistory:insert";
    if (eq(name, "ZLE_RECURSIVE")) return num(a, active - 1);
    if (eq(name, "ISEARCHMATCH_START")) return num(a, chars(t[0..@min(match_from, t.len)]));
    if (eq(name, "ISEARCHMATCH_END")) return num(a, chars(t[0..@min(match_to, t.len)]));
    if (eq(name, "ISEARCHMATCH_ACTIVE")) return num(a, @intFromBool(match_on));
    if (eq(name, "SUFFIX_START")) return num(a, chars(t[0..cs -| suffix_len]));
    if (eq(name, "SUFFIX_END")) return num(a, chars(t[0..cs]));
    if (eq(name, "SUFFIX_ACTIVE")) return num(a, @intFromBool(suffix_len > 0));
    return null;
}
/// The value of a parameter of the editor that a function may have as a local one.
pub fn localValue(a: Allocator, name: []const u8) ?[]const u8 {
    const t = Z.localType(name) orelse return null;
    if (!owns(name) or t[0] == 'a' or std.mem.indexOf(u8, t, "-readonly") != null) return null;
    return get(a, name);
}
/// An assignment inside of a widget; false: no parameter of the editor.
pub fn set(name: []const u8, val: []const u8) bool {
    if (!owns(name)) return false;
    const eq = same;
    const n = if (name[0] == 'B' or name[0] == 'L' or std.mem.endsWith(u8, name, "BUFFER") or std.mem.endsWith(u8, name, "DISPLAY")) 0 else S.parseInt(std.mem.trim(u8, val, " ")) orelse Z.arithInt(val);
    if (eq(name, "BUFFER") or eq(name, "LBUFFER") or eq(name, "RBUFFER") or eq(name, "CURSOR")) {
        suffix_len = 0;
        X.stopMenu();
    }
    if (eq(name, "BUFFER")) {
        const at = cs;
        const m = mark;
        replace(0, buf.items.len, val);
        mark = @min(m, buf.items.len);
        cs = @min(at, buf.items.len);
        while (cs > 0 and cs < buf.items.len and buf.items[cs] & 0xC0 == 0x80) cs -= 1;
    } else if (eq(name, "LBUFFER")) {
        replace(0, cs, val);
        cs = val.len;
    } else if (eq(name, "RBUFFER")) {
        const at = cs;
        replace(cs, buf.items.len, val);
        cs = at;
    } else if (eq(name, "CURSOR")) cs = offset(buf.items, n) else if (eq(name, "MARK")) mark = offset(buf.items, n) else if (eq(name, "REGION_ACTIVE")) region = @intCast(std.math.clamp(n, 0, 2)) else if (eq(name, "PREDISPLAY")) setOwned(&predisplay, val) else if (eq(name, "POSTDISPLAY")) setOwned(&postdisplay, val) else if (eq(name, "CUTBUFFER")) {
        cut = S.own(val);
        cut_line = false;
    } else if (eq(name, "NUMERIC")) {
        mult = n;
        have_mult = true;
    } else if (eq(name, "HISTNO")) {
        const to = n - @as(i64, @intCast(B.historyNext())) + @as(i64, @intCast(histEnd()));
        if (to >= 0) goHist(@intCast(to));
    } else if (eq(name, "YANK_START")) yank_from = offset(buf.items, n) else if (eq(name, "YANK_END")) {
        yank_to = offset(buf.items, n);
        yanked = true;
        pasted = true;
    } else if (eq(name, "UNDO_LIMIT_NO")) undo_limit = n else if (eq(name, "WIDGETSTYLE") or eq(name, "YANK_ACTIVE")) {} else {
        _ = S.readonlyError(name);
    }
    return true;
}
pub fn list(a: Allocator, name: []const u8) ?Args {
    if (same(name, "region_highlight")) {
        if (S.vars.contains(name)) return null;
        var o = u.Vec([]const u8).init(a);
        for (marks.items) |m| o.push(fmt(a, "{s}{d} {d} {s}", .{ if (m.pre) "P" else "", m.from, m.to, m.spec }));
        return o.items;
    }
    if (!owns(name)) return null;
    if (same(name, "killring")) {
        var o = u.Vec([]const u8).init(a);
        var i = ring.items.len;
        while (i > 0) {
            i -= 1;
            o.push(ring.items[i]);
        }
        return o.items;
    }
    return null;
}
pub fn setList(name: []const u8, items: Args) bool {
    if (same(name, "region_highlight")) {
        marks.items.len = 0;
        for (items) |x0| {
            const pre = starts(x0, "P");
            var it = std.mem.tokenizeAny(u8, if (pre) x0[1..] else x0, " \t");
            const from = S.parseInt(it.next() orelse continue) orelse 0;
            const to = S.parseInt(it.next() orelse continue) orelse 0;
            marks.push(.{ .from = from, .to = to, .pre = pre, .spec = S.own(std.mem.trim(u8, it.rest(), " \t")) });
        }
        return true;
    }
    if (owns(name) and same(name, "killring")) {
        ring.items.len = 0;
        var i = items.len;
        while (i > 0) {
            i -= 1;
            ring.push(S.own(items[i]));
        }
        return true;
    }
    return false;
}

// ===================== display =====================
fn write(s: []const u8) void {
    var n: usize = 0;
    while (n < s.len) {
        const rc = linux.write(tty, s.ptr + n, s.len - n);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return;
        n += rc;
    }
}
const Place = struct { row: usize = 0, col: usize = 0 };
fn step(p: *Place, width: usize) void {
    if (p.col + width > cols) p.* = .{ .row = p.row + 1 };
    p.col += width;
}
/// \x01 and \x02 enclose what takes no room; escape sequences never do.
fn putPrompt(o: *u.Vec(u8), p: *Place, text: []const u8) void {
    var hidden = false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 1 or text[i] == 2) {
            hidden = text[i] == 1;
            i += 1;
            continue;
        }
        if (text[i] == 3) {
            step(p, 1);
            i += 1;
            continue;
        }
        if (text[i] == 27) {
            const n = escapeLen(text[i..]);
            o.pushSlice(text[i..][0..n]);
            i += n;
            continue;
        }
        if (text[i] == '\n') {
            o.pushSlice("\x1b[K\r\n");
            p.* = .{ .row = p.row + 1 };
            i += 1;
            continue;
        }
        const ch = term.char(text[i..]);
        o.pushSlice(text[i..][0..ch.len]);
        if (!hidden) step(p, ch.width);
        i += ch.len;
    }
}
fn escapeLen(s: []const u8) usize {
    if (s.len < 2) return s.len;
    if (s[1] == '[') {
        var i: usize = 2;
        while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
        return @min(i + 1, s.len);
    }
    if (s[1] == ']') {
        var i: usize = 2;
        while (i < s.len) : (i += 1) {
            if (s[i] == 7) return i + 1;
            if (s[i] == 27) return @min(i + 2, s.len);
        }
        return s.len;
    }
    return if (s[1] == '(' and s.len > 2) 3 else 2;
}
/// $zle_highlight or what it is without it.
fn styleOf(a: Allocator, what: []const u8) Style {
    var spec: []const u8 = if (same(what, "suffix")) "bold" else if (same(what, "isearch")) "underline" else if (same(what, "default")) "" else "standout";
    for (Z.fetch(a, "zle_highlight").list) |x| {
        if (same(x, "none")) spec = "none";
        if (starts(x, what) and x.len > what.len and (x[what.len] == ':' or x[what.len] == '=')) spec = x[what.len + 1 ..];
    }
    return Style.parse(a, spec);
}
fn cover(st: []Style, from: usize, to: usize, s: Style) void {
    for (st[@min(from, st.len)..@min(@max(from, to), st.len)]) |*x| x.over(s);
}

/// The screen does not show the line any more.
fn lost() void {
    row = 0;
    drawn_ok = false;
}
fn size() void {
    if (term.size()) |sz| {
        cols = @max(sz.col, 4);
        rows = @max(sz.row, 2);
    }
}
fn refresh() void {
    const a = tmp();
    size();
    // the text with its colours
    const text = std.mem.concat(a, u8, &.{ predisplay, buf.items, postdisplay }) catch return;
    const styles = a.alloc(Style, text.len) catch return;
    @memset(styles, styleOf(a, "default"));
    const pre = predisplay.len;
    if (region > 0) {
        var from = @min(mark, cs);
        var to = @max(mark, cs);
        if (region == 2) {
            from = bol(from);
            to = eol(to);
        } else if (inCommand()) to = next(to);
        cover(styles, pre + from, pre + to, styleOf(a, "region"));
    }
    if (pasted) cover(styles, pre + yank_from, pre + yank_to, styleOf(a, "paste"));
    if (match_on) cover(styles, pre + match_from, pre + match_to, styleOf(a, "isearch"));
    if (suffix_len > 0) cover(styles, pre + cs -| suffix_len, pre + cs, styleOf(a, "suffix"));
    for (marks.items) |m| {
        const all = if (m.pre) text else text[pre..];
        const base = if (m.pre) 0 else pre;
        const spec = m.spec[0 .. std.mem.indexOfAny(u8, m.spec, " \t") orelse m.spec.len];
        const st = Style.parse(a, spec);
        const from = @min(base + offset(all, m.from), text.len);
        const to = @min(base + offset(all, m.to), text.len);
        // one with a colour hides those before it
        if (from < to and (st.fg.len > 0 or st.bg.len > 0)) @memset(styles[from..to], st) else cover(styles, from, to, st);
    }
    const special = styleOf(a, "special");

    var o = u.Vec(u8).init(a);
    var p = Place{};
    putPrompt(&o, &p, prompt_text);
    const text_from = o.items.len;
    var cursor = p;
    var now = Style{};
    var i: usize = 0;
    while (i < text.len) {
        if (i == pre + cs) cursor = p;
        var st = styles[i];
        if (text[i] == '\n') {
            if (!now.plain()) o.pushSlice("\x1b[0m");
            now = .{};
            if (p.col < cols) o.pushSlice("\x1b[K");
            o.pushSlice("\r\n");
            p = .{ .row = p.row + 1 };
            i += 1;
            continue;
        }
        var tb: [16]u8 = undefined;
        var shown: []const u8 = undefined;
        var width: usize = undefined;
        var len: usize = 1;
        if (text[i] == '\t') {
            width = 8 - p.col % 8;
            shown = "        "[0..width];
        } else if (text[i] < 32 or text[i] == 127) {
            tb[0] = '^';
            tb[1] = text[i] ^ 64;
            shown = tb[0..2];
            width = 2;
            st.over(special);
        } else {
            const ch = term.char(text[i..]);
            len = ch.len;
            width = ch.width;
            shown = text[i..][0..len];
            if (len == 1 and text[i] >= 0x80) {
                shown = u.bufPrint(&tb, "<{x:0>2}>", .{text[i]}) catch "?";
                width = 4;
                st.over(special);
            }
        }
        if (!st.eql(now)) {
            if (st.plain()) o.pushSlice("\x1b[0m") else st.write(&o);
            now = st;
        }
        o.pushSlice(shown);
        step(&p, width);
        i += len;
    }
    if (pre + cs >= text.len) cursor = p;
    if (!now.plain()) o.pushSlice("\x1b[0m");
    const wraps = p.col == cols; // the terminal wraps only with the next character
    if (wraps) {
        o.pushSlice(" \r");
        p = .{ .row = p.row + 1 };
    }
    if (cursor.col >= cols) cursor = .{ .row = cursor.row + 1 };
    const plain_end = cursor.row == p.row and cursor.col == p.col and !wraps;
    const body_len = o.items.len;

    var extra = u.Vec(u8).init(a);
    extra.pushSlice("\x1b[K");
    var right_at: usize = cols;
    if (right_text.len > 0 and (p.row == 0 or std.mem.indexOfScalar(u8, prompt_text, '\n') != null)) {
        var w = Place{};
        var r = u.Vec(u8).init(a);
        putPrompt(&r, &w, right_text);
        const indent: usize = @intCast(std.math.clamp(S.parseInt(S.getVar("ZLE_RPROMPT_INDENT") orelse "1") orelse 1, 0, 100));
        if (w.row == 0 and p.col + w.col + 1 + indent <= cols) {
            right_at = cols - w.col - indent;
            extra.pushSlice(fmt(a, "\x1b[{d}G", .{right_at + 1}));
            extra.pushSlice(r.items);
        }
    }
    var end_row = p.row;
    for ([_][]const u8{ status_line, msg }) |x| if (x.len > 0) {
        extra.pushSlice("\r\n");
        var w = Place{};
        putPrompt(&extra, &w, x);
        extra.pushSlice("\x1b[K");
        end_row += 1 + w.row;
    };
    if (below.len > 0) {
        extra.pushSlice("\r\n");
        extra.pushSlice(below);
        end_row += below_rows;
    }
    extra.pushSlice("\x1b[J");
    if (end_row > cursor.row) extra.pushSlice(fmt(a, "\x1b[{d}A", .{end_row - cursor.row}));
    extra.push('\r');
    if (cursor.col > 0) extra.pushSlice(fmt(a, "\x1b[{d}C", .{cursor.col}));

    var out = u.Vec(u8).init(a);
    const full = std.mem.concat(a, u8, &.{ o.items, "\x00", extra.items }) catch return;
    const old = drawn.items;
    const old_body = std.mem.indexOfScalar(u8, old, 0) orelse 0;
    if (drawn_ok and same(old, full)) return;
    // only what was typed at the end of the line
    if (drawn_ok and plain_end and row == cursor.row and body_len > old_body and old_body >= text_from and starts(o.items, old[0..old_body]) and
        drawn_end and status_line.len + msg.len + below.len == 0 and !drawn_below and p.col < right_at -| 1)
    {
        out.pushSlice(o.items[old_body..]);
    } else {
        if (row > 0) out.pushSlice(fmt(a, "\x1b[{d}A", .{row}));
        out.push('\r');
        out.pushSlice(o.items);
        out.pushSlice(extra.items);
    }
    row = cursor.row;
    drawn_below = status_line.len + msg.len + below.len > 0;
    drawn_end = plain_end;
    drawn.items.len = 0;
    drawn.pushSlice(full);
    drawn_ok = true;
    drawn_rows = end_row;
    write(out.items);
}
var drawn_end = false;
var drawn_below = false;
var drawn_rows: usize = 0;

/// Show a list under the line; `text` has \r\n between its rows.
pub fn showBelow(text: []const u8, n: usize) void {
    setOwned(&below, text);
    below_rows = n;
}
pub fn screenRows() usize {
    size();
    return rows;
}
pub fn screenCols() usize {
    size();
    return cols;
}
/// Rows the line itself takes.
pub fn lineRows() usize {
    const a = tmp();
    var o = u.Vec(u8).init(a);
    var p = Place{};
    putPrompt(&o, &p, prompt_text);
    var i: usize = 0;
    while (i < buf.items.len) {
        if (buf.items[i] == '\n') {
            p = .{ .row = p.row + 1 };
            i += 1;
            continue;
        }
        const ch = term.char(buf.items[i..]);
        step(&p, @max(ch.width, 1));
        i += ch.len;
    }
    return p.row + 1;
}
/// To the line below all of it, for output that is not the editor's.
pub fn leave() void {
    below.len = 0;
    setOwned(&status_line, "");
    setOwned(&msg, "");
    if (active > 0) refresh();
    if (row > 0 or drawn_ok) {
        const down = if (drawn_ok) lineRows() - 1 else row;
        if (down > row) write(fmt(tmp(), "\x1b[{d}B", .{down - row}));
        write("\r\n\x1b[J");
    }
    lost();
}

// ===================== input =====================
fn waitingBytes() usize {
    var n: c_int = 0;
    _ = linux.ioctl(tty, 0x541B, @intFromPtr(&n));
    return @intCast(@max(n, 0));
}
fn waiting(ms: i32) bool {
    if (queue.items.len > 0) return true;
    var pfd = [1]linux.pollfd{.{ .fd = tty, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&pfd, 1, ms);
    return u.ok(rc) and rc > 0;
}
pub fn unget(s: []const u8) void {
    var i = s.len;
    while (i > 0) {
        i -= 1;
        queue.push(s[i]);
    }
}
pub fn queued() ?u8 {
    if (queue.items.len == 0) return null;
    const b = queue.items[queue.items.len - 1];
    queue.pop();
    return b;
}
/// One byte from the keyboard; null: no more.
pub fn byte() ?u8 {
    const b = readByte() orelse return null;
    if (recording) recorded.push(b);
    return b;
}
fn readByte() ?u8 {
    if (queued()) |b| return b;
    replaying = false;
    if (!asking and !waiting(0)) refresh();
    while (true) {
        switch (S.jobsIdle()) {
            .sleep => if (!waitAll(-1)) continue,
            .ask_again => if (!waitAll(150)) continue,
            .report => {
                if (row > 0) write(fmt(tmp(), "\x1b[{d}A", .{row}));
                write("\r\x1b[J");
                S.jobsReport();
                lost();
                refresh();
                continue;
            },
        }
        if (queued()) |b| return b;
        var b: [1]u8 = undefined;
        const rc = linux.read(tty, &b, 1);
        if (u.errno(rc) == .INTR) continue;
        return if (u.ok(rc) and rc == 1) b[0] else null;
    }
}
fn waitAll(ms: i32) bool {
    const fds = C.watchedFiles();
    var pfds: [33]linux.pollfd = undefined;
    pfds[0] = .{ .fd = tty, .events = linux.POLL.IN, .revents = 0 };
    const n = @min(fds.len, pfds.len - 1);
    for (fds[0..n], pfds[1 .. n + 1]) |fd, *p| p.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    const rc = linux.poll(&pfds, n + 1, ms);
    if (!u.ok(rc)) {
        // a signal; the size may have changed
        S.runTraps();
        drawn_ok = false;
        refresh();
        return false;
    }
    if (pfds[0].revents != 0) return true;
    for (pfds[1 .. n + 1]) |p| if (p.revents != 0) {
        const trouble: []const u8 = if (p.revents & linux.POLL.IN != 0) "" else if (p.revents & linux.POLL.HUP != 0) "hup" else if (p.revents & linux.POLL.NVAL != 0) "nval" else "err";
        C.fileReady(p.fd, trouble);
        refresh();
        break; // it may have changed the list
    };
    return false;
}
fn timeout() i32 {
    return @intCast(std.math.clamp((S.parseInt(S.getVar("KEYTIMEOUT") orelse "40") orelse 40) * 10, 0, 60000));
}

var intr_key: u8 = 3; // of the terminal
const Got = union(enum) { bind: Bind, none, end };
/// Read keys until they stand for something in one of the maps.
fn readKeys(local: ?*Keymap, main: *Keymap) Got {
    const a = tmp();
    var seq = u.Vec(u8).init(a);
    var best: usize = 0;
    var found: ?Bind = null;
    while (true) {
        const b = byte() orelse return if (seq.items.len == 0) .end else .none;
        if (b == intr_key and b != 0) {
            // zsh gets a signal for it, whatever the maps say
            ending = .interrupt;
            return .none;
        }
        seq.push(b);
        const hit = (if (local) |m| m.get(seq.items) else null) orelse main.get(seq.items);
        if (hit) |x| {
            best = seq.items.len;
            found = x;
        }
        const more = (if (local) |m| m.longer(seq.items) else false) or main.longer(seq.items);
        if (!more) break;
        if (found != null and best == seq.items.len or b == 27 or seq.items[0] == 27) {
            // a longer one has to come soon
            if (!waiting(0)) {
                if (replaying and found != null) break;
                refresh();
            }
            if (!waiting(if (found != null) timeout() else @max(timeout(), 500))) break;
        }
    }
    if (found == null) {
        // an unknown sequence of a terminal goes away as a whole
        if (seq.items.len >= 2 and seq.items[0] == 27 and (seq.items[1] == '[' or seq.items[1] == 'O')) {
            var last = seq.items[seq.items.len - 1];
            while (!(seq.items.len > 2 and last >= 0x40 and last <= 0x7e) and waiting(20)) {
                last = byte() orelse break;
                seq.push(last);
            }
        }
        setOwned(&last_keys, seq.items);
        return .none;
    }
    if (seq.items.len > best) {
        unget(seq.items[best..]);
        if (recording) recorded.items.len -|= seq.items.len - best;
    }
    setOwned(&last_keys, seq.items[0..best]);
    return .{ .bind = found.? };
}
/// The character whose first byte was the key, as a whole.
fn wholeKey() []const u8 {
    if (last_keys.len == 0) return "";
    const lead = last_keys[last_keys.len - 1];
    if (lead < 0xC2) return last_keys[last_keys.len - 1 ..];
    const len = std.unicode.utf8ByteSequenceLength(lead) catch 1;
    const o = tmp().alloc(u8, len) catch return "";
    o[0] = lead;
    for (1..len) |k| {
        if (k == 1 and !waiting(100)) return o[0..1];
        o[k] = byte() orelse return o[0..k];
    }
    return o;
}
fn readChar() ?[]const u8 {
    const b = byte() orelse return null;
    setOwned(&last_keys, &.{b});
    return wholeKey();
}

// ===================== running widgets =====================
const Fn = *const fn (Args) u8;
fn nativeFn(name: []const u8) ?Fn {
    return table.get(name);
}
fn keepsSuffix(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, "delete") != null or std.mem.indexOf(u8, name, "kill") != null or std.mem.indexOf(u8, name, "complet") != null or std.mem.indexOf(u8, name, "self-insert") != null or std.mem.indexOf(u8, name, "argument") != null) return true;
    for ([_][]const u8{ "list-choices", "magic-space", "undefined-key", "redisplay", "reset-prompt", "beep", "expand-or-complete", "menu-select", "list-expand", "vi-cmd-mode", "auto-suffix-remove", "auto-suffix-retain", "clear-screen", "bracketed-paste", "yank" }) |x| if (same(x, name)) return true;
    return false;
}
/// Take away the suffix of a completion if the next key asks for it; `ch` null: a command.
fn endSuffix(ch: ?[]const u8) void {
    const n = suffix_len;
    if (n == 0) return;
    suffix_len = 0;
    if (suffix_func.len > 0) {
        const f = suffix_func;
        suffix_func = "";
        if (S.funcs.get(f)) |body| _ = inside(body, &.{ f, fmt(tmp(), "{d}", .{n}) });
        return;
    }
    const given = suffix_chars orelse S.getVar("ZLE_REMOVE_SUFFIX_CHARS") orelse " \t\n;&|";
    const hit = if (ch) |x| (std.mem.indexOf(u8, given, x) != null) != suffix_not else suffix_chars == null or suffix_any;
    if (hit and cs >= n) replace(cs - n, cs, "");
}

/// The parameters of a widget are local to it: global ones of the same name are out of sight.
const Hidden = struct {
    list: u.Vec(S.Named),
    fn begin() Hidden {
        var h = Hidden{ .list = u.Vec(S.Named).init(gpa) };
        for (params.keys()) |k| if (S.takeVar(k)) |x| h.list.push(x);
        return h;
    }
    fn end(h: *Hidden) void {
        for (h.list.items) |x| S.putVar(x);
        h.list.deinit();
    }
};
fn inside(body: anytype, argv: Args) u8 {
    var hidden = Hidden.begin();
    defer hidden.end();
    in_widget += 1;
    defer in_widget -= 1;
    return quietly(body, argv);
}
fn quietly(body: anytype, argv: Args) u8 {
    // what a function runs must not read the keys
    const old = linux.fcntl(0, linux.F.DUPFD_CLOEXEC, 10);
    const none = u.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (u.ok(none)) {
        _ = linux.dup2(@intCast(none), 0);
        _ = linux.close(@intCast(none));
    }
    defer if (u.ok(old)) {
        _ = linux.dup2(@intCast(old), 0);
        _ = linux.close(@intCast(old));
    };
    const saved = S.last_status;
    defer S.last_status = saved;
    const st = S.callFunction(body, argv);
    u.flush();
    return st;
}
/// zle -F: a function, which does not see the parameters of a widget, or with -w a widget.
pub fn callHandler(f: []const u8, argv: Args, widget: bool) void {
    if (widget) {
        _ = run(f, argv[1..]);
        return;
    }
    const w = in_widget;
    in_widget = 0;
    defer in_widget = w;
    if (S.funcs.get(f)) |body| _ = quietly(body, argv);
}
fn hook(name: []const u8, args: Args) void {
    const w = widgets.get(name) orelse return;
    if (w != .user) return;
    const body = S.funcs.get(w.user) orelse return;
    const outer = bound_widget;
    bound_widget = name;
    defer bound_widget = outer;
    _ = inside(body, std.mem.concat(tmp(), []const u8, &.{ &.{w.user}, args }) catch return);
}

/// Do what a widget does; its status.
fn run(name: []const u8, args: Args) u8 {
    const w = findWidget(name) orelse {
        setOwned(&status_line, fmt(tmp(), "No such widget `{s}'", .{name}));
        beep();
        return 1;
    };
    const plain = if (w == .native) w.native else name;
    if (suffix_len > 0 and w != .comp and !keepsSuffix(plain) and !starts(name, "zle-") and w != .user) endSuffix(if (same(plain, "accept-line")) "\n" else null);
    const outer_this = this_widget;
    this_widget = plain;
    defer this_widget = outer_this;
    switch (w) {
        .native => |n| {
            X.before(plain);
            return nativeFn(n).?(args);
        },
        .user => |f| {
            const body = S.funcs.get(f) orelse {
                setOwned(&status_line, fmt(tmp(), "No such shell function `{s}'", .{f}));
                beep();
                return 1;
            };
            const outer = bound_widget;
            bound_widget = name;
            defer bound_widget = outer;
            return inside(body, std.mem.concat(tmp(), []const u8, &.{ &.{f}, args }) catch return 1);
        },
        .comp => |x| {
            const outer = bound_widget;
            bound_widget = name;
            defer bound_widget = outer;
            return X.complete(x.as, x.func, args);
        },
    }
}
/// For the completion: call a function as if it were part of the widget.
pub fn callInside(body: anytype, argv: Args) u8 {
    return inside(body, argv);
}

fn noteChange() void {
    if (states.items.len == 0) {
        states.push(.{ .text = S.own(buf.items), .cs = cs, .after = cs, .no = change_no, .joined = false });
        state_at = 0;
        return;
    }
    if (same(states.items[state_at].text, buf.items)) {
        states.items[state_at].after = cs;
        return;
    }
    while (states.items.len > state_at + 1) {
        gpa.free(states.items[states.items.len - 1].text);
        states.pop();
    }
    change_no += 1;
    states.push(.{ .text = S.own(buf.items), .cs = states.items[state_at].after, .after = cs, .no = change_no, .joined = insertion and !insertion_first });
    insertion_first = false;
    state_at += 1;
}
fn toState(k: usize, back: bool) void {
    const from = state_at;
    state_at = k;
    const s = states.items[k];
    setText(s.text, if (back) states.items[@min(from, k + 1)].cs else s.after);
}

fn loop() void {
    ending = .no;
    while (ending == .no) {
        if (S.flow != .none) S.flow = .none;
        const local: ?*Keymap = if (region > 0 and inCommand()) maps.get("visual") else null;
        const got = readKeys(local, map);
        if (got == .end) {
            ending = .eof;
            break;
        }
        if (below.len > 0 and !X.keepsList()) {
            below.len = 0;
        }
        setOwned(&status_line, "");
        if (got == .none) {
            if (ending == .no) beep();
            continue;
        }
        switch (got.bind) {
            .text => |t| {
                unget(t);
                continue;
            },
            .widget => |w| if (buf.items.len == 0 and first_line and !in_vared and active == 1 and same(last_keys, "\x04")) {
                ending = .eof;
            } else step1(w),
        }
    }
}
/// One command from the keyboard, with all that goes with it.
fn step1(w: []const u8) void {
    kill_run -|= 1;
    prefix_flag = false;
    if (!same(w, "yank-pop") and !starts(w, "digit") and !starts(w, "neg-")) yanked = false;
    setOwned(&bound_widget_text, w);
    bound_widget = bound_widget_text;
    if (!same(w, "yank-pop")) pasted = false;
    const length = buf.items.len;
    if (this_change(w)) startChange();
    retval = run(w, &.{});
    if (region > 0 and !inVi() and buf.items.len != length) region = 0;
    if (ending == .no) {
        hook("zle-line-pre-redraw", &.{});
        // the cursor is on a character in command mode
        if (inCommand() and region == 0 and cs > bol(cs) and (cs == buf.items.len or buf.items[cs] == '\n')) cs = prev(cs);
    }
    noteChange();
    if (recording and !(insertion or !inCommand())) endChange();
    if (!prefix_flag) {
        mult = 1;
        have_mult = false;
        neg_only = false;
        if (!same(w, "vi-set-buffer")) register = null;
    }
    setOwned(&last_widget_text, w);
    last_widget = last_widget_text;
}
var bound_widget_text: []const u8 = "";
var last_widget_text: []const u8 = "";

fn this_change(w: []const u8) bool {
    if (!inCommand() or replaying or recording) return false;
    for ([_][]const u8{ "vi-add-eol", "vi-add-next", "vi-insert", "vi-insert-bol", "vi-open-line-above", "vi-open-line-below", "vi-substitute", "vi-change", "vi-change-eol", "vi-change-whole-line", "vi-delete", "vi-delete-char", "vi-backward-delete-char", "vi-kill-eol", "vi-put-after", "vi-put-before", "vi-replace", "vi-replace-chars", "vi-swap-case", "vi-join", "vi-indent", "vi-unindent", "vi-oper-swap-case", "vi-up-case", "vi-down-case" }) |x| if (same(x, w)) return true;
    return false;
}
fn startChange() void {
    recorded.items.len = 0;
    if (have_mult) recorded.pushSlice(fmt(tmp(), "{d}", .{mult}));
    recorded.pushSlice(last_keys);
    recording = true;
}
fn endChange() void {
    recording = false;
    setOwned(&change_keys, recorded.items);
}

// ===================== reading a line =====================
pub const Result = union(enum) { line: []const u8, interrupt, eof };
pub const Options = struct {
    prompt: []const u8 = "",
    right: []const u8 = "",
    initial: []const u8 = "",
    first: bool = true,
    before: []const u8 = "", // the lines of the command so far
    keymap: []const u8 = "main",
    vicmd: []const u8 = "vicmd",
    vared: bool = false,
};
var in_vared = false;
pub fn read(o: Options) Result {
    setup();
    const nested = active > 0;
    var saved: linux.termios = undefined;
    const outer_tty = tty;
    if (!nested) {
        const fd = linux.fcntl(0, linux.F.DUPFD_CLOEXEC, 10);
        if (!u.ok(fd)) return .eof;
        tty = @intCast(fd);
        _ = arena.reset(.{ .retain_with_limit = 1 << 18 });
    }
    defer if (!nested) {
        _ = linux.close(tty);
        tty = outer_tty;
    };
    if (!u.ok(linux.tcgetattr(tty, &saved))) return .eof;
    intr_key = saved.cc[@intFromEnum(linux.V.INTR)];
    var t = saved;
    t.iflag.IXON = false;
    t.iflag.ICRNL = false;
    t.iflag.INLCR = false;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.cc[@intFromEnum(linux.V.MIN)] = 1;
    t.cc[@intFromEnum(linux.V.TIME)] = 0;
    _ = linux.tcsetattr(tty, .DRAIN, &t);
    defer _ = linux.tcsetattr(tty, .DRAIN, &saved);

    const outer_buf = gpa.dupe(u8, buf.items) catch "";
    const outer = .{ cs, mark, region, map, map_name, prompt_text, right_text, hist, states, state_at, in_vared, first_line, prebuffer, prompt_fixed, ending };
    active += 1;
    in_vared = o.vared;
    prompt_fixed = o.vared;
    first_line = o.first;
    states = u.Vec(State).init(gpa);
    marks.items.len = 0;
    setOwned(&predisplay, "");
    setOwned(&postdisplay, "");
    prebuffer = o.before;
    prompt_text = o.prompt;
    right_text = o.right;
    right_set = S.getVar(if (o.first) "RPROMPT" else "RPROMPT2") != null;
    hold = @intFromBool(!o.first and !B.lastSkipped());
    hist = histEnd();
    if (!nested) edits.clearRetainingCapacity();
    vi_marks = @splat(null);
    region = 0;
    mark = 0;
    suffix_len = 0;
    overwrite = Z.opt(.overstrike);
    insertion = maps.get("main") == maps.get("viins");
    insertion_first = true;
    recording = false;
    below.len = 0;
    msg = "";
    status_line = "";
    match_on = false;
    pasted = false;
    mult = 1;
    have_mult = false;
    register = null;
    kill_run = 0;
    selectMap(if (maps.contains(o.keymap)) o.keymap else "main");
    setText(o.initial, o.initial.len);
    noteChange();
    change_no += 1;
    lost();
    X.reset();
    write(pasteMode(true));
    hook("zle-line-init", &.{});
    if (ending != .line or !in_init) ending = .no;
    hook("zle-line-pre-redraw", &.{});
    loop();
    const how = ending;
    if (how == .line) hook("zle-line-finish", &.{});
    below.len = 0;
    msg = "";
    status_line = "";
    region = 0;
    suffix_len = 0;
    pasted = false;
    match_on = false;
    cs = buf.items.len;
    if (Z.opt(.transientrprompt)) right_text = "";
    refresh();
    write(pasteMode(false));
    if (how == .interrupt or how == .line) write("\r\n");
    const text = S.own(buf.items);
    active -= 1;
    for (states.items) |s| gpa.free(s.text);
    states.deinit();
    marks.items.len = 0;
    buf.items.len = 0;
    buf.pushSlice(outer_buf);
    cs, mark, region, map, map_name, prompt_text, right_text, hist, states, state_at, in_vared, first_line, prebuffer, prompt_fixed, ending = outer;
    lost();
    return switch (how) {
        .line, .no => .{ .line = text },
        .eof => .eof,
        .interrupt => .interrupt,
    };
}
var in_init = false;

pub fn newPrompts() void {
    if (prompt_fixed) return;
    const a = tmp();
    prompt_text = a.dupe(u8, C.promptMarked(a, S.getVar(if (first_line) "PS1" else "PS2") orelse "")) catch "";
    right_text = a.dupe(u8, C.promptMarked(a, if (right_set) S.getVar(if (first_line) "RPROMPT" else "RPROMPT2") orelse "" else "")) catch "";
    drawn_ok = false;
}

fn selectMap(name: []const u8) void {
    map = maps.get(name) orelse return;
    map_name = if (same(name, "viins") and maps.get("main") == map) "main" else for ([_][]const u8{ "main", "vicmd", "emacs", "viins" }) |x| {
        if (same(x, name)) break x;
    } else S.own(name);
}
fn changeMap(name: []const u8) void {
    const old = map_name;
    selectMap(name);
    if (!same(old, map_name)) hook("zle-keymap-select", &.{old});
}

// ===================== the zle command =====================
pub fn zle(a: Allocator, name: []const u8, args0: Args) u8 {
    setup();
    const args = args0;
    if (args.len == 0) return @intFromBool(active == 0);
    if (args[0].len > 1 and args[0][0] == '-') {
        const rest = args[if (args.len > 1 and (same(args[1], "--") or same(args[1], "-"))) 2 else 1..];
        switch (args[0][1]) {
            'N' => {
                if (rest.len < 1) return C.warn(name, "not enough arguments for -N", .{});
                if (rest.len > 2) return C.warn(name, "too many arguments for -N", .{});
                define(rest[0], .{ .user = S.own(if (rest.len > 1) rest[1] else rest[0]) });
            },
            'C' => {
                if (rest.len < 3) return C.warn(name, "not enough arguments for -C", .{});
                const as = if (rest[1][0] == '.') rest[1][1..] else rest[1];
                if (!X.isCompleter(as)) return C.warn(name, "invalid widget `{s}'", .{rest[1]});
                define(rest[0], .{ .comp = .{ .as = S.own(as), .func = S.own(rest[2]) } });
            },
            'D' => {
                var st: u8 = 0;
                for (rest) |x| if (!widgets.remove(x)) {
                    st = C.warn(name, "no such widget `{s}'", .{x});
                };
                return st;
            },
            'A' => {
                if (rest.len < 2) return C.warn(name, "not enough arguments for -A", .{});
                define(rest[1], findWidget(rest[0]) orelse return C.warn(name, "no such widget `{s}'", .{rest[0]}));
            },
            'l' => return listWidgets(a, args),
            'F' => return C.watchCommand(name, rest),
            'M' => {
                if (in_widget == 0) return C.warn(name, "can only be called from widget function", .{});
                setOwned(&msg, std.mem.join(a, " ", rest) catch "");
            },
            'R' => {
                if (active == 0) return 1;
                var r = rest;
                var clear = same(args[0], "-Rc");
                if (r.len > 0 and same(r[0], "-c")) {
                    clear = true;
                    r = r[1..];
                }
                const old_status = status_line;
                if (r.len > 0) {
                    status_line = r[0];
                    if (r.len > 1) X.showWords(r[1..]) else if (clear) below.len = 0;
                } else if (clear) {
                    status_line = "";
                    below.len = 0;
                }
                refresh();
                if (r.len > 0) status_line = old_status;
            },
            'I' => {
                if (active == 0) return 1;
                leave();
                invalid = true;
            },
            'U' => {
                if (rest.len > 0) unget(rest[0]);
            },
            'K' => {
                if (in_widget == 0) return C.warn(name, "can only be called from widget function", .{});
                if (rest.len == 0 or !maps.contains(rest[0])) return C.warn(name, "no such keymap `{s}'", .{if (rest.len > 0) rest[0] else ""});
                changeMap(rest[0]);
            },
            'f', 'T' => {},
            else => return C.warn(name, "bad option: -{c}", .{args[0][1]}),
        }
        return 0;
    }
    if (active == 0) return C.warn(name, "widgets can only be called when ZLE is active", .{});
    // zle widget [-n num] [-N] [-K keymap] [-w] [-f flags] args
    var i: usize = 1;
    const outer = .{ mult, have_mult, map, map_name, bound_widget };
    var with_map = false;
    var as_widget = false;
    while (i < args.len and args[i].len > 0 and args[i][0] == '-') : (i += 1) {
        const ch = if (args[i].len > 1) args[i][1] else '-';
        if (ch == '-') {
            i += 1;
            break;
        }
        switch (ch) {
            'n', 'K', 'f' => {
                const v = if (args[i].len > 2) args[i][2..] else blk: {
                    i += 1;
                    if (i >= args.len) return C.warn(name, "number expected after -{c}", .{ch});
                    break :blk args[i];
                };
                if (ch == 'n') {
                    mult = S.parseInt(v) orelse 1;
                    have_mult = true;
                } else if (ch == 'K') {
                    selectMap(v);
                    with_map = true;
                }
            },
            'N' => {
                mult = 1;
                have_mult = false;
            },
            'w' => as_widget = true,
            else => break,
        }
    }
    if (as_widget) bound_widget = args[0];
    const old_buf = buf.items.len;
    _ = old_buf;
    const st = run(args[0], args[i..]);
    const kept_prefix = prefix_flag;
    if (!kept_prefix) {
        mult = outer[0];
        have_mult = outer[1];
    }
    bound_widget = outer[4];
    if (with_map) {
        map = outer[2];
        map_name = outer[3];
    }
    return st;
}
var invalid = false;
pub fn define(name: []const u8, w: Widget) void {
    if (name.len > 0 and name[0] == '.') return;
    const e = widgets.getOrPut(gpa, name) catch return;
    if (!e.found_existing) e.key_ptr.* = S.own(name);
    e.value_ptr.* = w;
    if (w == .native and same(w.native, name)) _ = widgets.remove(name);
}
fn listWidgets(a: Allocator, args: Args) u8 {
    var as_command = false;
    var all = false;
    var names = u.Vec([]const u8).init(a);
    for (args) |x| if (x.len > 1 and x[0] == '-') {
        if (std.mem.indexOfScalar(u8, x, 'L') != null) as_command = true;
        if (std.mem.indexOfScalar(u8, x, 'a') != null) all = true;
    } else names.push(x);
    if (names.items.len > 0) {
        for (names.items) |x| if (widgets.get(x) == null and !(all and findWidget(x) != null)) return 1;
        return 0;
    }
    for (widgetNames(a)) |x| {
        const w = widgets.get(x) orelse {
            if (all) u.outf("{s}\n", .{x});
            continue;
        };
        if (all) {
            u.outf("{s}\n", .{x});
            continue;
        }
        switch (w) {
            .native => {},
            .user => |f| if (as_command) {
                u.outf("zle -N {s}{s}{s}\n", .{ x, if (same(f, x)) "" else " ", if (same(f, x)) "" else f });
            } else if (same(f, x)) u.outf("{s}\n", .{x}) else u.outf("{s} ({s})\n", .{ x, f }),
            .comp => |k| if (as_command) u.outf("zle -C {s} .{s} {s}\n", .{ x, std.mem.trimStart(u8, k.as, "."), k.func }) else u.outf("{s} -C .{s} {s}\n", .{ x, std.mem.trimStart(u8, k.as, "."), k.func }),
        }
    }
    return 0;
}

// ===================== moving =====================
fn beep() void {
    if (active > 0 and Z.opt(.beep)) write("\x07");
}
fn fail() u8 {
    return 1;
}
fn reversed(back: Fn, args: Args) u8 {
    mult = -mult;
    defer mult = -mult;
    return back(args);
}
var in_operator = false; // a motion for d, c, y …
var whole_lines = false;
var inclusive = false;

fn viLimit() usize {
    // the last character of the line in command mode
    const e = eol(cs);
    return if (inCommand() and !in_operator and region == 0 and e > bol(cs)) prev(e) else e;
}
fn forwardChar(args: Args) u8 {
    if (mult < 0) return reversed(backwardChar, args);
    var n = mult;
    while (n > 0 and cs < buf.items.len) : (n -= 1) cs = next(cs);
    return 0;
}
fn backwardChar(args: Args) u8 {
    if (mult < 0) return reversed(forwardChar, args);
    var n = mult;
    while (n > 0 and cs > 0) : (n -= 1) cs = prev(cs);
    return 0;
}
fn viForwardChar(args: Args) u8 {
    if (mult < 0) return reversed(viBackwardChar, args);
    const lim = viLimit();
    if (cs >= lim) return 1;
    var n = mult;
    while (n > 0 and cs < lim) : (n -= 1) cs = next(cs);
    return 0;
}
fn viBackwardChar(args: Args) u8 {
    if (mult < 0) return reversed(viForwardChar, args);
    const lim = bol(cs);
    if (cs == lim) return 1;
    var n = mult;
    while (n > 0 and cs > lim) : (n -= 1) cs = prev(cs);
    return 0;
}
fn beginningOfLine(args: Args) u8 {
    if (mult < 0) return reversed(endOfLine, args);
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (cs == 0) return 0;
        if (buf.items[cs - 1] == '\n') {
            // already there: the line before
            cs -= 1;
            if (cs == 0) return 0;
        }
        cs = bol(cs);
    }
    return 0;
}
fn endOfLine(args: Args) u8 {
    if (mult < 0) return reversed(beginningOfLine, args);
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (cs >= buf.items.len) return 0;
        if (buf.items[cs] == '\n') cs += 1;
        cs = eol(cs);
    }
    return 0;
}
fn viBeginningOfLine(_: Args) u8 {
    cs = bol(cs);
    return 0;
}
fn viEndOfLine(_: Args) u8 {
    var n = mult;
    while (n > 1) : (n -= 1) {
        if (eol(cs) == buf.items.len) return 1;
        cs = eol(cs) + 1;
    }
    cs = eol(cs);
    col_wanted = std.math.maxInt(usize);
    return 0;
}
fn viFirstNonBlank(_: Args) u8 {
    cs = bol(cs);
    const e = eol(cs);
    while (cs < e and blankAt(cs)) cs = next(cs);
    return 0;
}
fn viDigitOrBeginning(args: Args) u8 {
    if (have_mult and starts(last_widget, "digit-argument")) return digitArgument(args);
    return viBeginningOfLine(args);
}
fn viGotoColumn(_: Args) u8 {
    const e = eol(cs);
    var p = bol(cs);
    if (mult < 0) return 1;
    var n = mult;
    while (n > 1 and p < e) : (n -= 1) p = next(p);
    cs = p;
    return 0;
}
fn forwardWord(args: Args) u8 {
    if (mult < 0) return reversed(backwardWord, args);
    var n = mult;
    while (n > 0) : (n -= 1) {
        while (cs < buf.items.len and isWord(cs)) cs = next(cs);
        while (cs < buf.items.len and !isWord(cs)) cs = next(cs);
    }
    return 0;
}
fn emacsForwardWord(args: Args) u8 {
    if (mult < 0) return reversed(backwardWord, args);
    var n = mult;
    while (n > 0) : (n -= 1) cs = wordEnd(cs);
    return 0;
}
fn backwardWord(args: Args) u8 {
    if (mult < 0) return reversed(forwardWord, args);
    var n = mult;
    while (n > 0) : (n -= 1) cs = wordLeft(cs);
    return 0;
}
fn kind(at: usize, big: bool) u8 {
    const k = viClass(at);
    return if (big and k > 0) 1 else k;
}
fn viWords(big: bool) u8 {
    var n = mult;
    const t = buf.items;
    while (n > 0) : (n -= 1) {
        if (cs >= t.len) return 1;
        const k = kind(cs, big);
        while (cs < t.len and kind(cs, big) == k and k > 0) cs = next(cs);
        if (in_operator and n == 1 and changing) return 0;
        var lines: usize = 0;
        while (cs < t.len and blankAt(cs)) {
            if (t[cs] == '\n') {
                lines += 1;
                if (lines > 1 or in_operator and n == 1) break;
            }
            cs = next(cs);
        }
    }
    return 0;
}
fn viForwardWord(args: Args) u8 {
    return if (mult < 0) reversed(viBackwardWord, args) else viWords(false);
}
fn viForwardBlankWord(args: Args) u8 {
    return if (mult < 0) reversed(viBackwardBlankWord, args) else viWords(true);
}
fn viWordEnds(big: bool) u8 {
    var n = mult;
    const t = buf.items;
    if (t.len == 0) return 1;
    while (n > 0) : (n -= 1) {
        var p = next(cs);
        while (p < t.len and blankAt(p)) p = next(p);
        if (p >= t.len) {
            cs = prev(t.len);
            break;
        }
        const k = kind(p, big);
        while (next(p) < t.len and kind(next(p), big) == k) p = next(p);
        cs = p;
    }
    inclusive = true;
    return 0;
}
fn viForwardWordEnd(args: Args) u8 {
    return if (mult < 0) reversed(viBackwardWordEnd, args) else viWordEnds(false);
}
fn viForwardBlankWordEnd(args: Args) u8 {
    return if (mult < 0) reversed(viBackwardBlankWordEnd, args) else viWordEnds(true);
}
fn viWordsBack(big: bool) u8 {
    var n = mult;
    if (cs == 0) return 1;
    while (n > 0) : (n -= 1) {
        while (cs > 0 and blankAt(prev(cs))) cs = prev(cs);
        if (cs == 0) break;
        const k = kind(prev(cs), big);
        while (cs > 0 and kind(prev(cs), big) == k) cs = prev(cs);
    }
    return 0;
}
fn viBackwardWord(args: Args) u8 {
    return if (mult < 0) reversed(viForwardWord, args) else viWordsBack(false);
}
fn viBackwardBlankWord(args: Args) u8 {
    return if (mult < 0) reversed(viForwardBlankWord, args) else viWordsBack(true);
}
fn viEndsBack(big: bool) u8 {
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (cs == 0) return 1;
        if (cs < buf.items.len) {
            const k = kind(cs, big);
            while (cs > 0 and k > 0 and kind(cs, big) == k) cs = prev(cs);
        } else cs = prev(cs);
        while (cs > 0 and blankAt(cs)) cs = prev(cs);
    }
    inclusive = true;
    return 0;
}
fn viBackwardWordEnd(args: Args) u8 {
    return if (mult < 0) reversed(viForwardWordEnd, args) else viEndsBack(false);
}
fn viBackwardBlankWordEnd(args: Args) u8 {
    return if (mult < 0) reversed(viForwardBlankWordEnd, args) else viEndsBack(true);
}
fn viMatchBracket(_: Args) u8 {
    const pairs = "()[]{}";
    var p = cs;
    const e = eol(cs);
    while (p < e and std.mem.indexOfScalar(u8, pairs, buf.items[p]) == null) p = next(p);
    if (p >= e) return 1;
    const k = std.mem.indexOfScalar(u8, pairs, buf.items[p]).?;
    const me = pairs[k];
    const other = pairs[k ^ 1];
    var depth: usize = 0;
    var i = p;
    while (true) {
        if (buf.items[i] == me) depth += 1 else if (buf.items[i] == other) {
            depth -= 1;
            if (depth == 0) break;
        }
        if (k & 1 == 0) {
            i += 1;
            if (i >= buf.items.len) return 1;
        } else {
            if (i == 0) return 1;
            i -= 1;
        }
    }
    cs = i;
    inclusive = true;
    return 0;
}
fn findChar(back: bool, skip: bool) u8 {
    const ch = readChar() orelse return 1;
    if (ch[0] == 27) return 1;
    vi_find = .{ .ch = S.own(ch), .back = back, .skip = skip };
    return repeatFind(false);
}
fn repeatFind(other: bool) u8 {
    if (vi_find.ch.len == 0) return 1;
    var n = mult;
    var back = vi_find.back != other;
    if (n < 0) {
        n = -n;
        back = !back;
    }
    var p = cs;
    const lo = bol(cs);
    const hi = eol(cs);
    if (back) {
        if (vi_find.skip and p > lo and starts(buf.items[prev(p)..], vi_find.ch) and this_repeat) p = prev(p);
        while (n > 0) : (n -= 1) {
            while (true) {
                if (p <= lo) return 1;
                p = prev(p);
                if (starts(buf.items[p..], vi_find.ch)) break;
            }
        }
        cs = if (vi_find.skip) next(p) else p;
    } else {
        if (vi_find.skip and next(p) < hi and starts(buf.items[next(p)..], vi_find.ch) and this_repeat) p = next(p);
        while (n > 0) : (n -= 1) {
            while (true) {
                p = next(p);
                if (p >= hi) return 1;
                if (starts(buf.items[p..], vi_find.ch)) break;
            }
        }
        cs = if (vi_find.skip) prev(p) else p;
        inclusive = true;
    }
    return 0;
}
var this_repeat = false;
fn viFindNext(_: Args) u8 {
    return findChar(false, false);
}
fn viFindNextSkip(_: Args) u8 {
    return findChar(false, true);
}
fn viFindPrev(_: Args) u8 {
    return findChar(true, false);
}
fn viFindPrevSkip(_: Args) u8 {
    return findChar(true, true);
}
fn viRepeatFind(_: Args) u8 {
    this_repeat = true;
    defer this_repeat = false;
    return repeatFind(false);
}
fn viRevRepeatFind(_: Args) u8 {
    this_repeat = true;
    defer this_repeat = false;
    return repeatFind(true);
}
fn markIndex(ch: u8) ?usize {
    return if (ch >= 'a' and ch <= 'z') ch - 'a' else if (ch == '\'' or ch == '`') 26 else null;
}
fn viSetMark(_: Args) u8 {
    const ch = readChar() orelse return 1;
    vi_marks[markIndex(ch[0]) orelse return 1] = .{ .at = cs, .hist = hist };
    return 0;
}
fn viGotoMark(_: Args) u8 {
    const ch = readChar() orelse return 1;
    const m = vi_marks[markIndex(ch[0]) orelse return 1] orelse return 1;
    const here = .{ cs, hist };
    if (m.hist != hist) goHist(m.hist);
    cs = @min(m.at, buf.items.len);
    vi_marks[26] = .{ .at = here[0], .hist = here[1] };
    return 0;
}
fn viGotoMarkLine(args: Args) u8 {
    whole_lines = true;
    return if (viGotoMark(args) == 0) viFirstNonBlank(args) else 1;
}

var col_wanted: usize = 0;
fn columnFor(up_or_down: []const u8) usize {
    _ = up_or_down;
    // moving on up and down keeps the column of the start
    if (!vertical(last_widget)) if (col_wanted != std.math.maxInt(usize) or !same(last_widget, "vi-end-of-line")) {
        col_wanted = @intCast(chars(buf.items[bol(cs)..cs]));
    };
    return col_wanted;
}
fn vertical(w: []const u8) bool {
    return std.mem.indexOf(u8, w, "up-line") != null or std.mem.indexOf(u8, w, "down-line") != null;
}
fn toColumn(from: usize, col: usize) void {
    const e = eol(from);
    var p = from;
    var k = col;
    while (k > 0 and p < e) : (k -= 1) p = next(p);
    cs = p;
}
/// Lines up; how many were too many.
fn linesUp(n0: i64) i64 {
    var n = n0;
    const col = columnFor("");
    while (n > 0) : (n -= 1) {
        const b = bol(cs);
        if (b == 0) return n;
        toColumn(bol(b - 1), col);
    }
    return n;
}
fn linesDown(n0: i64) i64 {
    var n = n0;
    const col = columnFor("");
    while (n > 0) : (n -= 1) {
        const e = eol(cs);
        if (e == buf.items.len) return n;
        toColumn(e + 1, col);
    }
    return n;
}
fn upLine(args: Args) u8 {
    if (mult < 0) return reversed(downLine, args);
    whole_lines = true;
    return @intFromBool(linesUp(mult) != 0);
}
fn downLine(args: Args) u8 {
    if (mult < 0) return reversed(upLine, args);
    whole_lines = true;
    return @intFromBool(linesDown(mult) != 0);
}

// ===================== history =====================
var hold: usize = 0; // the command being typed is in the list already
fn histEnd() usize {
    return B.historyLen() - @min(hold, B.historyLen());
}
fn histNumber(i: usize) i64 {
    return @as(i64, @intCast(B.historyNext())) - @as(i64, @intCast(histEnd())) + @as(i64, @intCast(i));
}
fn histText(i: usize) []const u8 {
    if (edits.get(i)) |t| return t;
    return if (i < histEnd()) B.historyText(i) else "";
}
fn saveEdit() void {
    if (hist < histEnd() and same(buf.items, B.historyText(hist)) and !edits.contains(hist)) return;
    const e = edits.getOrPut(gpa, hist) catch return;
    e.value_ptr.* = S.own(buf.items);
}
fn goHist(i: usize) void {
    if (i > histEnd()) return;
    saveEdit();
    hist = i;
    const t = histText(i);
    setText(t, t.len);
}
fn upHistory(args: Args) u8 {
    if (mult < 0) return reversed(downHistory, args);
    const n: usize = @intCast(mult);
    if (hist < n) {
        if (Z.opt(.histbeep)) beep();
        if (hist > 0) goHist(0);
        return 1;
    }
    goHist(hist - n);
    if (inCommand()) _ = viFirstNonBlank(args);
    return 0;
}
fn downHistory(args: Args) u8 {
    if (mult < 0) return reversed(upHistory, args);
    const n: usize = @intCast(mult);
    if (hist + n > histEnd()) {
        if (Z.opt(.histbeep)) beep();
        return 1;
    }
    goHist(hist + n);
    if (inCommand()) _ = viFirstNonBlank(args);
    return 0;
}
fn upLineOrHistory(args: Args) u8 {
    if (mult < 0) return reversed(downLineOrHistory, args);
    whole_lines = true;
    const old = cs;
    const left = linesUp(mult);
    if (left == 0) return 0;
    cs = old;
    if (in_operator) return 1;
    const m = mult;
    mult = left;
    defer mult = m;
    return upHistory(args);
}
fn downLineOrHistory(args: Args) u8 {
    if (mult < 0) return reversed(upLineOrHistory, args);
    whole_lines = true;
    const old = cs;
    const left = linesDown(mult);
    if (left == 0) return 0;
    cs = old;
    if (in_operator) return 1;
    const m = mult;
    mult = left;
    defer mult = m;
    return downHistory(args);
}
fn viUpLineOrHistory(args: Args) u8 {
    const st = upLineOrHistory(args);
    _ = viFirstNonBlank(args);
    return st;
}
fn viDownLineOrHistory(args: Args) u8 {
    const st = downLineOrHistory(args);
    _ = viFirstNonBlank(args);
    return st;
}
fn upLineOrSearch(args: Args) u8 {
    if (mult < 0) return reversed(downLineOrSearch, args);
    const old = cs;
    if (linesUp(mult) == 0) return 0;
    cs = old;
    return historySearch(true, false, args);
}
fn downLineOrSearch(args: Args) u8 {
    if (mult < 0) return reversed(upLineOrSearch, args);
    const old = cs;
    if (linesDown(mult) == 0) return 0;
    cs = old;
    return historySearch(false, false, args);
}
var search_head: []const u8 = "";
/// Lines that begin like this one: up to the cursor, or the first word.
fn historySearch(back0: bool, to_cursor: bool, args: Args) u8 {
    var back = back0;
    var n = mult;
    if (n < 0) {
        n = -n;
        back = !back;
    }
    const at = cs;
    var head: []const u8 = undefined;
    if (args.len > 0) head = args[0] else if (to_cursor) {
        head = tmp().dupe(u8, buf.items[0..cs]) catch return 1;
    } else {
        const going = same(last_widget, "history-search-backward") or same(last_widget, "history-search-forward") or std.mem.endsWith(u8, last_widget, "line-or-search");
        if (!going) {
            var e: usize = 0;
            while (e < buf.items.len and !blankAt(e)) e += 1;
            while (e < buf.items.len and blankAt(e)) e += 1;
            if (e > cs) e = @max(cs, @min(e, std.mem.indexOfAny(u8, buf.items, " \t\n") orelse buf.items.len));
            setOwned(&search_head, buf.items[0..e]);
        }
        head = search_head;
    }
    var i = hist;
    while (n > 0) : (n -= 1) while (true) {
        if (back) {
            if (i == 0) return 1;
            i -= 1;
        } else {
            if (i >= histEnd()) return 1;
            i += 1;
        }
        const t = histText(i);
        if (starts(t, head) and !same(t, buf.items) and (t.len > head.len or i == histEnd() or !to_cursor)) break;
    };
    goHist(i);
    if (to_cursor and args.len == 0) cs = @min(at, buf.items.len);
    return 0;
}
fn historySearchBackward(args: Args) u8 {
    return historySearch(true, false, args);
}
fn historySearchForward(args: Args) u8 {
    return historySearch(false, false, args);
}
fn beginningSearchBackward(args: Args) u8 {
    return historySearch(true, true, args);
}
fn beginningSearchForward(args: Args) u8 {
    return historySearch(false, true, args);
}
/// As the function history-search-end of zsh: the cursor goes to the end of the line, and the
/// next search still looks for what was before it at first.
fn beginningSearchEnd(back: bool, args: Args) u8 {
    const at = cs;
    const old = mark;
    if (starts(last_widget, "history-beginning-search-") and std.mem.endsWith(u8, last_widget, "-end")) cs = @min(mark, buf.items.len) else mark = cs;
    if (historySearch(back, true, args) == 0) {
        const m = mult;
        mult = 1;
        defer mult = m;
        return endOfLine(&.{});
    }
    cs = at;
    mark = old;
    return 1;
}
fn beginningSearchBackwardEnd(args: Args) u8 {
    return beginningSearchEnd(true, args);
}
fn beginningSearchForwardEnd(args: Args) u8 {
    return beginningSearchEnd(false, args);
}
fn beginningOfHistory(_: Args) u8 {
    if (histEnd() == 0) return 1;
    goHist(0);
    return 0;
}
fn endOfHistory(_: Args) u8 {
    goHist(histEnd());
    return 0;
}
fn beginningOfBuffer(args: Args) u8 {
    whole_lines = true;
    if (bol(cs) > 0) {
        cs = 0;
        return 0;
    }
    return if (in_operator) 0 else beginningOfHistory(args);
}
fn endOfBuffer(args: Args) u8 {
    whole_lines = true;
    if (eol(cs) < buf.items.len) {
        cs = buf.items.len;
        return 0;
    }
    return if (in_operator) 0 else endOfHistory(args);
}
fn beginningOfLineHist(args: Args) u8 {
    if (cs > 0) return beginningOfLine(args);
    const st = upLineOrHistory(args);
    cs = bol(cs);
    return st;
}
fn endOfLineHist(args: Args) u8 {
    if (cs < buf.items.len) return endOfLine(args);
    const st = downLineOrHistory(args);
    cs = eol(cs);
    return st;
}
fn viFetchHistory(args: Args) u8 {
    whole_lines = true;
    if (in_operator or std.mem.indexOfScalar(u8, buf.items, '\n') != null and hist == histEnd()) {
        if (!have_mult) {
            cs = bol(buf.items.len);
            return 0;
        }
        var n = mult;
        cs = 0;
        while (n > 1 and eol(cs) < buf.items.len) : (n -= 1) cs = eol(cs) + 1;
        return 0;
    }
    if (!have_mult) return endOfHistory(args);
    const i = mult - histNumber(0);
    if (i < 0 or i > histEnd()) return 1;
    goHist(@intCast(i));
    return 0;
}
fn inferNextHistory(_: Args) u8 {
    var i = histEnd();
    while (i > 0) {
        i -= 1;
        if (same(B.historyText(i), buf.items) and i + 1 < histEnd()) {
            goHist(i + 1);
            return 0;
        }
    }
    return 1;
}
fn wordsOf(s: []const u8) Args {
    return Z.lexWords(tmp(), s);
}
var last_word: struct { back: usize = 0, text: []const u8 = "", word: i64 = -1 } = .{};
fn insertLastWord(args: Args) u8 {
    // [back [word [step]]]
    const again = last_word.text.len > 0 and std.mem.endsWith(u8, buf.items[0..cs], last_word.text);
    if (!again) last_word = .{};
    const step_: i64 = if (args.len > 0) S.parseInt(args[0]) orelse -1 else -1;
    var back: i64 = @intCast(last_word.back);
    back -= step_;
    if (step_ == 0 and back == 0) back = 1;
    while (back > 0) : (back += if (step_ > 0) -1 else 1) {
        if (back > histEnd()) {
            if (Z.opt(.histbeep)) beep();
            return 1;
        }
        const list_ = wordsOf(B.historyText(histEnd() - @as(usize, @intCast(back))));
        const want: i64 = if (args.len > 1) S.parseInt(args[1]) orelse -1 else if (have_mult) (if (mult > 0) -mult else -mult) else last_word.word;
        const k = if (want < 0) @as(i64, @intCast(list_.len)) + want else want;
        if (k < 0 or k >= list_.len) {
            if (step_ == 0 or args.len > 1) return 1;
            continue;
        }
        if (again) {
            replace(cs - last_word.text.len, cs, "");
        }
        const w = list_[@intCast(k)];
        insert(w);
        last_word = .{ .back = @intCast(back), .text = S.own(w), .word = want };
        return 0;
    }
    return 1;
}

// ----- searching with the text typed under the line
fn find(text: []const u8, back: bool, from_hist: usize, from_pos: ?usize, pattern: bool) ?struct { hist: usize, at: usize, len: usize } {
    var i = from_hist;
    var pos = from_pos;
    while (true) {
        const t = histText(i);
        if (pattern) {
            const hit = G.search(tmp(), text, t, pos orelse 0);
            if (hit) |h| return .{ .hist = i, .at = h[0], .len = h[1] - h[0] };
        } else if (back) {
            const end = if (pos) |p| @min(t.len, p + text.len) else t.len;
            if (std.mem.lastIndexOf(u8, t[0..end], text)) |k| return .{ .hist = i, .at = k, .len = text.len };
        } else if (std.mem.indexOfPos(u8, t, @min(pos orelse 0, t.len), text)) |k| return .{ .hist = i, .at = k, .len = text.len };
        if (back) {
            if (i == 0) return null;
            i -= 1;
        } else {
            if (i >= histEnd()) return null;
            i += 1;
        }
        // the same line again is no news
        while (same(histText(i), t)) {
            if (back) {
                if (i == 0) return null;
                i -= 1;
            } else {
                if (i >= histEnd()) return null;
                i += 1;
            }
        }
        pos = null;
    }
}
fn isearch(back0: bool, pattern: bool, args: Args) u8 {
    var back = back0 != (mult < 0);
    const old = .{ hist, cs, S.own(buf.items) };
    var text = u.Vec(u8).init(tmp());
    const Step = struct { len: usize, hist: usize, at: usize, bad: bool, back: bool, from: usize, to: usize };
    var trail = u.Vec(Step).init(tmp());
    var bad = false;
    const outer = .{ map, map_name };
    defer {
        map, map_name = outer;
        match_on = false;
    }
    if (args.len > 0) unget(args[0]);
    hook("zle-isearch-update", &.{});
    var st: u8 = 0;
    const im = maps.get("isearch").?;
    while (true) {
        setOwned(&status_line, fmt(tmp(), "{s}{s}-i-search: {s}_", .{ if (bad) "failing " else "", if (back) "bck" else "fwd", C.visible(tmp(), text.items) }));
        const got = readKeys(im, map);
        if (got == .end) {
            ending = .eof;
            break;
        }
        if (got == .none and ending == .no) {
            beep();
            continue;
        }
        if (got != .none and got.bind == .text) {
            unget(got.bind.text);
            continue;
        }
        // Ctrl-C ends the search only
        const w0 = if (got == .none) "send-break" else got.bind.widget;
        if (got == .none) ending = .no;
        const w = if (w0.len > 1 and w0[0] == '.') w0[1..] else w0;
        const here = Step{ .len = text.items.len, .hist = hist, .at = cs, .bad = bad, .back = back, .from = match_from, .to = match_to };
        var from: ?usize = null;
        if (same(w, "self-insert") or same(w, "self-insert-unmeta") or same(w, "magic-space")) {
            trail.push(here);
            text.pushSlice(wholeKey());
            from = if (match_on) match_from else cs;
        } else if (same(w, "quoted-insert") or same(w, "vi-quoted-insert")) {
            trail.push(here);
            text.pushSlice(readChar() orelse "");
            from = if (match_on) match_from else cs;
        } else if (same(w, "bracketed-paste")) {
            trail.push(here);
            text.pushSlice(readPaste());
            from = if (match_on) match_from else cs;
        } else if (std.mem.endsWith(u8, w, "backward-delete-char")) {
            if (trail.items.len == 0) {
                beep();
                continue;
            }
            const s = trail.items[trail.items.len - 1];
            trail.pop();
            text.items.len = s.len;
            goHist(s.hist);
            cs = s.at;
            bad = s.bad;
            back = s.back;
            match_from = s.from;
            match_to = s.to;
            match_on = s.len > 0;
            hook("zle-isearch-update", &.{});
            continue;
        } else if (starts(w, "history-incremental-") or same(w, "vi-repeat-search") or same(w, "vi-rev-repeat-search")) {
            trail.push(here);
            if (starts(w, "history-i")) back = std.mem.endsWith(u8, w, "backward") else if (same(w, "vi-rev-repeat-search")) back = !back;
            if (text.items.len == 0) {
                text.pushSlice(search_text);
                from = cs;
            } else {
                from = if (back) (if (match_from > 0) prev(match_from) else null) else next(match_from);
                if (back and match_from == 0) {
                    // nothing before it in this line
                    if (hist == 0) {
                        bad = true;
                        beep();
                        continue;
                    }
                    if (seek(text.items, back, hist - 1, null, pattern)) bad = false else {
                        bad = true;
                        beep();
                    }
                    hook("zle-isearch-update", &.{});
                    continue;
                }
            }
        } else if (same(w, "accept-search")) {
            break;
        } else if (same(w, "send-break")) {
            setOwned(&aborted_search, text.items);
            hist, cs, const txt = old;
            setText(txt, cs);
            cs = old[1];
            st = 1;
            break;
        } else if (same(w, "vi-cmd-mode")) {
            match_on = false;
            map, map_name = outer;
            if (!same(map_name, "vicmd") and inVi()) unget(last_keys);
            break;
        } else if (same(w, "redisplay") or same(w, "clear-screen")) {
            if (same(w, "clear-screen")) _ = clearScreen(&.{}) else lost();
            continue;
        } else {
            unget(last_keys);
            break;
        }
        if (text.items.len > 0) {
            if (seek(text.items, back, hist, from, pattern)) bad = false else {
                if (!bad) beep();
                bad = true;
                match_on = false;
            }
        }
        hook("zle-isearch-update", &.{});
    }
    if (text.items.len > 0) setOwned(&search_text, text.items);
    search_back = back;
    setOwned(&status_line, "");
    hook("zle-isearch-exit", &.{});
    return st;
}
fn seek(text: []const u8, back: bool, h: usize, from: ?usize, pattern: bool) bool {
    saveEdit();
    const f = find(text, back, h, from, pattern) orelse return false;
    if (f.hist != hist) goHist(f.hist);
    match_from = f.at;
    match_to = f.at + f.len;
    match_on = true;
    cs = if (back) f.at else f.at + f.len;
    return true;
}
fn isearchBack(args: Args) u8 {
    return isearch(true, false, args);
}
fn isearchForward(args: Args) u8 {
    return isearch(false, false, args);
}
fn isearchPatternBack(args: Args) u8 {
    return isearch(true, true, args);
}
fn isearchPatternForward(args: Args) u8 {
    return isearch(false, true, args);
}
/// A line of text typed below: / and ? of vi, execute-named-cmd.
fn ask(lead: []const u8, complete: ?*const fn (*u.Vec(u8)) void) ?[]const u8 {
    var text = u.Vec(u8).init(tmp());
    const cmd = maps.get("command") orelse map;
    const base = maps.get(if (inVi()) "viins" else "emacs") orelse map;
    defer {
        setOwned(&status_line, "");
        below.len = 0;
    }
    while (true) {
        setOwned(&status_line, fmt(tmp(), "{s}{s}_", .{ lead, C.visible(tmp(), text.items) }));
        const got = readKeys(cmd, base);
        if (got == .end) {
            ending = .eof;
            return null;
        }
        if (got == .none) {
            if (ending == .no) continue;
            if (complete != null) ending = .no;
            return null;
        }
        if (got.bind != .widget) continue;
        const w = got.bind.widget;
        below.len = 0;
        if (same(w, "accept-line") or same(w, "vi-cmd-mode")) return text.items;
        if (same(w, "send-break")) return null;
        if (std.mem.endsWith(u8, w, "backward-delete-char")) {
            if (text.items.len == 0) return null;
            while (text.items.len > 0) {
                const ch = text.items[text.items.len - 1];
                text.pop();
                if (ch & 0xC0 != 0x80) break;
            }
        } else if (std.mem.endsWith(u8, w, "backward-kill-word")) {
            const t = std.mem.trimEnd(u8, text.items, " ");
            text.items.len = if (std.mem.lastIndexOfAny(u8, t, " -")) |k| k else 0;
        } else if (std.mem.endsWith(u8, w, "kill-whole-line") or same(w, "vi-kill-line") or same(w, "backward-kill-line")) {
            text.items.len = 0;
        } else if (complete != null and (std.mem.indexOf(u8, w, "complete") != null or same(w, "list-choices") or same(w, "delete-char-or-list"))) {
            complete.?(&text);
        } else if (starts(w, "self-insert") or same(w, "magic-space")) {
            const ch = wholeKey();
            if (complete != null and same(ch, " ")) complete.?(&text) else text.pushSlice(ch);
        } else if (same(w, "quoted-insert") or same(w, "vi-quoted-insert")) text.pushSlice(readChar() orelse "") else beep();
    }
}
fn viSearch(back: bool) u8 {
    const t = ask(if (back) "?" else "/", null) orelse return 1;
    if (t.len > 0) setOwned(&search_text, t);
    search_back = back;
    return viSearchAgain(back);
}
fn viSearchAgain(back0: bool) u8 {
    var back = back0;
    if (search_text.len == 0) return 1;
    var n = mult;
    if (n < 0) {
        n = -n;
        back = !back;
    }
    const anchored = search_text[0] == '^';
    const text = search_text[@intFromBool(anchored)..];
    var i = hist;
    while (n > 0) : (n -= 1) while (true) {
        if (back) {
            if (i == 0) return 1;
            i -= 1;
        } else {
            if (i >= histEnd()) return 1;
            i += 1;
        }
        const t = histText(i);
        if (if (anchored) starts(t, text) else std.mem.indexOf(u8, t, text) != null) break;
    };
    goHist(i);
    cs = 0;
    return 0;
}
fn viSearchBackward(_: Args) u8 {
    return viSearch(true);
}
fn viSearchForward(_: Args) u8 {
    return viSearch(false);
}
fn viRepeatSearch(_: Args) u8 {
    return viSearchAgain(search_back);
}
fn viRevRepeatSearch(_: Args) u8 {
    return viSearchAgain(!search_back);
}

// ===================== numbers =====================
fn digitArgument(_: Args) u8 {
    prefix_flag = true;
    const ch = last_keys[last_keys.len - 1] & 0x7f;
    if (!std.ascii.isDigit(ch)) return 1;
    const d: i64 = ch - '0';
    const going = have_mult and (starts(last_widget, "digit-") or starts(last_widget, "neg-") or same(last_widget, "vi-digit-or-beginning-of-line"));
    if (!going or neg_only) {
        mult = if (neg_only) -d else d;
    } else mult = std.math.clamp(mult * 10 + if (mult < 0) -d else d, -999999, 999999);
    neg_only = false;
    have_mult = true;
    return 0;
}
fn negArgument(_: Args) u8 {
    prefix_flag = true;
    mult = -1;
    have_mult = true;
    neg_only = true;
    return 0;
}
fn universalArgument(args: Args) u8 {
    prefix_flag = true;
    if (args.len > 0) {
        mult = S.parseInt(args[0]) orelse 1;
    } else {
        var n: i64 = 0;
        var any = false;
        var minus = false;
        while (byte()) |b| {
            if (b == '-' and !any and !minus) minus = true else if (std.ascii.isDigit(b)) {
                any = true;
                n = @min(n * 10 + b - '0', 999999);
            } else {
                unget(&.{b});
                break;
            }
        }
        mult = if (any) n else if (minus) 1 else (if (have_mult) mult else 1) * 4;
        if (minus) mult = -mult;
    }
    have_mult = true;
    return 0;
}

// ===================== changing =====================
fn selfInsert(args: Args) u8 {
    const text = if (args.len > 0) args[0] else wholeKey();
    if (suffix_len > 0) endSuffix(text);
    region = 0;
    if (text.len == 0) return 0;
    const at = cs;
    defer if (mult < 0) {
        cs = at;
    };
    var n = if (mult < 0) -mult else mult;
    while (n > 0) : (n -= 1) {
        if ((overwrite or replacing) and cs < buf.items.len and buf.items[cs] != '\n') replace(cs, next(cs), "");
        insert(text);
    }
    return 0;
}
fn selfInsertUnmeta(_: Args) u8 {
    var ch = last_keys[last_keys.len - 1] & 0x7f;
    if (ch == '\r') ch = '\n';
    return selfInsert(&.{&.{ch}});
}
fn magicSpace(args: Args) u8 {
    expandHist();
    return selfInsert(if (args.len > 0) args else &.{" "});
}
fn expandHist() void {
    if (B.expandLine(tmp(), buf.items[0..cs])) |t| {
        replace(0, cs, t);
        cs = t.len;
        hist_expanded = true;
    } else hist_expanded = false;
}
var hist_expanded = false;
fn expandHistory(_: Args) u8 {
    expandHist();
    return @intFromBool(!hist_expanded);
}
fn deleteChar(args: Args) u8 {
    if (mult < 0) return reversed(backwardDeleteChar, args);
    var e = cs;
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (e >= buf.items.len) return 1;
        e = next(e);
    }
    replace(cs, e, "");
    return 0;
}
fn backwardDeleteChar(args: Args) u8 {
    if (mult < 0) return reversed(deleteChar, args);
    var b = cs;
    if (suffix_len > 0) {
        b = cs - @min(suffix_len, cs);
        suffix_len = 0;
        replace(b, cs, "");
        return 0;
    }
    var n = mult;
    while (n > 0 and b > 0) : (n -= 1) b = prev(b);
    replace(b, cs, "");
    return 0;
}
fn deleteCharOrList(args: Args) u8 {
    return if (cs < buf.items.len) deleteChar(args) else X.builtin("list-choices", args);
}
fn viDeleteChar(args: Args) u8 {
    if (mult < 0) return reversed(viBackwardDeleteChar, args);
    if (region > 0) return killRegion(args);
    const lim = eol(cs);
    if (cs >= lim) return 1;
    var e = cs;
    var n = mult;
    while (n > 0 and e < lim) : (n -= 1) e = next(e);
    kill(cs, e, false);
    return 0;
}
fn viBackwardDeleteChar(args: Args) u8 {
    if (mult < 0) return reversed(viDeleteChar, args);
    if (suffix_len > 0) return backwardDeleteChar(args);
    const lim = bol(cs);
    if (cs == lim) {
        if (cs > 0 and !inCommand()) return backwardDeleteChar(args);
        return 1;
    }
    var b = cs;
    var n = mult;
    while (n > 0 and b > lim) : (n -= 1) b = prev(b);
    if (inCommand()) kill(b, cs, true) else replace(b, cs, "");
    return 0;
}
fn killWord(args: Args) u8 {
    if (mult < 0) return reversed(backwardKillWord, args);
    var e = cs;
    var n = mult;
    while (n > 0) : (n -= 1) e = wordEnd(e);
    kill(cs, e, false);
    return 0;
}
fn backwardKillWord(args: Args) u8 {
    if (mult < 0) return reversed(killWord, args);
    var b = cs;
    var n = mult;
    while (n > 0) : (n -= 1) b = wordLeft(b);
    kill(b, cs, true);
    return 0;
}
fn deleteWord(args: Args) u8 {
    if (mult < 0) return reversed(backwardDeleteWord, args);
    var e = cs;
    var n = mult;
    while (n > 0) : (n -= 1) e = wordEnd(e);
    replace(cs, e, "");
    return 0;
}
fn backwardDeleteWord(args: Args) u8 {
    if (mult < 0) return reversed(deleteWord, args);
    var b = cs;
    var n = mult;
    while (n > 0) : (n -= 1) b = wordLeft(b);
    replace(b, cs, "");
    return 0;
}
fn viBackwardKillWord(_: Args) u8 {
    const lim = bol(cs);
    var b = cs;
    var n = mult;
    if (b == lim) return 1;
    while (n > 0) : (n -= 1) {
        while (b > lim and blankAt(prev(b))) b = prev(b);
        if (b > lim) {
            const k = viClass(prev(b));
            while (b > lim and viClass(prev(b)) == k) b = prev(b);
        }
    }
    kill(b, cs, true);
    return 0;
}
fn killLine(args: Args) u8 {
    if (mult < 0) return reversed(backwardKillLine, args);
    var e = cs;
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (e < buf.items.len and buf.items[e] == '\n') e += 1 else e = eol(e);
    }
    kill(cs, e, false);
    return 0;
}
fn backwardKillLine(args: Args) u8 {
    if (mult < 0) return reversed(killLine, args);
    var b = cs;
    var n = mult;
    while (n > 0) : (n -= 1) {
        if (b > 0 and buf.items[b - 1] == '\n') b -= 1 else b = bol(b);
    }
    kill(b, cs, true);
    return 0;
}
fn killWholeLine(_: Args) u8 {
    if (buf.items.len == 0) return 0;
    var b = bol(cs);
    const last = b > 0 and cs == buf.items.len;
    if (last) b -= 1;
    var e = cs;
    var n = mult;
    while (n > 0) : (n -= 1) {
        e = eol(e);
        if (e < buf.items.len) e += 1;
    }
    kill(b, e, cs > 0 and cs == buf.items.len);
    return 0;
}
fn killBuffer(_: Args) u8 {
    kill(0, buf.items.len, false);
    return 0;
}
fn viKillLine(_: Args) u8 {
    if (cs == bol(cs)) return 1;
    kill(bol(cs), cs, true);
    return 0;
}
fn viKillEol(_: Args) u8 {
    if (cs == eol(cs)) return 1;
    kill(cs, eol(cs), false);
    return 0;
}
fn regionRange() [2]usize {
    var from = @min(mark, cs);
    var to = @min(@max(mark, cs), buf.items.len);
    if (region == 2) {
        from = bol(from);
        to = eol(to);
    } else if (inCommand() and region > 0) to = next(to);
    return .{ from, to };
}
fn killRegion(_: Args) u8 {
    const r = regionRange();
    const lines = region == 2;
    keep(buf.items[r[0]..r[1]], false, lines, false);
    if (lines and r[1] < buf.items.len) replace(r[0], r[1] + 1, "") else replace(if (lines and r[0] > 0) r[0] - 1 else r[0], r[1], "");
    region = 0;
    return 0;
}
fn copyRegion(args: Args) u8 {
    if (args.len > 0) {
        cut = S.own(args[0]);
        cut_line = false;
        return 0;
    }
    const r = regionRange();
    keep(buf.items[r[0]..r[1]], mark > cs, region == 2, false);
    region = 0;
    return 0;
}
fn quoteRegion(_: Args) u8 {
    const r = regionRange();
    const t = quoted(buf.items[r[0]..r[1]]);
    replace(r[0], r[1], t);
    mark = r[0];
    cs = r[0] + t.len;
    region = 0;
    return 0;
}
fn quoted(s: []const u8) []const u8 {
    var o = u.Vec(u8).init(tmp());
    o.push('\'');
    for (s) |ch| if (ch == '\'') o.pushSlice("'\\''") else o.push(ch);
    o.push('\'');
    return o.items;
}
fn quoteLine(_: Args) u8 {
    const t = quoted(buf.items);
    setText(t, t.len);
    return 0;
}
fn yank(_: Args) u8 {
    const t = if (register) |r| registers[r] else cut;
    register = null;
    if (t.len == 0) return 1;
    if (mult < 0) return 1;
    yank_from = cs;
    var n = mult;
    while (n > 0) : (n -= 1) insert(t);
    yank_to = cs;
    mark = yank_from;
    yanked = true;
    pasted = in_widget == 0;
    ring_at = 0;
    return 0;
}
fn yankPop(_: Args) u8 {
    if (!yanked or ring.items.len == 0) return 1;
    ring_at += 1;
    if (ring_at > ring.items.len) ring_at = 0;
    const t = if (ring_at == 0) cut else ring.items[ring.items.len - ring_at];
    const from = yank_from;
    replace(from, yank_to, t);
    cs = from + t.len;
    yank_from = from;
    yank_to = cs;
    pasted = true;
    return 0;
}
fn transposeChars(_: Args) u8 {
    var n = if (mult < 0) -mult else mult;
    while (n > 0) : (n -= 1) {
        var p = cs;
        if (p == bol(p)) {
            if (p >= eol(p)) return 1;
            p = next(p);
        }
        if (p == eol(p)) p = prev(p);
        if (p == bol(p)) return 1;
        const b = prev(p);
        const e = next(p);
        const t = std.mem.concat(tmp(), u8, &.{ buf.items[p..e], buf.items[b..p] }) catch return 1;
        replace(b, e, t);
        cs = e;
    }
    return 0;
}
fn gosmacsTranspose(_: Args) u8 {
    if (cs < 2 or prev(cs) == 0) return 1;
    const m = prev(cs);
    const b = prev(m);
    const e = cs;
    const t = std.mem.concat(tmp(), u8, &.{ buf.items[m..e], buf.items[b..m] }) catch return 1;
    replace(b, e, t);
    cs = e;
    return 0;
}
fn transposeWords(_: Args) u8 {
    // the word at or after the cursor and the one before it
    var e = cs;
    const lim = eol(cs);
    while (e < lim and !isWord(e)) e = next(e);
    if (e >= lim) {
        e = cs;
        while (e > bol(cs) and !isWord(prev(e))) e = prev(e);
    } else while (e < lim and isWord(e)) {
        e = next(e);
    }
    var b2 = e;
    while (b2 > bol(cs) and isWord(prev(b2))) b2 = prev(b2);
    var e1 = b2;
    while (e1 > bol(cs) and !isWord(prev(e1))) e1 = prev(e1);
    var b1 = e1;
    while (b1 > bol(cs) and isWord(prev(b1))) b1 = prev(b1);
    if (b1 == e1 or b2 == e) return 1;
    const t = buf.items;
    const n = std.mem.concat(tmp(), u8, &.{ t[b2..e], t[e1..b2], t[b1..e1] }) catch return 1;
    replace(b1, e, n);
    cs = e;
    return 0;
}
fn caseWord(how: u8) u8 {
    const back = mult < 0;
    var n = if (back) -mult else mult;
    const old = cs;
    while (n > 0) : (n -= 1) {
        if (back) {
            const e = cs;
            const b = wordLeft(cs);
            changeCase(b, e, how);
            cs = b;
        } else {
            var b = cs;
            while (b < buf.items.len and !isWord(b)) b = next(b);
            const e = wordEnd(b);
            changeCase(b, e, how);
            cs = e;
        }
    }
    if (back) cs = old;
    return 0;
}
fn changeCase(from: usize, to: usize, how: u8) void {
    const t = tmp().dupe(u8, buf.items[from..to]) catch return;
    var letters = false;
    var o = u.Vec(u8).init(tmp());
    var i: usize = 0;
    while (i < t.len) {
        const n = @min(std.unicode.utf8ByteSequenceLength(t[i]) catch 1, t.len - i);
        const cp: u21 = std.unicode.utf8Decode(t[i..][0..n]) catch {
            o.push(t[i]);
            i += 1;
            continue;
        };
        i += n;
        const alpha = cp >= 0x80 or std.ascii.isAlphanumeric(@intCast(cp));
        const c2 = switch (how) {
            'u' => S.upperOf(cp),
            'l' => S.lowerOf(cp),
            'c' => if (letters) S.lowerOf(cp) else S.upperOf(cp),
            else => if (S.upperOf(cp) != cp) S.upperOf(cp) else S.lowerOf(cp),
        };
        if (alpha) letters = true;
        var b: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(c2, &b) catch 0;
        o.pushSlice(b[0..k]);
    }
    const at = cs;
    replace(from, to, o.items);
    cs = @min(at, buf.items.len);
}
fn upCaseWord(_: Args) u8 {
    return caseWord('u');
}
fn downCaseWord(_: Args) u8 {
    return caseWord('l');
}
fn capitalizeWord(_: Args) u8 {
    return caseWord('c');
}
fn copyPrevWord(_: Args) u8 {
    var b = cs;
    var n = mult;
    var e = cs;
    while (n > 0) : (n -= 1) {
        e = b;
        while (e > 0 and !isWord(prev(e))) e = prev(e);
        b = e;
        while (b > 0 and isWord(prev(b))) b = prev(b);
    }
    if (b == e) return 1;
    insert(tmp().dupe(u8, buf.items[b..@min(cs, buf.items.len)]) catch return 1);
    return 0;
}
fn copyPrevShellWord(_: Args) u8 {
    const w = wordsOf(buf.items[0..cs]);
    if (w.len == 0) return 1;
    insert(w[w.len - 1]);
    return 0;
}
fn quotedInsert(_: Args) u8 {
    const old = status_line;
    _ = old;
    const ch = readChar() orelse return 1;
    if (ch[0] == intr_key and intr_key != 0) {
        ending = .interrupt;
        return 1;
    }
    return selfInsert(&.{ch});
}
fn viQuotedInsert(args: Args) u8 {
    replace(cs, cs, "^");
    defer region = 0;
    const at = cs;
    const ch = tmp().dupe(u8, readChar() orelse return 1) catch return 1;
    replace(at, @min(at + 1, buf.items.len), "");
    cs = at;
    _ = args;
    return selfInsert(&.{ch});
}
fn readPaste() []const u8 {
    var o = u.Vec(u8).init(tmp());
    const end = "\x1b[201~";
    while (!std.mem.endsWith(u8, o.items, end)) {
        o.push(byte() orelse break);
    }
    if (std.mem.endsWith(u8, o.items, end)) o.items.len -= end.len;
    for (o.items) |*ch| if (ch.* == '\r') {
        ch.* = '\n';
    };
    return o.items;
}
fn bracketedPaste(args: Args) u8 {
    const t = readPaste();
    if (args.len > 0) {
        _ = S.setVar(args[0], t);
        return 0;
    }
    if (suffix_len > 0) endSuffix(t);
    if (region > 0) _ = killRegion(&.{});
    const text = if (have_mult and mult != 1) Z.quoted(tmp(), t, 1, '-') else t;
    mult = 1;
    yank_from = cs;
    insert(text);
    yank_to = cs;
    yanked = true;
    pasted = true;
    return 0;
}
fn overwriteMode(_: Args) u8 {
    overwrite = !overwrite;
    return 0;
}
fn poundInsert(args: Args) u8 {
    const all = bol(0);
    cs = all;
    const off = buf.items.len == 0 or buf.items[0] != '#';
    while (true) {
        if (off) replace(cs, cs, "#") else if (cs < buf.items.len and buf.items[cs] == '#') replace(cs, cs + 1, "");
        const e = eol(cs);
        if (e >= buf.items.len) break;
        cs = e + 1;
    }
    return acceptLine(args);
}
fn viPoundInsert(_: Args) u8 {
    const old = cs;
    const b = bol(cs);
    var p = b;
    while (p < eol(b) and blankAt(p)) p = next(p);
    if (p < buf.items.len and buf.items[p] == '#') replace(p, p + 1, "") else replace(p, p, "#");
    if (old >= p) cs = @min(old, buf.items.len);
    return 0;
}

// ----- vi
fn viCmdMode(_: Args) u8 {
    if (region > 0) {
        region = 0;
        return 0;
    }
    if (inCommand()) return 1;
    insertion = false;
    replacing = false;
    if (cs > bol(cs)) cs = prev(cs);
    changeMap("vicmd");
    return 0;
}
var replacing = false;
fn startInsert() void {
    insertion = true;
    insertion_first = true;
    noteChange();
    changeMap(if (maps.get("main") == maps.get("vicmd")) "viins" else "main");
}
fn viInsert(_: Args) u8 {
    startInsert();
    return 0;
}
fn viInsertBol(args: Args) u8 {
    _ = viFirstNonBlank(args);
    return viInsert(args);
}
fn viAddNext(args: Args) u8 {
    if (cs < eol(cs)) cs = next(cs);
    return viInsert(args);
}
fn viAddEol(args: Args) u8 {
    cs = eol(cs);
    return viInsert(args);
}
fn viReplace(_: Args) u8 {
    startInsert();
    replacing = true;
    return 0;
}
fn viOpenBelow(_: Args) u8 {
    cs = eol(cs);
    insertion_first = true;
    insert("\n");
    const at = cs;
    startInsert();
    cs = at;
    return 0;
}
fn viOpenAbove(_: Args) u8 {
    cs = bol(cs);
    replace(cs, cs, "\n");
    startInsert();
    return 0;
}
fn viReplaceChars(_: Args) u8 {
    const outer = map_name;
    _ = outer;
    if (region == 0 and cs >= eol(cs)) return 1;
    const ch = readChar() orelse return 1;
    if (ch[0] == 27) return 1;
    const with: []const u8 = if (ch[0] == '\r') "\n" else tmp().dupe(u8, ch) catch return 1;
    if (region > 0) {
        const r = regionRange();
        var o = u.Vec(u8).init(tmp());
        var p = r[0];
        while (p < r[1]) : (p = next(p)) o.pushSlice(if (buf.items[p] == '\n') "\n" else with);
        replace(r[0], r[1], o.items);
        cs = r[0];
        region = 0;
        return 0;
    }
    var n: i64 = 0;
    var e = cs;
    while (n < mult) : (n += 1) {
        if (e >= eol(cs)) return 1;
        e = next(e);
    }
    var o = u.Vec(u8).init(tmp());
    while (n > 0) : (n -= 1) o.pushSlice(with);
    const at = cs;
    replace(at, e, o.items);
    cs = at + o.items.len - with.len;
    return 0;
}
fn viSubstitute(args: Args) u8 {
    if (region > 0) return viChange(args);
    const lim = eol(cs);
    var e = cs;
    var n = mult;
    while (n > 0 and e < lim) : (n -= 1) e = next(e);
    kill(cs, e, false);
    startInsert();
    return 0;
}
fn viChangeEol(_: Args) u8 {
    kill(cs, eol(cs), false);
    startInsert();
    return 0;
}
fn viChangeWholeLine(args: Args) u8 {
    _ = viFirstNonBlank(args);
    return viChangeEol(args);
}
var changing = false;
const Range = struct { from: usize, to: usize, lines: bool };
/// The text that the motion after an operator covers.
fn operand(me: []const u8) ?Range {
    if (region > 0) {
        const r = regionRange();
        const lines = region == 2;
        region = 0;
        return .{ .from = r[0], .to = r[1], .lines = lines };
    }
    const start = cs;
    const start_mark = mark;
    const start_hist = hist;
    const outer = .{ map_name, map, mult, have_mult, bound_widget };
    in_operator = true;
    whole_lines = false;
    inclusive = false;
    text_object = false;
    map_name = "viopp";
    defer {
        in_operator = false;
        map_name = outer[0];
        map = outer[1];
        mult = outer[2];
        have_mult = outer[3];
        bound_widget = outer[4];
        mark = start_mark;
    }
    mult = 1;
    have_mult = false;
    var st: u8 = 0;
    while (true) {
        prefix_flag = false;
        const got = readKeys(maps.get("viopp"), maps.get("vicmd").?);
        if (got != .bind) return null;
        if (got.bind == .text) {
            unget(got.bind.text);
            continue;
        }
        const w = got.bind.widget;
        if (same(w, "vi-cmd-mode") or same(w, "beep") or same(w, "send-break")) return null;
        if (!prefix_flag and have_mult == false) {}
        if (same(w, me)) {
            // twice the same: whole lines
            var e = eol(cs);
            var n = (if (outer[3]) outer[2] else 1) * mult;
            while (n > 1 and e < buf.items.len) : (n -= 1) e = eol(e + 1);
            return .{ .from = bol(cs), .to = e, .lines = true };
        }
        if (starts(w, "digit-argument") or same(w, "vi-digit-or-beginning-of-line") and have_mult) {
            setOwned(&last_widget_text, "digit-argument");
            last_widget = last_widget_text;
            st = run(w, &.{});
            continue;
        }
        if (findWidget(w)) |x| if (x == .native and !isMotion(x.native)) {
            queue.items.len = 0;
            return null;
        };
        if (outer[3]) {
            mult *= outer[2];
            have_mult = true;
        }
        // a widget of the user may say with MARK where the text begins
        const nowhere = std.math.maxInt(usize) / 2;
        const user = if (findWidget(w)) |x| x == .user else false;
        if (user) mark = nowhere;
        st = run(w, &.{});
        if (user and mark <= buf.items.len) text_object = true;
        break;
    }
    if (hist != start_hist or ending != .no) return null;
    if (st != 0) {
        cs = start;
        return null;
    }
    if (text_object) {
        const r = Range{ .from = @min(mark, cs), .to = @max(mark, cs), .lines = false };
        cs = start;
        region = 0;
        return r;
    }
    var from = @min(start, cs);
    var to = @max(start, cs);
    if (whole_lines) {
        from = bol(from);
        to = eol(to);
    } else if (inclusive and (cs >= start or !inclusive)) to = next(to) else if (inclusive) to = next(to);
    cs = start;
    return .{ .from = from, .to = to, .lines = whole_lines };
}
fn isMotion(w: []const u8) bool {
    if (starts(w, "vi-")) {
        for ([_][]const u8{ "vi-forward", "vi-backward-w", "vi-backward-bl", "vi-backward-c", "vi-find", "vi-re", "vi-goto", "vi-match", "vi-first", "vi-end", "vi-beg", "vi-digit", "vi-fetch", "vi-down-line", "vi-up-line", "vi-history", "vi-set-b" }) |x| if (starts(w, x)) return !starts(w, "vi-repl") and !same(w, "vi-repeat-change");
        return false;
    }
    for ([_][]const u8{ "select-", "up-", "down-", "beginning-", "end-", "forward-", "backward-char", "backward-word", "emacs-", "digit", "neg-", "universal", "history-", "exchange" }) |x| if (starts(w, x)) return !std.mem.endsWith(u8, w, "case-word");
    return false;
}
fn viDelete(_: Args) u8 {
    const r = operand("vi-delete") orelse return 1;
    keep(buf.items[r.from..r.to], false, r.lines, true);
    if (r.lines) {
        if (r.to < buf.items.len) replace(r.from, r.to + 1, "") else replace(r.from -| 1, r.to, "");
        cs = bol(@min(r.from, buf.items.len));
        _ = viFirstNonBlank(&.{});
    } else {
        replace(r.from, r.to, "");
        cs = r.from;
    }
    return 0;
}
fn viChange(_: Args) u8 {
    changing = true;
    const got = operand("vi-change");
    changing = false;
    const r = got orelse return 1;
    keep(buf.items[r.from..r.to], false, r.lines, true);
    replace(r.from, r.to, "");
    cs = r.from;
    startInsert();
    return 0;
}
fn viYank(_: Args) u8 {
    const old = cs;
    const r = operand("vi-yank") orelse return 1;
    keep(buf.items[r.from..r.to], false, r.lines, true);
    cs = if (r.lines) old else r.from;
    return 0;
}
fn viYankEol(_: Args) u8 {
    if (cs == eol(cs)) return 1;
    keep(buf.items[cs..eol(cs)], false, false, true);
    return 0;
}
fn viYankWholeLine(_: Args) u8 {
    var e = eol(cs);
    var n = mult;
    while (n > 1 and e < buf.items.len) : (n -= 1) e = eol(e + 1);
    keep(buf.items[bol(cs)..e], false, true, true);
    return 0;
}
fn put(before: bool) u8 {
    const lines = if (register) |r| register_line[r] else cut_line;
    const t = if (register) |r| registers[r] else cut;
    register = null;
    if (t.len == 0) return 1;
    var n = mult;
    if (lines) {
        const at = if (before) bol(cs) else eol(cs);
        var o = u.Vec(u8).init(tmp());
        while (n > 0) : (n -= 1) {
            if (!before) o.push('\n');
            o.pushSlice(t);
            if (before) o.push('\n');
        }
        cs = at;
        insert(o.items);
        yank_from = if (before) at else at + 1;
        yank_to = cs - @intFromBool(before);
        pasted = true;
        cs = yank_from;
        _ = viFirstNonBlank(&.{});
        return 0;
    }
    if (!before and cs < eol(cs)) cs = next(cs);
    yank_from = cs;
    while (n > 0) : (n -= 1) insert(t);
    yank_to = cs;
    yanked = true;
    pasted = true;
    if (cs > 0) cs = prev(cs);
    return 0;
}
fn viPutAfter(_: Args) u8 {
    return put(false);
}
fn viPutBefore(_: Args) u8 {
    return put(true);
}
fn putReplace(_: Args) u8 {
    const lines = if (register) |r| register_line[r] else cut_line;
    const t = tmp().dupe(u8, if (register) |r| registers[r] else cut) catch return 1;
    register = null;
    const r = regionRange();
    const was_lines = region == 2;
    region = 0;
    keep(buf.items[r[0]..r[1]], false, was_lines, true);
    const o = if (lines and !was_lines) fmt(tmp(), "\n{s}\n", .{t}) else t;
    replace(r[0], r[1], o);
    cs = if (o.len > 0) prev(r[0] + o.len) else r[0];
    return 0;
}
fn viSetBuffer(args: Args) u8 {
    prefix_flag = true;
    const ch = if (args.len > 0 and args[0].len > 0) args[0][0] else (readChar() orelse return 1)[0];
    register_add = ch >= 'A' and ch <= 'Z';
    register = if (std.ascii.isAlphabetic(ch)) std.ascii.toLower(ch) - 'a' else if (std.ascii.isDigit(ch)) ch - '0' + 26 else if (ch == '_') 36 else null;
    return @intFromBool(register == null and ch != '"');
}
fn viSwapCase(_: Args) u8 {
    if (cs >= eol(cs)) return 1;
    var n = mult;
    while (n > 0 and cs < eol(cs)) : (n -= 1) {
        const e = next(cs);
        changeCase(cs, e, 's');
        cs = next(cs);
    }
    if (cs == eol(cs) and cs > bol(cs)) cs = prev(cs);
    return 0;
}
fn operCase(me: []const u8, how: u8) u8 {
    const r = operand(me) orelse return 1;
    changeCase(r.from, r.to, how);
    cs = r.from;
    return 0;
}
fn viOperSwap(_: Args) u8 {
    return operCase("vi-oper-swap-case", 's');
}
fn viUpCase(_: Args) u8 {
    return operCase("vi-up-case", 'u');
}
fn viDownCase(_: Args) u8 {
    return operCase("vi-down-case", 'l');
}
fn viIndent(_: Args) u8 {
    const r = operand("vi-indent") orelse return 1;
    var p = bol(r.from);
    var e = r.to;
    while (p <= e) {
        if (p < eol(p)) {
            replace(p, p, "\t");
            e += 1;
        }
        p = eol(p) + 1;
    }
    cs = bol(r.from);
    return viFirstNonBlank(&.{});
}
fn viUnindent(_: Args) u8 {
    const r = operand("vi-unindent") orelse return 1;
    var p = bol(r.from);
    var e = r.to;
    while (p <= e) {
        if (p < buf.items.len and buf.items[p] == '\t') {
            replace(p, p + 1, "");
            e -|= 1;
        }
        p = eol(p) + 1;
    }
    cs = bol(@min(r.from, buf.items.len));
    return viFirstNonBlank(&.{});
}
fn viJoin(_: Args) u8 {
    const e = eol(cs);
    if (e >= buf.items.len) return 1;
    var n: usize = e + 1;
    while (n < buf.items.len and (buf.items[n] == ' ' or buf.items[n] == '\t')) n += 1;
    const space = e > 0 and !blankAt(e - 1);
    replace(e, n, if (space) " " else "");
    cs = e;
    return 0;
}
fn viRepeatChange(_: Args) u8 {
    if (change_keys.len == 0) return 1;
    replaying = true;
    var k = change_keys;
    if (have_mult) {
        while (k.len > 1 and std.ascii.isDigit(k[0]) and k[0] != '0') k = k[1..];
        while (k.len > 1 and std.ascii.isDigit(k[0])) k = k[1..];
        unget(fmt(tmp(), "{d}{s}", .{ mult, k }));
    } else unget(k);
    return 0;
}
fn viCapsLock(_: Args) u8 {
    beep();
    return 0;
}

// ----- text objects
var text_object = false;
fn selectRange(from: usize, to: usize) u8 {
    text_object = true;
    if (from >= to) return 1;
    mark = from;
    cs = if (in_operator) to else prev(to);
    if (!in_operator and region == 0) region = 1;
    return 0;
}
fn selectWord(big: bool, around: bool) u8 {
    const t = buf.items;
    if (t.len == 0) return 1;
    var n = mult;
    const at = @min(cs, prev(t.len));
    const k = kind(at, big);
    var from = at;
    while (from > 0 and kind(prev(from), big) == k and t[prev(from)] != '\n') from = prev(from);
    var to = at;
    var spaces = false;
    while (n > 0) : (n -= 1) {
        if (to >= t.len) break;
        var k2 = kind(to, big);
        const first_blank = k2 == 0;
        while (to < t.len and kind(to, big) == k2 and t[to] != '\n') to = next(to);
        if (around and to < t.len) {
            if (first_blank) {
                k2 = kind(to, big);
                while (to < t.len and kind(to, big) == k2) to = next(to);
                spaces = true;
            } else {
                const e = to;
                while (to < t.len and blankAt(to) and t[to] != '\n') to = next(to);
                spaces = to > e;
            }
        }
    }
    // no blanks after it: those before it
    if (around and !spaces and k > 0) while (from > 0 and blankAt(prev(from)) and t[prev(from)] != '\n') {
        from = prev(from);
    };
    return selectRange(from, to);
}
fn selectInWord(_: Args) u8 {
    return selectWord(false, false);
}
fn selectAWord(_: Args) u8 {
    return selectWord(false, true);
}
fn selectInBlankWord(_: Args) u8 {
    return selectWord(true, false);
}
fn selectABlankWord(_: Args) u8 {
    return selectWord(true, true);
}
fn selectShellWord(inner: bool) u8 {
    const t = buf.items;
    var at: usize = 0;
    for (wordsOf(t)) |w| {
        const b = std.mem.indexOfPos(u8, t, at, w) orelse break;
        var e = b + w.len;
        var from = b;
        at = e;
        if (cs >= e and e < t.len and !(cs < e + 1)) continue;
        if (inner) {
            const q = w[0];
            if (w.len > 1 and (q == '"' or q == '\'' or q == '`') and w[w.len - 1] == q) {
                from += 1;
                e -= 1;
            }
        } else {
            const old = e;
            while (e < t.len and blankAt(e)) e += 1;
            if (e == old) while (from > 0 and blankAt(from - 1)) {
                from -= 1;
            };
        }
        return selectRange(from, e);
    }
    return 1;
}
fn selectInShellWord(_: Args) u8 {
    return selectShellWord(true);
}
fn selectAShellWord(_: Args) u8 {
    return selectShellWord(false);
}

// ----- marks and undo
fn setMark(_: Args) u8 {
    if (mult < 0) {
        region = 0;
        return 0;
    }
    mark = cs;
    region = 1;
    return 0;
}
fn exchangeMark(_: Args) u8 {
    if (have_mult and mult == 0) {
        region = 1;
        return 0;
    }
    const m = @min(mark, buf.items.len);
    mark = cs;
    cs = m;
    if (mult > 0 and region == 0) region = 1;
    return 0;
}
fn deactivateRegion(_: Args) u8 {
    region = 0;
    return 0;
}
fn visual(new: u8) u8 {
    if (region == new) region = 0 else {
        if (region == 0) mark = cs;
        region = new;
    }
    return 0;
}
fn visualMode(_: Args) u8 {
    return visual(1);
}
fn visualLineMode(_: Args) u8 {
    return visual(2);
}
fn undo(args: Args) u8 {
    noteChange();
    if (args.len > 0) {
        const n = S.parseInt(args[0]) orelse return 1;
        for (states.items, 0..) |s, i| if (s.no >= n) {
            toState(i, true);
            return 0;
        };
        return 1;
    }
    if (state_at == 0 or states.items[state_at].no <= undo_limit) return 1;
    var k = state_at;
    while (k > 1 and states.items[k].joined) k -= 1;
    toState(k - 1, true);
    return 0;
}
fn redo(_: Args) u8 {
    noteChange();
    if (state_at + 1 >= states.items.len) return 1;
    var k = state_at + 1;
    while (k + 1 < states.items.len and states.items[k + 1].joined) k += 1;
    toState(k, false);
    return 0;
}
fn splitUndo(_: Args) u8 {
    noteChange();
    insertion_first = true;
    return 0;
}

// ----- the line as a whole
fn acceptLine(_: Args) u8 {
    ending = .line;
    if (in_widget == 0) region = 0;
    return 0;
}
fn acceptAndHold(args: Args) u8 {
    C.pushed_line = S.own(buf.items);
    return acceptLine(args);
}
fn acceptLineAndDown(args: Args) u8 {
    if (hist + 1 < histEnd()) C.pushed_line = S.own(B.historyText(hist + 1));
    return acceptLine(args);
}
fn acceptAndInfer(args: Args) u8 {
    var i = histEnd();
    while (i > 1) {
        i -= 1;
        if (same(B.historyText(i - 1), buf.items)) {
            C.pushed_line = S.own(B.historyText(i));
            break;
        }
    }
    return acceptLine(args);
}
fn sendBreak(_: Args) u8 {
    if (below.len > 0 and in_widget == 0) {}
    ending = .interrupt;
    return 1;
}
fn pushLine(_: Args) u8 {
    if (buf.items.len == 0) return 0;
    C.pushed_line = S.own(buf.items);
    setText("", 0);
    pushed_waits = true;
    return 0;
}
var pushed_waits = false;
fn pushLineOrEdit(args: Args) u8 {
    if (prebuffer.len == 0) return pushLine(args);
    C.pushed_line = std.mem.concat(gpa, u8, &.{ prebuffer, buf.items }) catch return 1;
    ending = .interrupt;
    return 0;
}
fn getLine(_: Args) u8 {
    if (C.pushed_line.len == 0) return 1;
    insert(C.pushed_line);
    C.pushed_line = "";
    return 0;
}
fn clearScreen(_: Args) u8 {
    write("\x1b[H\x1b[2J");
    lost();
    return 0;
}
fn redisplay(_: Args) u8 {
    if (row > 0) write(fmt(tmp(), "\x1b[{d}A", .{row}));
    write("\r\x1b[J");
    lost();
    refresh();
    return 0;
}
fn resetPrompt(_: Args) u8 {
    newPrompts();
    if (in_widget > 0 or active > 0) refresh();
    return 0;
}
fn undefinedKey(_: Args) u8 {
    beep();
    return 1;
}
fn beepFn(_: Args) u8 {
    beep();
    return 0;
}
fn readCommandFn(_: Args) u8 {
    const got = readKeys(null, map);
    _ = S.setVar("REPLY", if (got == .bind and got.bind == .widget) got.bind.widget else return 1);
    return 0;
}
fn recursiveEdit(_: Args) u8 {
    const old = ending;
    active += 1;
    const w = in_widget;
    in_widget = 0;
    loop();
    in_widget = w;
    active -= 1;
    const how = ending;
    ending = if (how == .eof) .eof else old;
    return @intFromBool(how != .line);
}
fn whatCursor(_: Args) u8 {
    if (cs == buf.items.len) {
        const n = chars(buf.items);
        setOwned(&status_line, fmt(tmp(), "EOF  point {d} of {d}({d}%)  column {d}", .{ n + 1, n + 1, if (n > 0) @as(u8, 100) else 0, chars(buf.items[bol(cs)..cs]) }));
        return 0;
    }
    const ch = buf.items[cs..next(cs)];
    const cp: u32 = std.unicode.utf8Decode(ch[0..@min(ch.len, term.char(ch).len)]) catch ch[0];
    const all = chars(buf.items);
    const at = chars(buf.items[0..cs]);
    setOwned(&status_line, fmt(tmp(), "Char: {s} (0{o}, {d}, 0x{x})  point {d} of {d}({d}%)  column {d}", .{
        if (ch[0] == ' ') "SPC" else if (ch[0] == '\n') "^J" else C.visible(tmp(), ch), cp, cp, cp, at + 1, all + 1, @divTrunc(at * 100, all), chars(buf.items[bol(cs)..cs]),
    }));
    return 0;
}
fn describeKey(_: Args) u8 {
    setOwned(&status_line, "Describe key briefly: _");
    refresh();
    const got = readKeys(null, map);
    const k = escapedFor(tmp(), last_keys);
    setOwned(&status_line, if (got == .bind) fmt(tmp(), "{s} is {s}", .{ k, if (got.bind == .widget) got.bind.widget else escapedFor(tmp(), got.bind.text) }) else fmt(tmp(), "{s} is not bound", .{k}));
    return 0;
}
fn whereIs(_: Args) u8 {
    const w = ask("Where is: ", completeWidget) orelse return 1;
    var o = u.Vec(u8).init(tmp());
    var it = map.binds.iterator();
    while (it.next()) |e| if (e.value_ptr.* == .widget and same(e.value_ptr.widget, w)) {
        o.pushSlice(if (o.items.len == 0) " is on" else "");
        o.push(' ');
        o.pushSlice(escapedFor(tmp(), e.key_ptr.*));
    };
    setOwned(&status_line, fmt(tmp(), "{s}{s}", .{ w, if (o.items.len > 0) o.items else " is not bound to any key" }));
    return 0;
}
fn completeWidget(t: *u.Vec(u8)) void {
    var hits = u.Vec([]const u8).init(tmp());
    for (widgetNames(tmp())) |n| if (n[0] != '.' and starts(n, t.items) and !starts(n, "orig-")) hits.push(n);
    if (hits.items.len == 0) return beep();
    var n: usize = hits.items[0].len;
    for (hits.items) |h| {
        var k: usize = 0;
        while (k < @min(n, h.len) and h[k] == hits.items[0][k]) k += 1;
        n = k;
    }
    const longer = n > t.items.len;
    t.items.len = 0;
    t.pushSlice(hits.items[0][0..n]);
    if (hits.items.len > 1 and !longer) X.showWords(hits.items);
}
var last_named: []const u8 = "";
fn executeNamed(args: Args) u8 {
    const w = ask("execute: ", completeWidget) orelse return 1;
    if (w.len == 0) return 1;
    if (findWidget(w) == null) {
        beep();
        return 1;
    }
    setOwned(&last_named, w);
    return run(last_named, args);
}
fn executeLastNamed(args: Args) u8 {
    return if (last_named.len > 0) run(last_named, args) else executeNamed(args);
}
fn runHelp(_: Args) u8 {
    return byCommand("run-help");
}
fn whichCommand(_: Args) u8 {
    return byCommand("which-command");
}
fn byCommand(what: []const u8) u8 {
    const w = wordsOf(buf.items[0..cs]);
    var cmd: []const u8 = "";
    var fresh = true;
    for (w) |x| {
        if (fresh and std.mem.indexOfScalar(u8, x, '=') == null) {
            cmd = x;
            fresh = false;
        }
        if (same(x, "|") or same(x, "||") or same(x, "&&") or same(x, ";")) fresh = true;
    }
    if (cmd.len == 0) return 1;
    C.pushed_line = S.own(buf.items);
    setText(fmt(tmp(), "{s} {s}", .{ if (same(what, "which-command") and !S.aliases.contains(what)) "whence" else if (S.aliases.contains(what) or S.funcs.contains(what)) what else "man", cmd }), 0);
    return acceptLine(&.{});
}
fn spellWord(_: Args) u8 {
    return X.builtin("spell-word", &.{});
}
fn setLocalHistory(_: Args) u8 {
    return 0;
}
fn autoSuffixRemove(_: Args) u8 {
    if (suffix_len > 0) {
        const n = suffix_len;
        suffix_len = 0;
        replace(cs - @min(n, cs), cs, "");
    }
    return 0;
}
fn autoSuffixRetain(_: Args) u8 {
    suffix_len = 0;
    return 0;
}
fn acceptSearch(_: Args) u8 {
    return 0;
}
fn endOfList(_: Args) u8 {
    if (below.len > 0) leave();
    return 0;
}
fn completer(comptime name: []const u8) Fn {
    return struct {
        fn f(args: Args) u8 {
            return X.builtin(name, args);
        }
    }.f;
}

const table = std.StaticStringMap(Fn).initComptime(.{
    .{ "accept-and-hold", acceptAndHold },
    .{ "accept-and-infer-next-history", acceptAndInfer },
    .{ "accept-and-menu-complete", completer("accept-and-menu-complete") },
    .{ "accept-line", acceptLine },
    .{ "accept-line-and-down-history", acceptLineAndDown },
    .{ "accept-search", acceptSearch },
    .{ "argument-base", digitArgument },
    .{ "auto-suffix-remove", autoSuffixRemove },
    .{ "auto-suffix-retain", autoSuffixRetain },
    .{ "backward-char", backwardChar },
    .{ "backward-delete-char", backwardDeleteChar },
    .{ "backward-delete-word", backwardDeleteWord },
    .{ "backward-kill-line", backwardKillLine },
    .{ "backward-kill-word", backwardKillWord },
    .{ "backward-word", backwardWord },
    .{ "beep", beepFn },
    .{ "beginning-of-buffer-or-history", beginningOfBuffer },
    .{ "beginning-of-history", beginningOfHistory },
    .{ "beginning-of-line", beginningOfLine },
    .{ "beginning-of-line-hist", beginningOfLineHist },
    .{ "bracketed-paste", bracketedPaste },
    .{ "capitalize-word", capitalizeWord },
    .{ "clear-screen", clearScreen },
    .{ "complete-word", completer("complete-word") },
    .{ "copy-prev-shell-word", copyPrevShellWord },
    .{ "copy-prev-word", copyPrevWord },
    .{ "copy-region-as-kill", copyRegion },
    .{ "deactivate-region", deactivateRegion },
    .{ "delete-char", deleteChar },
    .{ "delete-char-or-list", deleteCharOrList },
    .{ "delete-word", deleteWord },
    .{ "describe-key-briefly", describeKey },
    .{ "digit-argument", digitArgument },
    .{ "down-case-word", downCaseWord },
    .{ "down-history", downHistory },
    .{ "down-line", downLine },
    .{ "down-line-or-history", downLineOrHistory },
    .{ "down-line-or-search", downLineOrSearch },
    .{ "emacs-backward-word", backwardWord },
    .{ "emacs-forward-word", emacsForwardWord },
    .{ "end-of-buffer-or-history", endOfBuffer },
    .{ "end-of-history", endOfHistory },
    .{ "end-of-line", endOfLine },
    .{ "end-of-line-hist", endOfLineHist },
    .{ "end-of-list", endOfList },
    .{ "exchange-point-and-mark", exchangeMark },
    .{ "execute-last-named-cmd", executeLastNamed },
    .{ "execute-named-cmd", executeNamed },
    .{ "expand-cmd-path", completer("expand-cmd-path") },
    .{ "expand-history", expandHistory },
    .{ "expand-or-complete", completer("expand-or-complete") },
    .{ "expand-or-complete-prefix", completer("expand-or-complete-prefix") },
    .{ "expand-word", completer("expand-word") },
    .{ "forward-char", forwardChar },
    .{ "forward-word", forwardWord },
    .{ "get-line", getLine },
    .{ "gosmacs-transpose-chars", gosmacsTranspose },
    .{ "history-beginning-search-backward", beginningSearchBackward },
    .{ "history-beginning-search-backward-end", beginningSearchBackwardEnd },
    .{ "history-beginning-search-forward", beginningSearchForward },
    .{ "history-beginning-search-forward-end", beginningSearchForwardEnd },
    .{ "history-incremental-pattern-search-backward", isearchPatternBack },
    .{ "history-incremental-pattern-search-forward", isearchPatternForward },
    .{ "history-incremental-search-backward", isearchBack },
    .{ "history-incremental-search-forward", isearchForward },
    .{ "history-search-backward", historySearchBackward },
    .{ "history-search-forward", historySearchForward },
    .{ "infer-next-history", inferNextHistory },
    .{ "insert-last-word", insertLastWord },
    .{ "kill-buffer", killBuffer },
    .{ "kill-line", killLine },
    .{ "kill-region", killRegion },
    .{ "kill-whole-line", killWholeLine },
    .{ "kill-word", killWord },
    .{ "list-choices", completer("list-choices") },
    .{ "list-expand", completer("list-expand") },
    .{ "magic-space", magicSpace },
    .{ "menu-complete", completer("menu-complete") },
    .{ "menu-expand-or-complete", completer("menu-expand-or-complete") },
    .{ "menu-select", completer("menu-select") },
    .{ "neg-argument", negArgument },
    .{ "overwrite-mode", overwriteMode },
    .{ "pound-insert", poundInsert },
    .{ "push-input", pushLineOrEdit },
    .{ "push-line", pushLine },
    .{ "push-line-or-edit", pushLineOrEdit },
    .{ "put-replace-selection", putReplace },
    .{ "quote-line", quoteLine },
    .{ "quote-region", quoteRegion },
    .{ "quoted-insert", quotedInsert },
    .{ "read-command", readCommandFn },
    .{ "recursive-edit", recursiveEdit },
    .{ "redisplay", redisplay },
    .{ "redo", redo },
    .{ "reset-prompt", resetPrompt },
    .{ "reverse-menu-complete", completer("reverse-menu-complete") },
    .{ "run-help", runHelp },
    .{ "select-a-blank-word", selectABlankWord },
    .{ "select-a-shell-word", selectAShellWord },
    .{ "select-a-word", selectAWord },
    .{ "select-in-blank-word", selectInBlankWord },
    .{ "select-in-shell-word", selectInShellWord },
    .{ "select-in-word", selectInWord },
    .{ "self-insert", selfInsert },
    .{ "self-insert-unmeta", selfInsertUnmeta },
    .{ "send-break", sendBreak },
    .{ "set-local-history", setLocalHistory },
    .{ "set-mark-command", setMark },
    .{ "spell-word", spellWord },
    .{ "split-undo", splitUndo },
    .{ "transpose-chars", transposeChars },
    .{ "transpose-words", transposeWords },
    .{ "undefined-key", undefinedKey },
    .{ "undo", undo },
    .{ "universal-argument", universalArgument },
    .{ "up-case-word", upCaseWord },
    .{ "up-history", upHistory },
    .{ "up-line", upLine },
    .{ "up-line-or-history", upLineOrHistory },
    .{ "up-line-or-search", upLineOrSearch },
    .{ "vi-add-eol", viAddEol },
    .{ "vi-add-next", viAddNext },
    .{ "vi-backward-blank-word", viBackwardBlankWord },
    .{ "vi-backward-blank-word-end", viBackwardBlankWordEnd },
    .{ "vi-backward-char", viBackwardChar },
    .{ "vi-backward-delete-char", viBackwardDeleteChar },
    .{ "vi-backward-kill-word", viBackwardKillWord },
    .{ "vi-backward-word", viBackwardWord },
    .{ "vi-backward-word-end", viBackwardWordEnd },
    .{ "vi-beginning-of-line", viBeginningOfLine },
    .{ "vi-caps-lock-panic", viCapsLock },
    .{ "vi-change", viChange },
    .{ "vi-change-eol", viChangeEol },
    .{ "vi-change-whole-line", viChangeWholeLine },
    .{ "vi-cmd-mode", viCmdMode },
    .{ "vi-delete", viDelete },
    .{ "vi-delete-char", viDeleteChar },
    .{ "vi-digit-or-beginning-of-line", viDigitOrBeginning },
    .{ "vi-down-case", viDownCase },
    .{ "vi-down-line-or-history", viDownLineOrHistory },
    .{ "vi-end-of-line", viEndOfLine },
    .{ "vi-fetch-history", viFetchHistory },
    .{ "vi-find-next-char", viFindNext },
    .{ "vi-find-next-char-skip", viFindNextSkip },
    .{ "vi-find-prev-char", viFindPrev },
    .{ "vi-find-prev-char-skip", viFindPrevSkip },
    .{ "vi-first-non-blank", viFirstNonBlank },
    .{ "vi-forward-blank-word", viForwardBlankWord },
    .{ "vi-forward-blank-word-end", viForwardBlankWordEnd },
    .{ "vi-forward-char", viForwardChar },
    .{ "vi-forward-word", viForwardWord },
    .{ "vi-forward-word-end", viForwardWordEnd },
    .{ "vi-goto-column", viGotoColumn },
    .{ "vi-goto-mark", viGotoMark },
    .{ "vi-goto-mark-line", viGotoMarkLine },
    .{ "vi-history-search-backward", viSearchBackward },
    .{ "vi-history-search-forward", viSearchForward },
    .{ "vi-indent", viIndent },
    .{ "vi-insert", viInsert },
    .{ "vi-insert-bol", viInsertBol },
    .{ "vi-join", viJoin },
    .{ "vi-kill-eol", viKillEol },
    .{ "vi-kill-line", viKillLine },
    .{ "vi-match-bracket", viMatchBracket },
    .{ "vi-open-line-above", viOpenAbove },
    .{ "vi-open-line-below", viOpenBelow },
    .{ "vi-oper-swap-case", viOperSwap },
    .{ "vi-pound-insert", viPoundInsert },
    .{ "vi-put-after", viPutAfter },
    .{ "vi-put-before", viPutBefore },
    .{ "vi-quoted-insert", viQuotedInsert },
    .{ "vi-repeat-change", viRepeatChange },
    .{ "vi-repeat-find", viRepeatFind },
    .{ "vi-repeat-search", viRepeatSearch },
    .{ "vi-replace", viReplace },
    .{ "vi-replace-chars", viReplaceChars },
    .{ "vi-rev-repeat-find", viRevRepeatFind },
    .{ "vi-rev-repeat-search", viRevRepeatSearch },
    .{ "vi-set-buffer", viSetBuffer },
    .{ "vi-set-mark", viSetMark },
    .{ "vi-substitute", viSubstitute },
    .{ "vi-swap-case", viSwapCase },
    .{ "vi-undo-change", undo },
    .{ "vi-unindent", viUnindent },
    .{ "vi-up-case", viUpCase },
    .{ "vi-up-line-or-history", viUpLineOrHistory },
    .{ "vi-yank", viYank },
    .{ "vi-yank-eol", viYankEol },
    .{ "vi-yank-whole-line", viYankWholeLine },
    .{ "visual-line-mode", visualLineMode },
    .{ "visual-mode", visualMode },
    .{ "what-cursor-position", whatCursor },
    .{ "where-is", whereIs },
    .{ "which-command", whichCommand },
    .{ "yank", yank },
    .{ "yank-pop", yankPop },
});

// ===================== for the completion =====================
pub fn text_() []const u8 {
    return buf.items;
}
pub fn cursor_() usize {
    return cs;
}
pub fn change(from: usize, to: usize, with: []const u8, at: usize) void {
    replace(from, to, with);
    cs = @min(at, buf.items.len);
}
pub fn show() void {
    refresh();
}
pub fn bell() void {
    beep();
}
pub fn lastWas(what: []const u8) bool {
    return same(last_widget, what);
}
pub fn count() ?i64 {
    return if (have_mult) mult else null;
}
/// The next command from the keyboard, with the keys of a menu first.
pub fn nextWidget(local: []const u8) ?[]const u8 {
    asking = same(local, "listscroll");
    defer asking = false;
    const got = readKeys(maps.get(local), map);
    return switch (got) {
        .bind => |b| switch (b) {
            .widget => |w| w,
            .text => |t| blk: {
                unget(t);
                break :blk "";
            },
        },
        .none => if (ending == .no) "" else blk: {
            if (ending == .interrupt) ending = .no; // only the selection ends
            break :blk null;
        },
        .end => null,
    };
}
pub fn againKeys() void {
    unget(last_keys);
}
pub fn typed() []const u8 {
    return wholeKey();
}
/// For the prompt of a menu.
pub fn setMessage(s: []const u8) void {
    setOwned(&status_line, s);
}
/// The last `n` bytes go away with the next key if it is one of these; null: the usual ones.
pub fn setSuffix(n: usize, given: ?[]const u8, func: []const u8, not: bool) void {
    suffix_len = n;
    const old = suffix_chars;
    suffix_chars = if (given) |x| S.own(x) else null;
    if (old) |x| gpa.free(x);
    suffix_func = if (func.len > 0) S.own(func) else "";
    suffix_not = not;
    suffix_any = false;
}
pub fn addSuffixChar(ch: u8) void {
    const now = suffix_chars orelse S.getVar("ZLE_REMOVE_SUFFIX_CHARS") orelse " \t\n;&|";
    const any = suffix_chars == null or suffix_any;
    const old = suffix_chars;
    suffix_chars = std.mem.concat(gpa, u8, &.{ now, &.{ch} }) catch return;
    if (old) |x| gpa.free(x);
    suffix_any = any;
}
pub fn runNamed(name: []const u8) u8 {
    return run(name, &.{});
}
pub fn linesAbove() []const u8 {
    return prebuffer;
}
pub fn varedName() ?[]const u8 {
    return if (in_vared) vared_name else null;
}
pub var vared_name: []const u8 = "";
pub fn hideBelow() void {
    below.len = 0;
    below_rows = 0;
}
/// Show a question under the line. Yes?
pub fn askBelow(q: []const u8) bool {
    leave();
    write(q);
    asking = true;
    defer asking = false;
    const b = byte() orelse return false;
    const yes = b == 'y' or b == 'Y' or b == '\t';
    write(if (yes) "\r\x1b[K" else "\r\x1b[K\x1b[A");
    lost();
    return yes;
}
var asking = false; // a question is on the screen, not the line
pub fn againKeysAs(s: []const u8) void {
    unget(s);
}
pub fn print(s: []const u8) void {
    write(s);
}
