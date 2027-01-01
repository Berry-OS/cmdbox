// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh.zig - POSIX shell: variables, expansion, arithmetic, redirection, execution, builtins
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const Print = @import("sh_print.zig");
const B = @import("sh_bash.zig");
const Z = @import("sh_zsh.zig");
const G = @import("sh_glob.zig");
const C = @import("sh_zcmd.zig");
const X = @import("sh_zcomp.zig");
const L = @import("sh_zle.zig");
const test_applet = @import("test.zig");
const regex = @import("regex.zig");
const lc = @cImport(@cInclude("locale.h"));
const wc = @cImport(@cInclude("wctype.h"));
const c = @cImport({
    @cInclude("stdlib.h");
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("fnmatch.h");
    @cInclude("pwd.h");
    @cInclude("unistd.h");
    @cInclude("sys/resource.h");
    @cInclude("sys/times.h");
});

const A = u.alloc;
pub const Node = P.Node;

pub const ShErr = error{ Abort, OutOfMemory };

// ===================== state =====================
pub const Arr = struct {
    assoc: bool = false,
    keys: u.Vec([]const u8),
    vals: u.Vec([]const u8),
    table: []u32 = &.{}, // see arrSlot(); only for bigger associative arrays
};
pub const Var = struct {
    val: []const u8,
    exported: bool = false,
    readonly: bool = false,
    arr: ?*Arr = null,
    integer: bool = false,
    upper: bool = false,
    lower: bool = false,
    nameref: bool = false,
    // of zsh
    float: u8 = 0, // 'E' or 'F'
    digits: u8 = 0, // of a float, or the base of an integer
    justify: u8 = 0, // 'L', 'R' or 'Z'
    width: u16 = 0,
    unique: bool = false,
    local: bool = false,
    hide: bool = false,
    hideval: bool = false,

    fn shaped(v: Var) bool {
        return v.integer or v.upper or v.lower or v.float != 0 or v.width != 0;
    }
};

/// Names of zsh for the same parameter.
fn sameParameter(name: []const u8) []const u8 {
    if (name.len < 4) return name;
    if (name[0] == 'P' and std.mem.startsWith(u8, name, "PROMPT")) {
        if (name.len == 6) return "PS1";
        if (name.len == 7) return switch (name[6]) {
            '2' => "PS2",
            '3' => "PS3",
            '4' => "PS4",
            else => name,
        };
    } else if (std.mem.eql(u8, name, "prompt")) return "PS1" else if (std.mem.eql(u8, name, "RPS1")) return "RPROMPT";
    return name;
}

pub fn resolveRef(name: []const u8) []const u8 {
    if (zsh_mode) return sameParameter(name);
    var cur = name;
    var n: usize = 0;
    while (n < 8) : (n += 1) {
        const v = vars.get(cur) orelse return cur;
        if (!v.nameref or v.val.len == 0) return cur;
        cur = v.val;
    }
    return cur;
}
pub var vars: std.StringHashMapUnmanaged(Var) = .{};
pub var funcs: std.StringHashMapUnmanaged(*Node) = .{};
pub var func_source: std.StringHashMapUnmanaged([]const u8) = .{}; // the files they come from
var func_exported: std.StringHashMapUnmanaged(void) = .{};
pub var aliases: std.StringHashMapUnmanaged([]const u8) = .{};

/// Run as `bash`: its messages, startup files, variables and defaults.
pub var bash_mode = false;
/// Run as `zsh`; its own parts are in the sh_z*.zig files and sh_glob.zig.
pub var zsh_mode = false;
pub var script_name: []const u8 = "zsh"; // for messages and %N
/// POSIX behaviour (always for `sh`, with `set -o posix` for `bash`): some errors end the shell,
/// assignments before special builtins stay, aliases work in scripts.
pub var posix = true;

/// A function call or a sourced file, or the script itself at the bottom.
/// first: the line where it begins, file_line: the same in the file (zsh)
const Frame = struct { name: []const u8, source: []const u8, line: u32, first: u32 = 0, file_line: u32 = 0, eval: bool = false, zero: ?[]const u8 = null };
pub var frames = u.Vec(Frame).init(A);
var func_line: std.StringHashMapUnmanaged(u32) = .{};
/// The function or file that runs, without the eval that is in it (zsh).
pub fn topFrame() ?*Frame {
    var k = frames.items.len;
    while (k > 0) : (k -= 1) if (!frames.items[k - 1].eval) return &frames.items[k - 1];
    return null;
}
/// Lines are counted from the start of the function or of the text of eval.
pub fn lineNow() u32 {
    return if (frames.items.len > 0) cur_line -| frames.items[frames.items.len - 1].first else cur_line;
}
/// The line in the file for one of the innermost frame.
pub fn fileLine(line: u32) u32 {
    if (frames.items.len == 0) return line;
    const f = frames.items[frames.items.len - 1];
    if (u.same(f.name, "source") or u.same(f.name, "main")) return line;
    return (f.file_line + line) -| @intFromBool(f.eval);
}
pub var cur_source: []const u8 = "";
var run_depth: u32 = 0; // nested runText(): eval, traps, command substitutions
var last_arg: []const u8 = "";
var cur_cmd: ?*Node = null; // for $BASH_COMMAND
var cur_cmd_text: []const u8 = "";
pub var subshell_level: u32 = 0;

fn messagePrefix() []const u8 {
    const S = struct {
        var buf: [600]u8 = undefined;
    };
    if (!bash_mode) return "sh: ";
    const name = if (cur_source.len > 0) cur_source else if (cmd_mode) arg0 else "bash";
    const short = name[0..@min(name.len, 500)];
    return if (interactive and cur_source.len == 0) "bash: " else u.bufPrint(&S.buf, "{s}: line {d}: ", .{ short, @max(cur_line, 1) }) catch "bash: ";
}
/// f:cd:3: - where a message of zsh comes from; `builtin` may be empty.
fn zshPrefix(buf: []u8, builtin: []const u8) []const u8 {
    var name = script_name;
    var line = cur_line;
    if (frames.items.len > 0) {
        const f = frames.items[frames.items.len - 1];
        if (std.mem.eql(u8, f.name, "source")) name = f.source else if (!std.mem.eql(u8, f.name, "main")) {
            name = f.name;
            line -|= f.first;
        }
    }
    const top = interactive and frames.items.len == 0;
    var w = u.Vec(u8).init(A);
    defer w.deinit();
    if (!top or builtin.len == 0) {
        w.pushSlice(name[0..@min(name.len, 400)]);
        w.push(':');
    }
    if (builtin.len > 0) {
        w.pushSlice(builtin[0..@min(builtin.len, 60)]);
        w.push(':');
    }
    if (line > 0 and !top) {
        u.putUint(&w, line, 10, 0, '0');
        w.push(':');
    }
    w.push(' ');
    @memcpy(buf[0..w.items.len], w.items);
    return buf[0..w.items.len];
}
/// A message of a builtin command of zsh.
pub fn warnFrom(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [600]u8 = undefined;
    u.errf("{s}" ++ fmt ++ "\n", .{zshPrefix(&buf, name)} ++ args);
}
/// What the kernel says, as zsh writes it.
pub fn lowerErr(e: linux.E) []const u8 {
    const T = struct {
        var buf: [100]u8 = undefined;
    };
    const t = u.strerr(e);
    const n = @min(t.len, T.buf.len);
    @memcpy(T.buf[0..n], t[0..n]);
    if (n > 0) T.buf[0] = std.ascii.toLower(T.buf[0]);
    return T.buf[0..n];
}

/// A message of the shell itself on stderr.
pub var hush = false; // errors are not shown
pub fn serr(comptime fmt: []const u8, args: anytype) void {
    if (hush) return;
    if (zsh_mode) return warnFrom("", fmt, args);
    u.errf("{s}" ++ fmt ++ "\n", .{messagePrefix()} ++ args);
}

pub var pos_args: u.Vec([]const u8) = undefined;
pub var arg0: []const u8 = "sh";
pub var last_status: u8 = 0;
var shell_pid: i32 = 0;
var last_bg: i32 = 0;
pub var cur_line: u32 = 0;
pub var interactive = false;
pub var in_subshell = false;
pub var func_depth: u32 = 0;
var loop_depth: u32 = 0;
var noerr: u32 = 0;
var rand_state: u32 = 0;
var rand_last: u32 = 0;
pub var optind_pos: usize = 0;

// options
pub var opt_e = false;
var opt_E = false;
var trap_err_depth: u32 = 0; // func_depth where the ERR trap was set
pub var opt_u = false;
pub var opt_f = false;
pub var opt_x = false;
pub var opt_v = false;
pub var opt_n = false;
pub var opt_C = false;
pub var opt_a = false;
pub var opt_pipefail = false;
pub var opt_B = true; // brace expansion
var opt_T = false; // functions inherit the DEBUG and RETURN traps
var opt_h = true;
var opt_P = false;
var opt_k = false;
pub var opt_m = false;
var opt_b = false;
var opt_t = false;
var opt_priv = false;
pub var opt_H = false; // history expansion with !
pub var opt_history = false;
var opt_emacs = false;
var opt_vi = false;
pub var opt_ignoreeof = false;
var opt_comments = true;
var opt_nolog = false;

const SetOpt = struct { name: []const u8, ch: u8, on: *bool };
pub const set_opts = [_]SetOpt{
    .{ .name = "allexport", .ch = 'a', .on = &opt_a },
    .{ .name = "braceexpand", .ch = 'B', .on = &opt_B },
    .{ .name = "emacs", .ch = 0, .on = &opt_emacs },
    .{ .name = "errexit", .ch = 'e', .on = &opt_e },
    .{ .name = "errtrace", .ch = 'E', .on = &opt_E },
    .{ .name = "functrace", .ch = 'T', .on = &opt_T },
    .{ .name = "hashall", .ch = 'h', .on = &opt_h },
    .{ .name = "histexpand", .ch = 'H', .on = &opt_H },
    .{ .name = "history", .ch = 0, .on = &opt_history },
    .{ .name = "ignoreeof", .ch = 0, .on = &opt_ignoreeof },
    .{ .name = "interactive-comments", .ch = 0, .on = &opt_comments },
    .{ .name = "keyword", .ch = 'k', .on = &opt_k },
    .{ .name = "monitor", .ch = 'm', .on = &opt_m },
    .{ .name = "noclobber", .ch = 'C', .on = &opt_C },
    .{ .name = "noexec", .ch = 'n', .on = &opt_n },
    .{ .name = "noglob", .ch = 'f', .on = &opt_f },
    .{ .name = "nolog", .ch = 0, .on = &opt_nolog },
    .{ .name = "notify", .ch = 'b', .on = &opt_b },
    .{ .name = "nounset", .ch = 'u', .on = &opt_u },
    .{ .name = "onecmd", .ch = 't', .on = &opt_t },
    .{ .name = "physical", .ch = 'P', .on = &opt_P },
    .{ .name = "pipefail", .ch = 0, .on = &opt_pipefail },
    .{ .name = "posix", .ch = 0, .on = &posix },
    .{ .name = "privileged", .ch = 'p', .on = &opt_priv },
    .{ .name = "verbose", .ch = 'v', .on = &opt_v },
    .{ .name = "vi", .ch = 0, .on = &opt_vi },
    .{ .name = "xtrace", .ch = 'x', .on = &opt_x },
};
pub var pipestatus: [64]u8 = @splat(0);
pub var pipestatus_n: usize = 1;
pub var start_time: i64 = 0;
/// $SECONDS of zsh: it may be a float, and local to a function.
pub const Seconds = struct {
    inner: bool = false, // a local one, also in the functions called from there
    start: i128 = 0, // ns
    float: u8 = 0,
    digits: u8 = 0,
    local: bool = false,

    pub fn now() i128 {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
    pub fn set(s: *Seconds, value: []const u8) void {
        const x = std.fmt.parseFloat(f64, value) catch 0;
        if (@abs(x) > 1e15) return;
        s.start = now() - @as(i128, @intFromFloat((if (s.float == 0) @trunc(x) else x) * std.time.ns_per_s));
    }
    fn get(s: Seconds, a: std.mem.Allocator) []const u8 {
        const d = now() - s.start;
        if (s.float == 0) return fmtU(a, @as(i64, @intCast(@divFloor(d, std.time.ns_per_s))));
        const text = std.fmt.allocPrint(a, "{d}", .{@as(f64, @floatFromInt(d)) / std.time.ns_per_s}) catch return "0";
        return Z.shaped(a, .{ .val = "", .float = s.float, .digits = s.digits }, text);
    }
};
pub var seconds = Seconds{};

const Flow = enum { none, break_, continue_, return_, exit_, discard }; // discard: see fatal()
pub var flow: Flow = .none;
var flow_n: u32 = 0;

// traps
var trap_cmd: [65]?[]const u8 = @splat(null);
var trap_ign: [65]bool = @splat(false);
var trap_exit: ?[]const u8 = null;
var trap_err: ?[]const u8 = null;
var trap_debug: ?[]const u8 = null;
var trap_debug_depth: usize = 0; // functions and files around the place where it was set
var pending_sigs: u64 = 0;
var running_trap = false;

// background jobs
const JobState = enum { running, stopped, done };
const Job = struct {
    pid: i32,
    status: ?u8,
    num: u32 = 0,
    state: JobState = .running,
    cmd: []const u8 = "",
    pids: []i32 = &.{},
    stopsig: u8 = 20,
    notified: bool = false,
};
pub var jobs = u.Vec(Job).init(A);

fn sigHandler(sig: linux.SIG) callconv(.c) void {
    const n: u32 = @intFromEnum(sig);
    if (n > 0 and n < 64) pending_sigs |= (@as(u64, 1) << @intCast(n));
}

// ===================== variables =====================
pub const validName = P.Parser.validName;

fn copyVar(v: ?Var) ?Var {
    var c0 = v orelse return null;
    if (c0.arr) |from| {
        const ar = newArr(from.assoc);
        for (from.keys.items, from.vals.items) |k, x| {
            ar.keys.push(own(k));
            ar.vals.push(own(x));
        }
        if (from.table.len > 0) arrRehash(ar, from.table.len);
        c0.arr = ar;
        arrSync(&c0);
    } else c0.val = own(c0.val);
    return c0;
}

// Ownership: a variable owns its value, or its array (then `val` aliases element 0); the
// variable table owns its keys, pos_args its strings. All of it comes from A.
pub fn own(text: []const u8) []const u8 {
    return A.dupe(u8, text) catch @panic("oom");
}
fn freeArr(ar: *Arr) void {
    for (ar.keys.items) |k| A.free(k);
    for (ar.vals.items) |x| A.free(x);
    ar.keys.deinit();
    ar.vals.deinit();
    A.free(ar.table);
    A.destroy(ar);
}
fn freeVar(v: Var) void {
    if (v.arr) |ar| freeArr(ar) else A.free(v.val);
}
/// Replace whatever `v` holds by the array `ar`.
pub fn setArr(v: *Var, ar: *Arr) void {
    freeVar(v.*);
    v.arr = ar;
    arrSync(v);
}
pub fn dropVar(name: []const u8) void {
    const e = vars.fetchRemove(name);
    u.unsetVar(name);
    if (e) |kv| {
        freeVar(kv.value);
        A.free(kv.key);
    }
}
/// Put back what copyVar() saved.
pub const Named = struct { name: []const u8, v: Var };
/// Takes a variable out of the table, for `putVar` to put back.
pub fn takeVar(name: []const u8) ?Named {
    const e = vars.fetchRemove(name) orelse return null;
    return .{ .name = e.key, .v = e.value };
}
pub fn putVar(x: Named) void {
    if (vars.fetchRemove(x.name)) |e| {
        freeVar(e.value);
        A.free(e.key);
    }
    vars.put(A, x.name, x.v) catch @panic("oom");
}
fn restoreVar(name: []const u8, old: ?Var) void {
    defer if (zsh_mode and old != null) {
        var arena = takeArena();
        defer giveArena(&arena);
        Z.changed(arena.allocator(), name);
    };
    const v = old orelse return dropVar(name);
    if (vars.getPtr(name)) |p| {
        freeVar(p.*);
        p.* = v;
    } else vars.put(A, own(name), v) catch @panic("oom");
}

pub fn ownArgs(args: []const []const u8) u.Vec([]const u8) {
    var list = u.Vec([]const u8).init(A);
    for (args) |x| list.push(own(x));
    return list;
}
/// Takes over `list`; the previous parameters are freed.
pub fn setArgs(list: u.Vec([]const u8)) void {
    for (pos_args.items) |x| A.free(x);
    pos_args.deinit();
    pos_args = list;
}

pub fn newArr(assoc: bool) *Arr {
    const p = A.create(Arr) catch @panic("oom");
    p.* = .{ .assoc = assoc, .keys = u.Vec([]const u8).init(A), .vals = u.Vec([]const u8).init(A) };
    return p;
}

/// Position of the first entry of an indexed array whose subscript is not below `n`.
/// These are kept in numeric order, and mostly without gaps.
fn arrLower(ar: *const Arr, n: i64) usize {
    const keys = ar.keys.items;
    var lo: usize = 0;
    var hi = keys.len;
    if (hi == 0 or arrIndex(keys[hi - 1]) < n) return hi;
    if (n >= 0 and n < hi) {
        const at: usize = @intCast(n);
        if (arrIndex(keys[at]) == n) return at;
    }
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (arrIndex(keys[mid]) < n) lo = mid + 1 else hi = mid;
    }
    return lo;
}
fn arrIndex(key: []const u8) i64 {
    return std.fmt.parseInt(i64, key, 10) catch 0;
}

/// Open-addressing table of an associative array: position + 1 of each key, 0 = empty.
fn arrSlot(ar: *const Arr, key: []const u8) *u32 {
    const mask = ar.table.len - 1;
    var h: usize = @truncate(std.hash.Wyhash.hash(0, key));
    while (true) : (h += 1) {
        const slot = &ar.table[h & mask];
        if (slot.* == 0 or std.mem.eql(u8, ar.keys.items[slot.* - 1], key)) return slot;
    }
}
fn arrRehash(ar: *Arr, size: usize) void {
    if (ar.table.len != size) {
        A.free(ar.table);
        ar.table = A.alloc(u32, size) catch @panic("oom");
    }
    @memset(ar.table, 0);
    for (ar.keys.items, 1..) |k, at| arrSlot(ar, k).* = @intCast(at);
}

pub fn arrFind(ar: *const Arr, key: []const u8) ?usize {
    if (ar.table.len > 0) {
        const at = arrSlot(ar, key).*;
        return if (at == 0) null else at - 1;
    }
    if (!ar.assoc) {
        const at = arrLower(ar, arrIndex(key));
        return if (at < ar.keys.items.len and std.mem.eql(u8, ar.keys.items[at], key)) at else null;
    }
    for (ar.keys.items, 0..) |k, i| if (std.mem.eql(u8, k, key)) return i;
    return null;
}

pub fn arrPut(ar: *Arr, key: []const u8, val: []const u8) void {
    const v = own(val);
    if (arrFind(ar, key)) |i| {
        A.free(ar.vals.items[i]);
        ar.vals.items[i] = v;
        return;
    }
    const n = ar.keys.items.len;
    const at = if (ar.assoc) n else arrLower(ar, arrIndex(key));
    ar.keys.push(own(key));
    ar.vals.push(v);
    for ([_][][]const u8{ ar.keys.items, ar.vals.items }) |list| if (at < n) {
        const last = list[n];
        u.move([]const u8, list[at + 1 ..], list[at..n]);
        list[at] = last;
    };
    if (!ar.assoc or n < 15) return;
    if (2 * (n + 1) > ar.table.len) arrRehash(ar, @max(64, 2 * ar.table.len)) else arrSlot(ar, key).* = @intCast(n + 1);
}

pub fn arrDel(ar: *Arr, key: []const u8) void {
    const i = arrFind(ar, key) orelse return;
    A.free(ar.keys.items[i]);
    A.free(ar.vals.items[i]);
    for ([_]*u.Vec([]const u8){ &ar.keys, &ar.vals }) |list| {
        u.move([]const u8, list.items[i..], list.items[i + 1 ..]);
        list.pop();
    }
    if (ar.table.len > 0) arrRehash(ar, ar.table.len);
}

fn arrNext(ar: *const Arr) i64 {
    if (!ar.assoc) return if (ar.keys.items.len == 0) 0 else arrIndex(ar.keys.items[ar.keys.items.len - 1]) + 1;
    var m: i64 = -1;
    for (ar.keys.items) |k| m = @max(m, arrIndex(k));
    return m + 1;
}

pub fn arrSync(v: *Var) void {
    if (v.arr) |ar| v.val = if (arrFind(ar, "0")) |i| ar.vals.items[i] else "";
}

pub fn caseAttr(a: std.mem.Allocator, v: Var, val: []const u8) []const u8 {
    var out = val;
    if (zsh_mode) out = Z.shaped(a, v, val) else if (v.integer) out = fmtU(a, arithText(a, val) orelse 0);
    if (v.upper or v.lower) {
        const b = a.dupe(u8, out) catch return out;
        for (b) |*ch| ch.* = if (v.upper) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
        out = b;
    }
    return out;
}

pub fn getOrCreateVar(name: []const u8) ?*Var {
    if (vars.getPtr(name)) |p| return p;
    const key = A.dupe(u8, name) catch return null;
    vars.put(A, key, .{ .val = "" }) catch return null;
    return vars.getPtr(name);
}

fn subKey(a: std.mem.Allocator, ar: ?*const Arr, sub: []const u8) ?[]const u8 {
    if (ar != null and ar.?.assoc) return wordText(a, sub, false) catch null;
    var n = arithText(a, sub) orelse {
        discard("{s}: bad array subscript", .{sub}) catch {};
        return null;
    };
    if (n < 0) {
        n += if (ar) |x| arrNext(x) else 1;
        if (n < 0) {
            serr("{s}: bad array subscript", .{sub});
            return null;
        }
    }
    return fmtU(a, n);
}

fn lookupElem(a: std.mem.Allocator, name0: []const u8, sub: []const u8) ?[]const u8 {
    const name = resolveRef(name0);
    if (dynArray(a, name)) |vals| {
        var n = arithText(a, sub) orelse return null;
        if (n < 0) n += @intCast(vals.len);
        return if (n >= 0 and n < vals.len) vals[@intCast(n)] else null;
    }
    const v = vars.get(name) orelse return null;
    if (v.arr) |ar| {
        const k = subKey(a, ar, sub) orelse return null;
        return if (arrFind(ar, k)) |i| ar.vals.items[i] else null;
    }
    const n = arithText(a, sub) orelse return null;
    return if (n == 0) v.val else null;
}

/// Arrays that the shell itself keeps.
fn dynArray(a: std.mem.Allocator, name: []const u8) ?[]const []const u8 {
    const eq = std.mem.eql;
    if (name.len < 6 or name.len > 11) return null;
    var vals = u.Vec([]const u8).init(a);
    if (eq(u8, name, "PIPESTATUS")) {
        for (pipestatus[0..pipestatus_n]) |x| vals.push(fmtU(a, x));
        return vals.items;
    }
    const part: u8 = if (eq(u8, name, "FUNCNAME")) 'f' else if (eq(u8, name, "BASH_SOURCE")) 's' else if (eq(u8, name, "BASH_LINENO")) 'l' else 0;
    if (part != 0) {
        var k = frames.items.len;
        // outside of functions there is no FUNCNAME
        if (part == 'f' and k == 1 and eq(u8, frames.items[0].name, "main")) return vals.items;
        while (k > 0) {
            k -= 1;
            const fr = frames.items[k];
            vals.push(switch (part) {
                'f' => fr.name,
                's' => fr.source,
                else => fmtU(a, fr.line),
            });
        }
        return vals.items;
    }
    if (!bash_mode) return null;
    if (eq(u8, name, "GROUPS")) {
        var ids: [256]linux.gid_t = undefined;
        const n = linux.getgroups(ids.len, &ids);
        if (u.ok(n)) for (ids[0..n]) |g| vals.push(fmtU(a, g));
        return vals.items;
    }
    if (eq(u8, name, "DIRSTACK")) {
        vals.push(curDir(a));
        vals.pushSlice(dstack.items);
        return vals.items;
    }
    return null;
}

/// Is it set, for [[ -v name ]] and `test -v name`?
fn isSet(a: std.mem.Allocator, arg: []const u8) bool {
    if (splitSubscript(arg)) |ss| {
        if (ss.rest.len > 0) return false;
        if (ss.sub.len == 1 and (ss.sub[0] == '@' or ss.sub[0] == '*')) {
            if (vars.get(resolveRef(ss.name))) |v| if (v.arr) |ar| if (ar.assoc and arrFind(ar, ss.sub) != null) return true;
            return arrayValues(a, ss.name).len > 0;
        }
        return lookupElem(a, ss.name, ss.sub) != null;
    }
    if (vars.get(resolveRef(arg))) |v| if (v.arr) |ar| return arrFind(ar, "0") != null;
    return lookup(a, arg) != null;
}
fn testHook(op: u8, arg: []const u8) bool {
    var arena = takeArena();
    defer giveArena(&arena);
    return switch (op) {
        'v' => isSet(arena.allocator(), arg),
        'o' => optEnabled(arg),
        else => if (vars.get(arg)) |v| v.nameref else false,
    };
}

/// The variable `name` (already resolved) as an array that can be written to.
fn elemTarget(name: []const u8) ?*Var {
    if (!validName(name)) {
        serr("`{s}': not a valid identifier", .{name});
        return null;
    }
    const existed = vars.contains(name);
    const v = getOrCreateVar(name) orelse return null;
    if (v.readonly) {
        serr("{s}: readonly variable", .{name});
        return null;
    }
    if (v.arr == null) {
        const ar0 = newArr(false);
        if (existed) arrPut(ar0, "0", v.val);
        setArr(v, ar0);
    }
    return v;
}

/// lookupElem() for expansions: a subscript that cannot be evaluated is an error.
fn elemText(a: std.mem.Allocator, name: []const u8, sub: []const u8) ShErr!?[]const u8 {
    return lookupElem(a, name, sub) orelse if (flow != .none) error.Abort else null;
}

fn setElem(a: std.mem.Allocator, name0: []const u8, sub: []const u8, val: []const u8, append: bool) bool {
    if (zsh_mode) return Z.setPart(a, name0, sub, .{ .s = val }, append) catch false;
    const name = resolveRef(name0);
    const v = (elemTarget(name) orelse return false).*;
    const ar = v.arr.?;
    const k = subKey(a, ar, sub) orelse return false;
    var nv = val;
    if (append) {
        const cur: []const u8 = if (arrFind(ar, k)) |i| ar.vals.items[i] else "";
        if (v.integer) {
            nv = fmtU(a, (arithText(a, cur) orelse 0) +% (arithText(a, val) orelse 0));
        } else nv = u.allocPrint(a, "{s}{s}", .{ cur, val }) catch return false;
    }
    arrPut(ar, k, caseAttr(a, v, nv));
    // looked up again: evaluating the subscript or the value may have created variables
    arrSync(vars.getPtr(name).?);
    return true;
}

/// split the inside of `( ... )` into raw words
pub fn splitArrayWords(a: std.mem.Allocator, body: []const u8) []const []const u8 {
    var out = u.Vec([]const u8).init(a);
    var i: usize = 0;
    while (i < body.len) {
        const ch = body[i];
        if (ch == ' ' or ch == '\t' or ch == '\n') {
            i += 1;
            continue;
        }
        if (ch == '#') {
            while (i < body.len and body[i] != '\n') i += 1;
            continue;
        }
        const st = i;
        if (ch == '[') if (P.oldArith(body, i)) |end| {
            // [some key]=value
            if (end < body.len and body[end] == '=' or end + 1 < body.len and body[end] == '+' and body[end + 1] == '=') i = end;
        };
        while (i < body.len and !(body[i] == ' ' or body[i] == '\t' or body[i] == '\n')) {
            const k = body[i];
            if (k == '\\' or k == '\'' or k == '"' or k == '`' or k == '$') i = skipQuotedRaw(body, i) else i += 1;
        }
        out.push(body[st..i]);
    }
    return out.items;
}

fn assignArray(a: std.mem.Allocator, name0: []const u8, body: []const u8, append: bool) bool {
    if (zsh_mode) return Z.listAssign(a, name0, body, append) catch false;
    const name = resolveRef(name0);
    if (!validName(name)) {
        serr("`{s}': not a valid identifier", .{name});
        return false;
    }
    const v = getOrCreateVar(name) orelse return false;
    if (v.readonly) {
        serr("{s}: readonly variable", .{name});
        return false;
    }
    const assoc = if (v.arr) |x| x.assoc else false;
    var ar: *Arr = undefined;
    if (append and v.arr != null) ar = v.arr.? else {
        ar = newArr(assoc);
        if (append and v.val.len > 0) arrPut(ar, "0", v.val);
    }
    // the words may use the old value: a=("${a[@]}" more)
    const kind = v.*;
    var cursor: i64 = arrNext(ar);
    var pair_key: ?[]const u8 = null; // m=(key value ...)
    for (splitArrayWords(a, body)) |w| {
        if (w.len > 1 and w[0] == '[') {
            var depth: usize = 0;
            var rb: ?usize = null;
            for (w, 0..) |ch, ix| {
                if (ch == '[') depth += 1 else if (ch == ']') {
                    depth -= 1;
                    if (depth == 0) {
                        rb = ix;
                        break;
                    }
                }
            }
            if (rb) |r| if (r + 1 < w.len and (w[r + 1] == '=' or (w[r + 1] == '+' and r + 2 < w.len and w[r + 2] == '='))) {
                const app = w[r + 1] == '+';
                const valraw = w[r + 2 + @as(usize, @intFromBool(app)) ..];
                const val = expandOne(a, valraw, true) catch return false;
                const k = subKey(a, ar, w[1..r]) orelse return false;
                if (app) {
                    const cur: []const u8 = if (arrFind(ar, k)) |ix| ar.vals.items[ix] else "";
                    arrPut(ar, k, u.allocPrint(a, "{s}{s}", .{ cur, val }) catch return false);
                } else arrPut(ar, k, caseAttr(a, kind, val));
                if (!assoc) cursor = (std.fmt.parseInt(i64, k, 10) catch 0) + 1;
                continue;
            };
        }
        const items = expandWords(a, &.{w}, false) catch return false;
        for (items) |it| {
            if (assoc) {
                if (pair_key) |k| arrPut(ar, k, caseAttr(a, kind, it));
                pair_key = if (pair_key == null) it else null;
                continue;
            }
            arrPut(ar, fmtU(a, cursor), caseAttr(a, kind, it));
            cursor += 1;
        }
    }
    if (pair_key) |k| arrPut(ar, k, "");
    const target = getOrCreateVar(name) orelse return false;
    if (target.arr != ar) setArr(target, ar);
    arrSync(target);
    return true;
}

fn isPlainAssign(as: P.Assign) bool {
    if (as.append) return false;
    if (std.mem.indexOfScalar(u8, as.name, '[') != null) return false;
    if (as.value.len >= 2 and as.value[0] == '(' and as.value[as.value.len - 1] == ')') return false;
    return true;
}

fn applyAssign(a: std.mem.Allocator, as: P.Assign) bool {
    if (zsh_mode) return Z.assign(a, as);
    const br = std.mem.indexOfScalar(u8, as.name, '[');
    if (br == null and as.value.len >= 2 and as.value[0] == '(' and as.value[as.value.len - 1] == ')')
        return assignArray(a, as.name, as.value[1 .. as.value.len - 1], as.append);
    const val = expandOne(a, as.value, true) catch return false;
    if (br) |b| {
        if (as.name[as.name.len - 1] != ']') return false;
        return setElem(a, as.name[0..b], as.name[b + 1 .. as.name.len - 1], val, as.append);
    }
    return setVar(as.name, if (as.append) appended(a, as.name, val) else val);
}
/// The value after NAME+=VAL.
fn appended(a: std.mem.Allocator, name: []const u8, val: []const u8) []const u8 {
    const cur = getVar(name) orelse "";
    const isint = if (vars.get(name)) |x| x.integer else false;
    if (isint) return fmtU(a, (arithText(a, cur) orelse 0) +% (arithText(a, val) orelse 0));
    return std.mem.concat(a, u8, &.{ cur, val }) catch @panic("oom");
}

pub fn getVar(name0: []const u8) ?[]const u8 {
    if (!zsh_mode) { // one lookup for a variable that is no nameref
        const v = vars.get(name0) orelse return null;
        if (!v.nameref or v.val.len == 0) return v.val;
    }
    const name = resolveRef(name0);
    if (vars.get(name)) |v| return v.val;
    return null;
}

/// Variables that do something when they are assigned to.
fn assigned(name: []const u8, value: []const u8) bool {
    if (zsh_mode and L.owns(name)) return L.set(name, value);
    if (std.mem.eql(u8, name, "RANDOM")) {
        rand_state = @truncate(@as(u64, @bitCast(parseInt(value) orelse 0)));
        rand_last = 0;
        return true;
    }
    if (std.mem.eql(u8, name, "SECONDS")) {
        if (zsh_mode) seconds.set(value) else start_time = u.nowSecs() - (parseInt(value) orelse 0);
        return true;
    }
    if (std.mem.eql(u8, name, "PATH")) hashed.clearRetainingCapacity();
    return false;
}

/// The generator behind $RANDOM: bash's, so that a seed gives the same numbers.
pub fn nextRandom() u32 {
    while (true) {
        if (rand_state == 0) rand_state = 123459876;
        const s: i64 = @as(i32, @bitCast(rand_state));
        const t = 16807 * @rem(s, 127773) - 2836 * @divTrunc(s, 127773);
        rand_state = @truncate(@as(u64, @bitCast(if (t < 0) t + 0x7fffffff else t)));
        const v = ((rand_state >> 16) ^ (rand_state & 65535)) & 32767;
        if (v == rand_last) continue;
        rand_last = v;
        return v;
    }
}

pub fn setVar(name0: []const u8, value0: []const u8) bool {
    const name = resolveRef(name0);
    if (name.len >= 4 and assigned(name, value0)) return true;
    var value = value0;
    var arena = takeArena();
    defer giveArena(&arena);
    var have = vars.getPtr(name);
    if (have) |ev| if (ev.shaped()) {
        value = caseAttr(arena.allocator(), ev.*, value0);
        have = vars.getPtr(name); // evaluating it may have added variables
    };
    const val = A.dupe(u8, value) catch return false;
    if (have) |p| {
        if (p.readonly) {
            A.free(val);
            if (zsh_mode) return readonlyError(name) == 0;
            serr("{s}: readonly variable", .{name});
            return false;
        }
        if (zsh_mode) if (p.arr) |ar| {
            // it becomes a scalar
            freeArr(ar);
            p.arr = null;
            p.val = "";
        };
        if (p.arr) |ar| {
            defer A.free(val);
            arrPut(ar, "0", val);
            arrSync(p);
            return true;
        }
        const old = p.val;
        p.val = val;
        if (old.len > 0) A.free(old);
        if (p.exported or std.mem.eql(u8, name, "PATH")) syncEnv(name, val, p.exported);
        if (zsh_mode) Z.changed(arena.allocator(), name);
        return true;
    }
    const key = A.dupe(u8, name) catch return false;
    vars.put(A, key, .{ .val = val, .exported = opt_a }) catch return false;
    if (std.mem.eql(u8, name, "PATH") or opt_a) syncEnv(name, val, opt_a);
    if (zsh_mode) Z.changed(arena.allocator(), name);
    return true;
}
pub fn readonlyError(name: []const u8) u8 {
    _ = fatal(1, "read-only variable: {s}", .{name}) catch {};
    return 1;
}

fn syncEnv(name: []const u8, val: []const u8, exported: bool) void {
    if (exported) u.setEnv(name, val) else u.setVar(name, val);
}

pub fn unsetVar(name: []const u8) bool {
    if (vars.getPtr(name)) |p| {
        if (p.readonly) {
            if (zsh_mode) return readonlyError(name) == 0;
            serr("{s}: readonly variable", .{name});
            return false;
        }
        dropVar(name);
    }
    return true;
}

fn markExport(name: []const u8, value: ?[]const u8) bool {
    if (value) |v| if (!setVar(name, v)) return false;
    if (vars.getPtr(name)) |p| {
        p.exported = true;
        u.setEnv(name, p.val);
    } else {
        const key = A.dupe(u8, name) catch return false;
        vars.put(A, key, .{ .val = "", .exported = true }) catch return false;
    }
    return true;
}

pub fn fmtU(a: std.mem.Allocator, v: anytype) []const u8 {
    return u.allocPrint(a, "{d}", .{v}) catch "";
}

fn optString(a: std.mem.Allocator) []const u8 {
    var o = u.Vec(u8).init(a);
    for ("abefhikmnptuvxBCEHPT") |ch| {
        if (ch == 'i' and interactive) o.push(ch);
        for (set_opts) |so| if (so.ch == ch and so.on.*) o.push(ch);
    }
    if (cmd_string_mode) o.push('c');
    if (from_stdin) o.push('s');
    return o.items;
}

/// value of a parameter by name (special parameters included); null if unset
pub fn lookup(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (name.len == 1) {
        switch (name[0]) {
            '?' => return fmtU(a, last_status),
            '$' => return fmtU(a, shell_pid),
            '!' => return if (last_bg != 0) fmtU(a, last_bg) else null,
            '#' => return fmtU(a, pos_args.items.len),
            '-' => return if (zsh_mode) Z.optionString(a) else optString(a),
            '0' => return zeroName(),
            '1'...'9' => {
                const i = name[0] - '1';
                return if (i < pos_args.items.len) pos_args.items[i] else null;
            },
            else => {},
        }
    }
    if (name.len > 1 and std.ascii.isDigit(name[0])) {
        const i = std.fmt.parseInt(usize, name, 10) catch return null;
        if (i == 0) return zeroName();
        return if (i - 1 < pos_args.items.len) pos_args.items[i - 1] else null;
    }
    if (std.mem.eql(u8, name, "LINENO")) return fmtU(a, if (zsh_mode) lineNow() else cur_line);
    if (std.mem.eql(u8, name, "RANDOM")) return fmtU(a, nextRandom());
    if (std.mem.eql(u8, name, "PPID")) return fmtU(a, c.getppid());
    if (name.len == 1 and name[0] == '_') return last_arg;
    if (getVar(name)) |gv| return gv;
    if (zsh_mode) if (C.variable(a, name)) |v| return v;
    if (!zsh_mode) if (dynArray(a, name)) |vals| return if (vals.len > 0) vals[0] else null;
    if (name.len >= 3) {
        if (bash_mode) if (bashVariable(a, name)) |v| return v;
        if (std.mem.eql(u8, name, "UID")) return fmtU(a, c.getuid());
        if (std.mem.eql(u8, name, "EUID")) return fmtU(a, c.geteuid());
        if (std.mem.eql(u8, name, "BASHPID")) return fmtU(a, c.getpid());
        if (std.mem.eql(u8, name, "SECONDS")) return if (zsh_mode) seconds.get(a) else fmtU(a, u.nowSecs() - start_time);
        if (std.mem.eql(u8, name, "EPOCHSECONDS")) return fmtU(a, u.nowSecs());
        if (std.mem.eql(u8, name, "OSTYPE")) return "linux-gnu";
    }
    return null;
}

/// $0; in functions and sourced files of zsh it is their name.
pub fn zeroName() []const u8 {
    if (zsh_mode and Z.opt(.functionargzero)) if (topFrame()) |f| {
        if (f.zero) |z| return z;
        if (std.mem.eql(u8, f.name, "source")) return f.source;
        if (!std.mem.eql(u8, f.name, "main")) return f.name;
    };
    return arg0;
}

fn bashVariable(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "BASH_COMMAND")) return if (cur_cmd) |n| nodeText(a, n) else cur_cmd_text;
    if (eq(u8, name, "BASH_SUBSHELL")) return fmtU(a, subshell_level);
    if (eq(u8, name, "EPOCHREALTIME")) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        return u.allocPrint(a, "{d}.{d:0>6}", .{ @as(i64, ts.sec), @as(u32, @intCast(@divTrunc(ts.nsec, 1000))) }) catch null;
    }
    if (eq(u8, name, "SRANDOM")) {
        var v: u32 = 0;
        _ = linux.getrandom(std.mem.asBytes(&v), 4, 0);
        return fmtU(a, v);
    }
    if (eq(u8, name, "SHELLOPTS") or eq(u8, name, "BASHOPTS")) {
        var o = u.Vec(u8).init(a);
        if (name[0] == 'S') {
            for (set_opts) |so| if (so.on.*) {
                o.pushSlice(so.name);
                o.push(':');
            };
        } else for (shopt_names, shopt_on) |nm, on| if (on) {
            o.pushSlice(nm);
            o.push(':');
        };
        o.pop();
        return o.items;
    }
    return null;
}

/// The characters of IFS.
pub const Ifs = struct {
    set: []const u8,
    wide: bool = false, // some take more than one byte
    bytes: std.StaticBitSet(256) = .initEmpty(),

    pub fn get() Ifs {
        const set = getVar("IFS") orelse " \t\n";
        var self = Ifs{ .set = set, .wide = isWide(set) };
        for (set) |ch| self.bytes.set(ch);
        return self;
    }
    /// How many bytes the separator at `at` has; 0: none there.
    pub inline fn sepLen(self: *const Ifs, text: []const u8, at: usize) usize {
        return if (!self.wide or text[at] < 0x80) @intFromBool(self.bytes.isSet(text[at])) else self.wideSepLen(text, at);
    }
    fn wideSepLen(self: *const Ifs, text: []const u8, at: usize) usize {
        const ch = text[at..][0..charLen(text, at, true)];
        var k: usize = 0;
        while (k < self.set.len) {
            const n = charLen(self.set, k, true);
            if (std.mem.eql(u8, self.set[k..][0..n], ch)) return n;
            k += n;
        }
        return 0;
    }
    /// What "$*" puts between the parameters.
    pub fn first(self: Ifs) []const u8 {
        return if (self.set.len == 0) "" else self.set[0..charLen(self.set, 0, self.wide)];
    }
};
pub fn isBlank(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n';
}

// ===================== expansion =====================
pub const Field = struct { buf: []u8, q: []bool };

/// Where a list comes from: ${a[@]} itself, changed by an operator, a part of it, its subscripts,
/// or ${!prefix@}. In places that take one word bash joins these in different ways.
const ListForm = enum { plain, changed, part, keys, names };

pub const Exp = struct {
    a: std.mem.Allocator,
    fields: u.Vec(Field),
    cur: u.Vec(u8),
    curq: u.Vec(bool),
    have: bool = false,
    split: bool = true,
    ended_ws: bool = false,
    assign: bool = false, // the value of an assignment or a here-string
    in_pattern: bool = false, // <( ) is not a command in the patterns of zsh
    in_brace: bool = false, // in the word of ${x:-word}, where quotes work inside quotes too
    lead_blank: bool = false, // nothing but blanks so far
    lead_empty: bool = false, // the first field is an empty one that such blanks and a separator made
    has_list: bool = false, // $* or $@ was in the word
    done: bool = false, // zsh: ${^a} has taken care of the rest of the word
    literal: bool = false, // zsh: what commands print is no pattern
    fans: ?[]const Field = null, // zsh: the beginnings that "${(@)^a}" gave to what is in cur

    pub fn init(a: std.mem.Allocator, split: bool) Exp {
        return .{ .a = a, .fields = u.Vec(Field).init(a), .cur = u.Vec(u8).init(a), .curq = u.Vec(bool).init(a), .split = split, .literal = zsh_mode and !Z.opt(.globsubst) };
    }
    /// zsh: from one element of a list to the next
    pub fn nextWord(self: *Exp) void {
        if (self.split) self.finish() else self.addQ(" ", true);
    }

    pub fn finish(self: *Exp) void {
        if (!self.have) return;
        if (self.fans) |fans| {
            self.fans = null;
            const end = Field{ .buf = self.cur.items, .q = self.curq.items };
            for (fans) |f| self.fields.push(self.fused(f, end));
        } else self.fields.push(.{ .buf = self.cur.items, .q = self.curq.items });
        self.cur = u.Vec(u8).init(self.a);
        self.curq = u.Vec(bool).init(self.a);
        self.have = false;
    }

    fn fused(self: *Exp, x: Field, y: Field) Field {
        if (y.buf.len == 0) return x;
        return .{ .buf = std.mem.concat(self.a, u8, &.{ x.buf, y.buf }) catch @panic("oom"), .q = std.mem.concat(self.a, bool, &.{ x.q, y.q }) catch @panic("oom") };
    }
    /// Every element becomes a word of its own with the text before and after it.
    pub fn fan(self: *Exp, list: []const []const u8, quoted: bool) void {
        var o = u.Vec(Field).init(self.a);
        const here = Field{ .buf = self.cur.items, .q = self.curq.items };
        for (self.fans orelse &[_]Field{.{ .buf = &.{}, .q = &.{} }}) |f| for (list) |x| {
            const q = self.a.alloc(bool, x.len) catch return;
            @memset(q, quoted);
            o.push(self.fused(self.fused(f, here), .{ .buf = self.a.dupe(u8, x) catch return, .q = q }));
        };
        self.fans = o.items;
        self.cur = u.Vec(u8).init(self.a);
        self.curq = u.Vec(bool).init(self.a);
        self.have = true;
    }

    pub fn addQ(self: *Exp, text: []const u8, quoted: bool) void {
        self.cur.pushSlice(text);
        self.curq.pushN(quoted, text.len);
        self.have = true;
        self.ended_ws = false;
    }

    /// unquoted text subject to IFS splitting
    fn addSplit(self: *Exp, text: []const u8) void {
        if (!self.split) {
            self.addQ(text, self.literal);
            return;
        }
        const ifs = Ifs.get();
        if (ifs.set.len == 0) {
            if (text.len > 0) self.addQ(text, self.literal);
            return;
        }
        var at: usize = 0;
        while (at < text.len) {
            const start = at;
            var sep: usize = 0;
            while (at < text.len) : (at += if (ifs.wide) charLen(text, at, true) else 1) {
                sep = ifs.sepLen(text, at);
                if (sep > 0) break;
            }
            if (at > start) self.addQ(text[start..at], self.literal);
            if (at == text.len) break;
            if (isBlank(text[at])) {
                if (self.have) {
                    self.finish();
                    self.ended_ws = true;
                } else if (self.fields.items.len == 0) self.lead_blank = true;
            } else {
                if (self.have) {
                    self.finish();
                } else if (!self.ended_ws) {
                    if (self.fields.items.len == 0 and self.lead_blank) self.lead_empty = true;
                    self.fields.push(.{ .buf = &.{}, .q = &.{} });
                }
                self.ended_ws = false;
            }
            at += sep;
        }
    }

    /// The fields of a finished word. bash makes no empty one of what comes before a leading
    /// separator with blanks if there is a $* or $@ in the word.
    fn words(self: *Exp) []const Field {
        self.finish();
        return self.fields.items[@intFromBool(self.has_list and self.lead_empty)..];
    }

    /// From one parameter of "$@" to the next: a new word, or a space where there is only one.
    fn nextQuoted(self: *Exp, form: ListForm) void {
        if (self.split) self.finish() else self.addQ(if (self.assign and form != .plain) ifsOrSpace() else " ", true);
    }

    /// What comes between two parameters or array elements in an unquoted $* (`star`) or $@.
    fn between(self: *Exp, star: bool, form: ListForm) void {
        if (!self.split) return self.addQ(if (star) Ifs.get().first() else if (self.assign and form == .names) ifsOrSpace() else " ", false);
        const sep = Ifs.get().first();
        if (sep.len == 0) self.finish() else self.addSplit(sep);
    }
    fn ifsOrSpace() []const u8 {
        const sep = Ifs.get().first();
        return if (sep.len == 0) " " else sep;
    }
};

pub fn homeOf(user: []const u8) ?[]const u8 {
    if (user.len == 0) return getVar("HOME") orelse if (c.getpwuid(c.getuid())) |pw| std.mem.sliceTo(pw.*.pw_dir, 0) else null;
    if (zsh_mode) if (C.namedDir(user)) |d| return d;
    if (zsh_mode and user.len > 0) if (C.stackDir(user)) |d| return d;
    if (std.mem.eql(u8, user, "+")) return getVar("PWD");
    if (std.mem.eql(u8, user, "-")) return getVar("OLDPWD");
    if (c.getpwnam(u.zstr(user))) |pw| return std.mem.sliceTo(pw.*.pw_dir, 0);
    return null;
}

pub var cmd_mode = false; // sh -c: errors that end it give 127 (in a subshell 1, as in bash)
fn fatalCode() u8 {
    return if (zsh_mode) 1 else if (cmd_mode and !opt_e) 127 else 1;
}

/// An error in an expansion ends a script (as POSIX asks and `bash --posix` does) or a subshell;
/// an interactive shell only gives up the rest of the line, see runText().
pub fn fatal(status0: u8, comptime fmt: []const u8, args: anytype) ShErr {
    if (flow == .none) serr(fmt, args); // else already reported
    giveUp(if (status0 == 127) fatalCode() else status0);
    return error.Abort;
}
/// Like fatal() in POSIX mode; bash itself only gives up the line.
fn lineError(comptime fmt: []const u8, args: anytype) ShErr {
    return if (posix) fatal(127, fmt, args) else discard(fmt, args);
}
pub var brace_text: []const u8 = ""; // what is inside of the ${} being expanded
pub fn badSubst() ShErr {
    if (zsh_mode) return fatal(1, "bad substitution", .{});
    return if (bash_mode) lineError("${{{s}}}: bad substitution", .{brace_text}) else lineError("bad substitution", .{});
}
fn giveUpLine(status: u8) void {
    giveUp(status);
    if (!posix and !in_subshell and flow == .exit_) flow = .discard;
}
pub fn unbound(name: []const u8) ShErr {
    return if (bash_mode) fatal(127, "{s}: unbound variable", .{name}) else fatal(127, "{s}: parameter not set", .{name});
}
/// Unlike the others this one gives 127 under `set -e` too.
fn badArith() ShErr {
    if (zsh_mode) return error.Abort;
    if (!posix) {
        if (!arith_reported and flow == .none) serr("arithmetic syntax error in expression", .{});
        arith_reported = false;
        giveUpLine(1);
        return error.Abort;
    }
    if (flow == .none) serr("arithmetic expression error", .{});
    giveUp(if (cmd_mode) 127 else 1);
    return error.Abort;
}
/// The same for what POSIX does not know (array subscripts, ${v:offset:length}): bash gives up
/// only the line in a script too.
fn discard(comptime fmt: []const u8, args: anytype) ShErr {
    if (flow == .none) {
        serr(fmt, args);
        giveUp(1);
        if (!in_subshell) flow = .discard;
    }
    return error.Abort;
}
/// The next giveUp() ends a script whatever is around it: ${x:?}.
pub var failed_hard = false;
/// An error of zsh ends what eval, source or a trap runs, and not more than that.
fn contained(st: u8, then: u8) u8 {
    if (!zsh_mode or flow != .discard or last_status == 130) return st;
    flow = .none;
    return then;
}
pub fn giveUp(status: u8) void {
    if (flow != .none) return;
    last_status = status;
    // zsh: eval, source and traps keep an error to themselves, see contained()
    flow = if (interactive and !in_subshell or zsh_mode and !failed_hard) .discard else .exit_;
    failed_hard = false;
    flow_n = status;
}

/// The word of ${x:-word} and ${x:+word}.
fn expandAlternative(e: *Exp, word: []const u8, dq: bool) ShErr!void {
    const outer = e.in_brace;
    e.in_brace = true;
    defer e.in_brace = outer;
    return expandInto(e, word, dq, false);
}

pub fn expandInto(e: *Exp, raw: []const u8, dq_in: bool, assign: bool) ShErr!void {
    var i: usize = 0;
    var dq = dq_in;
    var dq_start_have = e.have;
    var dq_added = false;
    var saw_at_zero = false;
    // ${x:+-p "$x"}: what is written in the word is split at $IFS as well, not only what its expansions give
    const splits_literal = e.in_brace and e.split and !zsh_mode;
    if (!dq and raw.len > 0 and raw[0] == '~') {
        // tilde prefix
        var j: usize = 1;
        while (j < raw.len and raw[j] != '/' and (!assign or raw[j] != ':')) j += 1;
        const user = raw[1..j];
        var plain = true;
        for (user) |ch| if (ch == '\'' or ch == '"' or ch == '\\' or ch == '$' or ch == '`') {
            plain = false;
        };
        if (plain) {
            if (homeOf(user)) |h| {
                e.addQ(h, true);
                i = j;
            } else if (zsh_mode and user.len > 0 and (std.ascii.isDigit(user[0]) or user.len > 1 and (user[0] == '+' or user[0] == '-'))) {
                return fatal(1, "not enough directory stack entries.", .{});
            } else if (zsh_mode and Z.opt(.nomatch) and user.len > 0 and validName(user)) return fatal(1, "no such user or named directory: {s}", .{user});
        }
    }
    if (zsh_mode and e.split and !dq and !assign and raw.len > 1 and raw[0] == '=' and Z.opt(.equals)) {
        if (raw[1] == '(') {
            // =(command): a file with what it prints
            if (P.closing(e.a, raw, 1, false)) |end| {
                e.addQ(try tempSubst(e.a, raw[2 .. end - 1]), true);
                i = end;
            }
        } else {
            const name = try expandOne(e.a, raw[1..], false);
            const path = findCmd(e.a, name, getVar("PATH") orelse "") orelse return fatal(1, "{s} not found", .{name});
            return e.addQ(path, true);
        }
    }
    while (i < raw.len) {
        const ch = raw[i];
        if (zsh_mode and ch == '<' and !dq) if (P.rangeEnd(raw, i)) |end| {
            e.addQ(raw[i..end], false); // <1-9>, also before "("
            i = end;
            continue;
        };
        if ((ch == '<' or ch == '>') and !dq and !(zsh_mode and (e.in_brace or e.in_pattern)) and i + 1 < raw.len and raw[i + 1] == '(') {
            if (P.closing(e.a, raw, i + 1, false)) |end| {
                const j = end - 1;
                const path = try procSubst(e.a, raw[i + 2 .. j], ch == '<');
                e.addQ(path, true);
                i = j + 1;
                continue;
            }
        }
        switch (ch) {
            '\\' => {
                if (i + 1 >= raw.len) {
                    e.addQ("\\", true);
                    i += 1;
                } else if (raw[i + 1] == '\n') {
                    i += 2;
                } else if (dq) {
                    const n = raw[i + 1];
                    if (n == '$' or n == '`' or n == '"' or n == '\\' or n == '}' and e.in_brace) {
                        e.addQ(raw[i + 1 .. i + 2], true);
                        dq_added = true;
                        i += 2;
                    } else {
                        e.addQ("\\", true);
                        dq_added = true;
                        i += 1;
                    }
                } else {
                    e.addQ(raw[i + 1 .. i + 2], true);
                    i += 2;
                }
            },
            '\'' => {
                if (dq) {
                    e.addQ("'", true);
                    dq_added = true;
                    i += 1;
                } else {
                    var j = i + 1;
                    while (j < raw.len and raw[j] != '\'') j += 1;
                    e.addQ(raw[i + 1 .. j], true);
                    i = @min(j + 1, raw.len);
                }
            },
            '"' => {
                if (dq == dq_in and !dq_in) {
                    // opening
                    dq = true;
                    dq_start_have = e.have;
                    dq_added = false;
                    saw_at_zero = false;
                    e.have = true;
                    i += 1;
                } else if (dq and !dq_in) {
                    dq = false;
                    if (!dq_added and saw_at_zero) e.have = dq_start_have;
                    i += 1;
                } else {
                    if (!e.in_brace) e.addQ("\"", true);
                    i += 1;
                }
            },
            '$' => {
                if (zsh_mode and i + 1 < raw.len and (raw[i + 1] != '\'' or dq) and raw[i + 1] != '(' and raw[i + 1] != '[') {
                    i = try Z.dollar(e, raw, i, dq, &dq_added, &saw_at_zero);
                    if (e.done) return;
                } else i = try expandDollar(e, raw, i, dq, &dq_added, &saw_at_zero);
            },
            '`' => {
                var j = i + 1;
                var body = u.Vec(u8).init(e.a);
                while (j < raw.len and raw[j] != '`') {
                    if (raw[j] == '\\' and j + 1 < raw.len and (raw[j + 1] == '$' or raw[j + 1] == '`' or raw[j + 1] == '\\')) {
                        j += 1;
                    }
                    body.push(raw[j]);
                    j += 1;
                }
                const out = try cmdSubst(e.a, body.items);
                if (dq) {
                    e.addQ(out, true);
                    if (out.len > 0) dq_added = true;
                } else e.addSplit(out);
                i = @min(j + 1, raw.len);
            },
            ':' => {
                if (splits_literal and !dq) e.addSplit(":") else e.addQ(":", dq);
                if (dq) dq_added = true;
                i += 1;
                if (assign and !dq and i < raw.len and raw[i] == '~') {
                    var j: usize = i + 1;
                    while (j < raw.len and raw[j] != '/' and raw[j] != ':') j += 1;
                    if (homeOf(raw[i + 1 .. j])) |h| {
                        e.addQ(h, true);
                        i = j;
                    }
                }
            },
            else => {
                if (splits_literal and !dq) {
                    const n = @min(charLen(raw, i, true), raw.len - i);
                    e.addSplit(raw[i..][0..n]);
                    i += n;
                    continue;
                }
                // plain literal: quoted flag false unless inside double quotes
                e.cur.push(ch);
                e.curq.push(dq);
                e.have = true;
                e.ended_ws = false;
                if (dq) dq_added = true;
                i += 1;
            },
        }
    }
}

pub fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// What $'...' stands for.
pub fn ansiText(a: std.mem.Allocator, raw: []const u8) []const u8 {
    var j: usize = 0;
    var o = u.Vec(u8).init(a);
    while (j < raw.len) {
        if (raw[j] != '\\' or j + 1 >= raw.len) {
            o.push(raw[j]);
            j += 1;
            continue;
        }
        j += 1;
        const ec = raw[j];
        j += 1;
        switch (ec) {
            'a' => o.push(7),
            'b' => o.push(8),
            'e', 'E' => o.push(27),
            'f' => o.push(12),
            'n' => o.push('\n'),
            'r' => o.push('\r'),
            't' => o.push('\t'),
            'v' => o.push(11),
            '\\', '\'', '"', '?' => o.push(ec),
            'c' => {
                if (j < raw.len) {
                    o.push(if (raw[j] == '?') 127 else raw[j] & 31);
                    j += 1;
                }
            },
            'x' => {
                var v: u32 = 0;
                var cnt: usize = 0;
                while (j < raw.len and cnt < 2) : (cnt += 1) {
                    const d = std.fmt.charToDigit(raw[j], 16) catch break;
                    v = v * 16 + d;
                    j += 1;
                }
                o.push(@intCast(v & 0xff));
            },
            'u', 'U' => {
                var v: u32 = 0;
                var cnt: usize = 0;
                const lim: usize = if (ec == 'u') 4 else 8;
                while (j < raw.len and cnt < lim) : (cnt += 1) {
                    const d = std.fmt.charToDigit(raw[j], 16) catch break;
                    v = v * 16 + d;
                    j += 1;
                }
                var ub: [4]u8 = undefined;
                const l = std.unicode.utf8Encode(@intCast(v), &ub) catch 0;
                o.pushSlice(ub[0..l]);
            },
            '0'...'7' => {
                var v: u32 = ec - '0';
                var cnt: usize = 1;
                while (j < raw.len and cnt < 3 and raw[j] >= '0' and raw[j] <= '7') : (cnt += 1) {
                    v = v * 8 + (raw[j] - '0');
                    j += 1;
                }
                o.push(@intCast(v & 0xff));
            },
            else => {
                o.push('\\');
                o.push(ec);
            },
        }
    }
    return o.items;
}

pub fn quotedOrFail(a: std.mem.Allocator, text: []const u8) ShErr![]const u8 {
    var e = Exp.init(a, false);
    try expandInto(&e, text, true, false);
    e.finish();
    return if (e.fields.items.len > 0) e.fields.items[0].buf else "";
}
/// The expansions that happen inside of double quotes.
pub fn quotedText(a: std.mem.Allocator, text: []const u8) []const u8 {
    return quotedOrFail(a, text) catch {
        if (flow == .discard) flow = .none;
        return "";
    };
}

fn expandDollar(e: *Exp, raw: []const u8, start: usize, dq: bool, dq_added: *bool, saw_at_zero: *bool) ShErr!usize {
    var i = start + 1;
    if (i >= raw.len) {
        e.addQ("$", dq);
        return i;
    }
    const n = raw[i];
    if (n == '"' and !dq) return i; // $"..." is "..." without translations
    if (n == '\'' and !dq) {
        var j = i + 1;
        while (j < raw.len and raw[j] != '\'') j += if (raw[j] == '\\') 2 else 1;
        j = @min(j, raw.len);
        e.addQ(ansiText(e.a, raw[i + 1 .. j]), true);
        return @min(j + 1, raw.len);
    }
    if (n == '[' and (bash_mode or zsh_mode)) if (P.oldArith(raw, i)) |end| {
        // $[ ... ] is the old way to write $(( ... ))
        const s = try arithValue(e.a, try quotedOrFail(e.a, raw[i + 1 .. end - 1]));
        if (dq) {
            e.addQ(s, true);
            dq_added.* = true;
        } else e.addSplit(s);
        return end;
    };
    if (n == '(') {
        if (i + 1 < raw.len and raw[i + 1] == '(') {
            // arithmetic $(( ... ))
            var depth: usize = 0;
            var j = i;
            while (j < raw.len) : (j += 1) {
                if (raw[j] == '(') depth += 1 else if (raw[j] == ')') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            // raw[i..=j] is "(( expr ))" possibly with an extra ')' pairing
            if (j >= raw.len or j < i + 3 or raw[j - 1] != ')') {
                // not arithmetic: treat as command substitution of a subshell
            } else {
                const expr = raw[i + 2 .. j - 1];
                var tmp = Exp.init(e.a, false);
                try expandInto(&tmp, expr, true, false);
                tmp.finish();
                const text = if (tmp.fields.items.len > 0) tmp.fields.items[0].buf else "";
                const s = try arithValue(e.a, text);
                if (dq) {
                    e.addQ(s, true);
                    if (s.len > 0) dq_added.* = true;
                } else e.addSplit(s);
                return j + 1;
            }
        }
        // command substitution
        var depth: usize = 0;
        var j = i;
        while (j < raw.len) : (j += 1) {
            const ch = raw[j];
            if (ch == '(') depth += 1 else if (ch == ')') {
                depth -= 1;
                if (depth == 0) break;
            } else if (ch == '\'') {
                j += 1;
                while (j < raw.len and raw[j] != '\'') j += 1;
            } else if (ch == '"') {
                j += 1;
                while (j < raw.len and raw[j] != '"') {
                    if (raw[j] == '\\') j += 1;
                    j += 1;
                }
            } else if (ch == '\\') j += 1;
        }
        if (P.closing(e.a, raw, i, dq)) |end| j = end - 1;
        const body = raw[i + 1 .. @min(j, raw.len)];
        const out = try cmdSubst(e.a, body);
        if (dq) {
            e.addQ(out, true);
            if (out.len > 0) dq_added.* = true;
        } else e.addSplit(out);
        return @min(j + 1, raw.len);
    }
    if (n == '{') {
        var depth: usize = 0;
        var j = i;
        while (j < raw.len) : (j += 1) {
            const ch = raw[j];
            if (ch == '{') depth += 1 else if (ch == '}') {
                depth -= 1;
                if (depth == 0) break;
            } else if (ch == '\'' and !dq) {
                j += 1;
                while (j < raw.len and raw[j] != '\'') j += 1;
            } else if (ch == '\\') j += 1;
        }
        if (P.closing(e.a, raw, i, dq)) |end| j = end - 1;
        const body = raw[i + 1 .. @min(j, raw.len)];
        if (body.len > 0 and std.mem.indexOfScalar(u8, " \t\n|", body[0]) != null) {
            const out = try hereSubst(e.a, body);
            if (dq) {
                e.addQ(out, true);
                if (out.len > 0) dq_added.* = true;
            } else e.addSplit(out);
            return @min(j + 1, raw.len);
        }
        const outer = brace_text;
        brace_text = body;
        try expandBrace(e, body, dq, dq_added, saw_at_zero);
        brace_text = outer;
        return @min(j + 1, raw.len);
    }
    // $name, $1, $?, $@ ...
    var name: []const u8 = undefined;
    if (isNameChar(n) and !std.ascii.isDigit(n)) {
        var j = i;
        while (j < raw.len and isNameChar(raw[j])) j += 1;
        name = raw[i..j];
        i = j;
    } else if (std.ascii.isDigit(n)) {
        name = raw[i .. i + 1];
        i += 1;
    } else if (std.mem.indexOfScalar(u8, "@*#?$!-", n) != null) {
        name = raw[i .. i + 1];
        i += 1;
    } else {
        e.addQ("$", dq);
        return i;
    }
    try addParam(e, name, dq, dq_added, saw_at_zero);
    return i;
}

fn arithValue(a: std.mem.Allocator, text: []const u8) ShErr![]const u8 {
    if (zsh_mode) return Z.arithResult(a, text);
    return fmtU(a, evalArith(a, text) catch return badArith());
}
/// The index after the $'...' that starts at `at`.
pub fn skipDollarQuote(s: []const u8, at: usize) usize {
    var i = at + 2;
    while (i < s.len and s[i] != '\'') i += if (s[i] == '\\') 2 else 1;
    return @min(i + 1, s.len);
}
/// The index after the ${...} that starts at `at`; `dq`: inside of double quotes.
pub fn skipQuotedRawIn(raw: []const u8, at: usize, dq: bool) usize {
    return P.closing(A, raw, at + 1, dq) orelse skipQuotedRaw(raw, at);
}

fn addParam(e: *Exp, name: []const u8, dq: bool, dq_added: *bool, saw_at_zero: *bool) ShErr!void {
    if (name.len == 1 and (name[0] == '@' or name[0] == '*')) return emitList(e, pos_args.items, name[0] == '*', dq, dq_added, saw_at_zero, .plain);
    const v = lookup(e.a, name);
    if (v == null and opt_u) {
        return unbound(name);
    }
    const val = v orelse "";
    if (dq) {
        e.addQ(val, true);
        if (val.len > 0) dq_added.* = true; // else beside an empty "$@" it does not make a word
    } else e.addSplit(val);
}

pub fn patternFrom(a: std.mem.Allocator, word: []const u8, dq: bool) ShErr![]const u8 {
    var tmp = Exp.init(a, false);
    tmp.in_pattern = true;
    try expandInto(&tmp, word, dq, false);
    tmp.finish();
    var o = u.Vec(u8).init(a);
    for (tmp.fields.items) |f| {
        if (zsh_mode) {
            o.pushSlice(G.escaped(a, f));
            continue;
        }
        for (f.buf, 0..) |ch, k| {
            if (f.q[k] and std.mem.indexOfScalar(u8, "*?[]\\!", ch) != null) o.push('\\');
            o.push(ch);
        }
    }
    return o.items;
}

fn wordText(a: std.mem.Allocator, word: []const u8, dq: bool) ShErr![]const u8 {
    var tmp = Exp.init(a, false);
    tmp.in_brace = true;
    try expandInto(&tmp, word, dq, false);
    tmp.finish();
    var o = u.Vec(u8).init(a);
    for (tmp.fields.items, 0..) |f, idx| {
        if (idx > 0) o.push(' ');
        o.pushSlice(f.buf);
    }
    return o.items;
}

/// The new text of ${name/pattern/text}; `amps` are the places of an unquoted &, which bash
/// replaces with what matched.
fn replacement(a: std.mem.Allocator, word: []const u8, dq: bool, amps: *[]const usize) ShErr![]const u8 {
    if (!bash_mode or std.mem.indexOfAny(u8, word, "&$`") == null or !shoptGet("patsub_replacement")) return wordText(a, word, dq);
    // quotes count here even inside of "${...}"
    var tmp = Exp.init(a, false);
    tmp.in_brace = true;
    try expandInto(&tmp, word, false, false);
    tmp.finish();
    var o = u.Vec(u8).init(a);
    var at = u.Vec(usize).init(a);
    for (tmp.fields.items, 0..) |f, idx| {
        if (idx > 0) o.push(' ');
        var k: usize = 0;
        while (k < f.buf.len) : (k += 1) {
            if (!f.q[k] and f.buf[k] == '\\' and k + 1 < f.buf.len and f.buf[k + 1] == '&') {
                k += 1;
            } else if (f.buf[k] == '&' and !f.q[k]) at.push(o.items.len);
            o.push(f.buf[k]);
        }
    }
    amps.* = at.items;
    return o.items;
}
fn putReplacement(o: *u.Vec(u8), text: []const u8, amps: []const usize, match: []const u8) void {
    var from: usize = 0;
    for (amps) |k| {
        o.pushSlice(text[from..k]);
        o.pushSlice(match);
        from = k + 1;
    }
    o.pushSlice(text[from..]);
}

var sh_extglob = false;

fn hasExt(pat: []const u8) bool {
    var i: usize = 1;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '(' and std.mem.indexOfScalar(u8, "?*+@!", pat[i - 1]) != null and (i < 2 or pat[i - 2] != '\\')) return true;
    }
    return false;
}

var no_case = false; // for matching file names with nocaseglob

fn posixMatch(pat: []const u8, text: []const u8) bool {
    _ = isWide(pat) or isWide(text); // follow the locale
    var stack = std.heap.stackFallback(1024, A);
    const a = stack.get();
    const p = a.dupeZ(u8, pat) catch return false;
    defer a.free(p);
    const t = a.dupeZ(u8, text) catch return false;
    defer a.free(t);
    return c.fnmatch(p.ptr, t.ptr, if (no_case) c.FNM_CASEFOLD else 0) == 0;
}

fn fnmAlwaysExt(pat: []const u8, text: []const u8) bool {
    if (hasExt(pat)) return extMatch(pat, text);
    return posixMatch(pat, text);
}

pub fn fnm(pat: []const u8, text: []const u8) bool {
    if (sh_extglob and hasExt(pat)) return extMatch(pat, text);
    return posixMatch(pat, text);
}

fn extClose(pat: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < pat.len) : (i += 1) {
        switch (pat[i]) {
            '\\' => i += 1,
            '[' => {
                var j = i + 1;
                if (j < pat.len and (pat[j] == '!' or pat[j] == '^')) j += 1;
                if (j < pat.len and pat[j] == ']') j += 1;
                while (j < pat.len and pat[j] != ']') j += 1;
                if (j < pat.len) i = j;
            },
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// next top-level alternative of an extglob group body
fn extNextAlt(inner: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* > inner.len) return null;
    const st = pos.*;
    var depth: usize = 0;
    var i = st;
    while (i < inner.len) : (i += 1) {
        switch (inner[i]) {
            '\\' => i += 1,
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
            },
            '|' => if (depth == 0) {
                pos.* = i + 1;
                return inner[st..i];
            },
            else => {},
        }
    }
    pos.* = inner.len + 1;
    return inner[st..];
}

fn extAnyAlt(inner: []const u8, text: []const u8) bool {
    var pos: usize = 0;
    while (extNextAlt(inner, &pos)) |alt| if (extMatch(alt, text)) return true;
    return false;
}

fn extBracket(pat: []const u8, pi: usize, ch: u8) ?struct { hit: bool, next: usize } {
    var j = pi + 1;
    var neg = false;
    if (j < pat.len and (pat[j] == '!' or pat[j] == '^')) {
        neg = true;
        j += 1;
    }
    var hit = false;
    var first = true;
    while (j < pat.len) {
        if (pat[j] == ']' and !first) return .{ .hit = hit != neg, .next = j + 1 };
        first = false;
        if (pat[j] == '[' and j + 1 < pat.len and pat[j + 1] == ':') {
            if (std.mem.indexOf(u8, pat[j + 2 ..], ":]")) |e| {
                const cls = pat[j + 2 .. j + 2 + e];
                const m = if (std.mem.eql(u8, cls, "alpha")) std.ascii.isAlphabetic(ch) else if (std.mem.eql(u8, cls, "digit")) std.ascii.isDigit(ch) else if (std.mem.eql(u8, cls, "alnum")) std.ascii.isAlphanumeric(ch) else if (std.mem.eql(u8, cls, "upper")) std.ascii.isUpper(ch) else if (std.mem.eql(u8, cls, "lower")) std.ascii.isLower(ch) else if (std.mem.eql(u8, cls, "space")) std.ascii.isWhitespace(ch) else if (std.mem.eql(u8, cls, "punct")) (std.ascii.isPrint(ch) and !std.ascii.isAlphanumeric(ch) and ch != ' ') else if (std.mem.eql(u8, cls, "xdigit")) std.ascii.isHex(ch) else false;
                if (m) hit = true;
                j += 2 + e + 2;
                continue;
            }
        }
        var lo = pat[j];
        if (lo == '\\' and j + 1 < pat.len) {
            j += 1;
            lo = pat[j];
        }
        if (j + 2 < pat.len and pat[j + 1] == '-' and pat[j + 2] != ']') {
            const hi = pat[j + 2];
            if (ch >= lo and ch <= hi) hit = true;
            j += 3;
        } else {
            if (ch == lo) hit = true;
            j += 1;
        }
    }
    return null;
}

fn extRepeat(pat: []const u8, inner: []const u8, rest: usize, text: []const u8, ti: usize, must_one: bool) bool {
    if (!must_one and emRec(pat, rest, text, ti)) return true;
    var k = ti + 1;
    while (k <= text.len) : (k += 1) {
        if (extAnyAlt(inner, text[ti..k]) and extRepeat(pat, inner, rest, text, k, false)) return true;
    }
    return false;
}

fn emRec(pat: []const u8, pi0: usize, text: []const u8, ti0: usize) bool {
    var pi = pi0;
    var ti = ti0;
    while (pi < pat.len) {
        const ch = pat[pi];
        if (std.mem.indexOfScalar(u8, "?*+@!", ch) != null and pi + 1 < pat.len and pat[pi + 1] == '(') {
            if (extClose(pat, pi + 1)) |cl| {
                const inner = pat[pi + 2 .. cl];
                const rest = cl + 1;
                switch (ch) {
                    '@', '?' => {
                        if (ch == '?' and emRec(pat, rest, text, ti)) return true;
                        var k = ti;
                        while (k <= text.len) : (k += 1) {
                            if (extAnyAlt(inner, text[ti..k]) and emRec(pat, rest, text, k)) return true;
                        }
                        return false;
                    },
                    '*' => return extRepeat(pat, inner, rest, text, ti, false),
                    '+' => return extRepeat(pat, inner, rest, text, ti, true),
                    else => {
                        var k = ti;
                        while (k <= text.len) : (k += 1) {
                            if (!extAnyAlt(inner, text[ti..k]) and emRec(pat, rest, text, k)) return true;
                        }
                        return false;
                    },
                }
            }
        }
        switch (ch) {
            '*' => {
                var k = ti;
                while (k <= text.len) : (k += 1) {
                    if (emRec(pat, pi + 1, text, k)) return true;
                }
                return false;
            },
            '?' => {
                if (ti >= text.len) return false;
                ti += 1;
                pi += 1;
            },
            '[' => {
                if (ti >= text.len) return false;
                if (extBracket(pat, pi, text[ti])) |b| {
                    if (!b.hit) return false;
                    ti += 1;
                    pi = b.next;
                } else {
                    if (text[ti] != '[') return false;
                    ti += 1;
                    pi += 1;
                }
            },
            '\\' => {
                if (pi + 1 >= pat.len) return false;
                if (ti >= text.len or text[ti] != pat[pi + 1]) return false;
                ti += 1;
                pi += 2;
            },
            else => {
                if (ti >= text.len or text[ti] != ch) return false;
                ti += 1;
                pi += 1;
            },
        }
    }
    return ti == text.len;
}

fn extMatch(pat: []const u8, text: []const u8) bool {
    return emRec(pat, 0, text, 0);
}

/// Is `val` to be taken as UTF-8? (not worth asking for plain ASCII)
pub fn isWide(val: []const u8) bool {
    for (val) |b| if (b >= 0x80) return utf8Vars();
    return false;
}
/// Bytes in the character at `at`; an invalid byte is one of its own.
pub fn charLen(val: []const u8, at: usize, wide: bool) usize {
    if (!wide or val[at] < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(val[at]) catch return 1;
    if (at + n > val.len) return 1;
    return if (std.unicode.utf8ValidateSlice(val[at..][0..n])) n else 1;
}
/// Does a character start (or the text end) at `at`?
pub fn charEdge(val: []const u8, at: usize, wide: bool) bool {
    if (!wide or at == val.len or val[at] & 0xC0 != 0x80) return true;
    for (1..@as(usize, @min(at, 3)) + 1) |back| {
        if (val[at - back] & 0xC0 != 0x80) return charLen(val, at - back, wide) <= back;
    }
    return true;
}
pub fn charCount(val: []const u8) usize {
    if (!isWide(val)) return val.len;
    var n: usize = 0;
    var at: usize = 0;
    while (at < val.len) : (n += 1) at += charLen(val, at, true);
    return n;
}

fn removePrefix(val: []const u8, pat: []const u8, longest: bool) []const u8 {
    const wide = isWide(val);
    if (longest) {
        var k: usize = val.len + 1;
        while (k > 0) {
            k -= 1;
            if (charEdge(val, k, wide) and fnm(pat, val[0..k])) return val[k..];
        }
    } else {
        var k: usize = 0;
        while (k <= val.len) : (k += 1) if (charEdge(val, k, wide) and fnm(pat, val[0..k])) return val[k..];
    }
    return val;
}

fn removeSuffix(val: []const u8, pat: []const u8, longest: bool) []const u8 {
    const wide = isWide(val);
    if (longest) {
        var k: usize = 0;
        while (k <= val.len) : (k += 1) if (charEdge(val, k, wide) and fnm(pat, val[k..])) return val[0..k];
    } else {
        var k: usize = val.len + 1;
        while (k > 0) {
            k -= 1;
            if (charEdge(val, k, wide) and fnm(pat, val[k..])) return val[0..k];
        }
    }
    return val;
}

const Case = enum { upper, lower, toggle };
pub fn caseChange(a: std.mem.Allocator, val: []const u8, to: Case, all: bool, pat: []const u8) []const u8 {
    const wide = isWide(val);
    var o = u.Vec(u8).init(a);
    o.reserveExact(val.len);
    var at: usize = 0;
    while (at < val.len) {
        const ch = val[at..][0..charLen(val, at, wide)];
        at += ch.len;
        if (pat.len > 0 and !fnm(pat, ch)) {
            o.pushSlice(ch);
        } else if (ch.len == 1) {
            const up = to == .upper or to == .toggle and !std.ascii.isUpper(ch[0]);
            o.push(if (up) std.ascii.toUpper(ch[0]) else std.ascii.toLower(ch[0]));
        } else {
            const code = std.unicode.utf8Decode(ch) catch unreachable;
            const up = to == .upper or to == .toggle and wc.iswupper(code) == 0;
            const new: u32 = if (up) wc.towupper(code) else wc.towlower(code);
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(new), &buf) catch 0;
            o.pushSlice(if (n > 0) buf[0..n] else ch);
        }
        if (!all) break;
    }
    o.pushSlice(val[at..]);
    return o.items;
}

/// value transformations that work on one string: # % / ^ , @
/// Where the pattern of ${v/pattern/string} ends.
fn patternSlash(w: []const u8) ?usize {
    var i: usize = 0;
    while (i < w.len) : (i += 1) switch (w[i]) {
        '/' => return i,
        '\\' => i += 1,
        '\'', '"' => i = skipQuotedRaw(w, i) - 1,
        '$' => if (i + 1 < w.len and (w[i + 1] == '{' or w[i + 1] == '(')) {
            i = (P.closing(A, w, i + 1, false) orelse return null) - 1;
        },
        else => {},
    };
    return null;
}

/// ${name@op} for the operators that need more than the value.
fn transform(e: *Exp, name0: []const u8, sub: ?[]const u8, val: ?[]const u8, op: u8) ShErr![]const u8 {
    const a = e.a;
    const name = resolveRef(name0);
    const v = vars.get(name);
    switch (op) {
        'a', 'A' => {
            const flags = if (v) |x| declFlagString(a, x) else "--";
            const none = std.mem.eql(u8, flags, "--");
            if (op == 'a') return if (none) "" else flags[1..];
            const text = val orelse return if (none) "" else u.allocPrint(a, "declare {s} {s}", .{ flags, name }) catch "";
            const target = if (sub) |s| u.allocPrint(a, "{s}[{s}]", .{ name, s }) catch name else name;
            if (none) return u.allocPrint(a, "{s}={s}", .{ target, quoteAlways(a, text) }) catch "";
            return u.allocPrint(a, "declare {s} {s}={s}", .{ flags, target, quoteAlways(a, text) }) catch "";
        },
        'E' => return ansiText(a, val orelse return ""),
        'P' => return B.promptText(a, val orelse return ""),
        'Q', 'K', 'k' => return quoteAlways(a, val orelse return ""),
        'U', 'L', 'u', 'l' => return modVal(a, val orelse return "", '@', &.{op}, false),
        else => return badSubst(),
    }
}

fn modVal(a: std.mem.Allocator, val: []const u8, op: u8, word: []const u8, dq: bool) ShErr![]const u8 {
    switch (op) {
        '#', '%' => {
            var longest = false;
            var w = word;
            if (w.len > 0 and w[0] == op) {
                longest = true;
                w = w[1..];
            }
            const pat = try patternFrom(a, w, false);
            return if (op == '#') removePrefix(val, pat, longest) else removeSuffix(val, pat, longest);
        },
        '/' => {
            var all = false;
            var anchor: u8 = 0;
            var w = word;
            if (w.len > 0 and w[0] == '/') {
                all = true;
                w = w[1..];
            } else if (w.len > 0 and (w[0] == '#' or w[0] == '%')) {
                anchor = w[0];
                w = w[1..];
            }
            const slash = patternSlash(w);
            const pat = try patternFrom(a, if (slash) |sl| w[0..sl] else w, false);
            var amps: []const usize = &.{};
            const rep_s = try replacement(a, if (slash) |sl| w[sl + 1 ..] else "", dq, &amps);
            if (pat.len == 0 and anchor != 0) return std.mem.concat(a, u8, if (anchor == '#') &.{ rep_s, val } else &.{ val, rep_s }) catch @panic("oom");
            if (pat.len == 0) return val;
            if (val.len == 0) return if (fnm(pat, "")) rep_s else val;
            var o = u.Vec(u8).init(a);
            const wide = isWide(val);
            if (anchor == '#') {
                var l: usize = val.len + 1;
                while (l > 0) {
                    l -= 1;
                    if (l > 0 and charEdge(val, l, wide) and fnm(pat, val[0..l])) {
                        putReplacement(&o, rep_s, amps, val[0..l]);
                        o.pushSlice(val[l..]);
                        return o.items;
                    }
                }
                return val;
            }
            if (anchor == '%') {
                var st: usize = 0;
                while (st < val.len) : (st += 1) {
                    if (charEdge(val, st, wide) and fnm(pat, val[st..])) {
                        o.pushSlice(val[0..st]);
                        putReplacement(&o, rep_s, amps, val[st..]);
                        return o.items;
                    }
                }
                return val;
            }
            var idx: usize = 0;
            while (idx <= val.len) {
                var matched: ?usize = null;
                var l: usize = val.len - idx + 1;
                while (l > 0) {
                    l -= 1;
                    if (l > 0 and charEdge(val, idx + l, wide) and fnm(pat, val[idx .. idx + l])) {
                        matched = l;
                        break;
                    }
                }
                if (matched) |ml| {
                    putReplacement(&o, rep_s, amps, val[idx..][0..ml]);
                    idx += ml;
                    if (!all) {
                        o.pushSlice(val[idx..]);
                        break;
                    }
                } else {
                    const n = if (idx < val.len) charLen(val, idx, wide) else 1;
                    if (idx < val.len) o.pushSlice(val[idx..][0..n]);
                    idx += n;
                }
            }
            return o.items;
        },
        '^', ',', '~' => {
            var all = false;
            var w = word;
            if (w.len > 0 and w[0] == op) {
                all = true;
                w = w[1..];
            }
            const pat = try patternFrom(a, w, false);
            return caseChange(a, val, switch (op) {
                '^' => .upper,
                ',' => .lower,
                else => .toggle,
            }, all, pat);
        },
        '@' => {
            if (word.len == 0) return badSubst();
            switch (word[0]) {
                'Q' => return quoteSingle(a, val),
                'U' => return caseChange(a, val, .upper, true, ""),
                'L' => return caseChange(a, val, .lower, true, ""),
                'u' => return caseChange(a, val, .upper, false, ""),
                'l' => return caseChange(a, val, .lower, false, ""),
                else => return val,
            }
        },
        else => return val,
    }
}

fn emitList(e: *Exp, vals: []const []const u8, star: bool, dq: bool, dq_added: *bool, saw_at_zero: *bool, form: ListForm) void {
    if (dq and !star) {
        if (vals.len == 0) {
            saw_at_zero.* = true;
            return;
        }
        for (vals, 0..) |p, idx| {
            if (idx > 0) e.nextQuoted(form);
            e.addQ(p, true);
            e.have = true;
        }
        dq_added.* = true;
        return;
    }
    if (dq) {
        const sep = Ifs.get().first();
        var o = u.Vec(u8).init(e.a);
        for (vals, 0..) |p, idx| {
            if (idx > 0) o.pushSlice(sep);
            o.pushSlice(p);
        }
        e.addQ(o.items, true);
        if (o.items.len > 0) dq_added.* = true;
        return;
    }
    if (!e.in_brace and (form == .plain or form == .changed)) e.has_list = true;
    for (vals, 0..) |p, idx| {
        if (idx > 0) e.between(star, form);
        e.addSplit(p);
    }
}

pub fn arrayValues(a: std.mem.Allocator, name0: []const u8) []const []const u8 {
    const name = resolveRef(name0);
    var vals = u.Vec([]const u8).init(a);
    if (dynArray(a, name)) |list| return list;
    if (name.len == 1 and (name[0] == '@' or name[0] == '*')) {
        vals.pushSlice(pos_args.items);
        return vals.items;
    }
    if (vars.get(name)) |v| {
        if (v.arr) |ar| {
            vals.pushSlice(ar.vals.items);
        } else vals.push(v.val);
    }
    return vals.items;
}

/// The offset or length in ${v:offset:length}.
fn sliceNumber(a: std.mem.Allocator, text: []const u8, dq: bool) ShErr!i64 {
    return evalArith(a, std.mem.trim(u8, try wordText(a, text, dq), " ")) catch return discard("arithmetic expression error", .{});
}
/// ${v:offset[:length]} of a string; `rest` is what follows the first colon.
fn substring(a: std.mem.Allocator, val: []const u8, rest: []const u8, dq: bool) ShErr![]const u8 {
    const n: i64 = @intCast(charCount(val));
    const sc = std.mem.indexOfScalar(u8, rest, ':');
    var off = try sliceNumber(a, if (sc) |s| rest[0..s] else rest, dq);
    if (off < 0) off +|= n;
    if (off < 0 or off > n) return "";
    var end = n;
    if (sc) |s| {
        const l = try sliceNumber(a, rest[s + 1 ..], dq);
        end = if (l < 0) n +| l else @min(n, off +| l);
        if (end < off) return discard("{s}: substring expression < 0", .{std.mem.trim(u8, rest[s + 1 ..], " ")});
    }
    if (n == val.len) return val[@intCast(off)..@intCast(end)];
    var edge = [2]usize{ 0, 0 }; // characters to bytes
    var at: usize = 0;
    var k: i64 = 0;
    while (k < end) : (k += 1) {
        at += charLen(val, at, true);
        if (k + 1 == off) edge[0] = at;
    }
    edge[1] = at;
    return val[edge[0]..edge[1]];
}

fn expandArrayAll(e: *Exp, name: []const u8, star: bool, b: []const u8, dq: bool, dq_added: *bool, saw_at_zero: *bool) ShErr!void {
    const vals = arrayValues(e.a, name);
    if (b.len == 0) {
        emitList(e, vals, star, dq, dq_added, saw_at_zero, .plain);
        return;
    }
    if (b[0] == ':' and !(b.len > 1 and std.mem.indexOfScalar(u8, "-+=?", b[1]) != null)) {
        const positional = name.len == 1 and (name[0] == '@' or name[0] == '*');
        const special = !positional and dynArray(e.a, name) != null;
        const v = if (positional or special) null else vars.get(name);
        const arr = if (v) |x| x.arr else null;
        // a plain variable: ${x[@]:1:2} is ${x:1:2}
        if (v != null and arr == null) return addParamVal(e, try substring(e.a, v.?.val, b[1..], dq), dq, dq_added);
        const rest = b[1..];
        const sc = std.mem.indexOfScalar(u8, rest, ':');
        var off = try sliceNumber(e.a, if (sc) |x| rest[0..x] else rest, dq);
        var list = u.Vec([]const u8).init(e.a);
        if (positional) list.push(arg0);
        list.pushSlice(vals);
        const n: i64 = @intCast(list.items.len);
        const indexed = if (arr) |ar| !ar.assoc else false;
        // the offset is a subscript, not a position; associative arrays count from 1
        if (off < 0) off +|= if (indexed) arrNext(arr.?) else if (arr != null) n + 1 else n;
        const start: i64 = if (off < 0) n else if (indexed) @intCast(arrLower(arr.?, off)) else @min(n, if (arr != null) @max(off - 1, 0) else off);
        var end = n;
        if (sc) |x| {
            const l = try sliceNumber(e.a, rest[x + 1 ..], dq);
            if (l < 0) return discard("{s}: substring expression < 0", .{std.mem.trim(u8, rest[x + 1 ..], " ")});
            end = @min(n, start +| l);
        }
        emitList(e, list.items[@intCast(start)..@intCast(end)], star, dq, dq_added, saw_at_zero, .part);
        return;
    }
    {
        var colon = false;
        var bb = b;
        if (bb[0] == ':' and bb.len > 1 and std.mem.indexOfScalar(u8, "-+=?", bb[1]) != null) {
            colon = true;
            bb = bb[1..];
        }
        if (std.mem.indexOfScalar(u8, "-+=?", bb[0]) != null) {
            // empty is what joins up to nothing: two empty ones have a separator between them
            const all_empty = for (vals) |x| {
                if (x.len > 0) break false;
            } else vals.len < 2 or star and Ifs.get().set.len == 0;
            const is_null = vals.len == 0 or (colon and all_empty);
            const word = bb[1..];
            switch (bb[0]) {
                '-', '=' => {
                    if (is_null) return expandAlternative(e, word, dq);
                    emitList(e, vals, star, dq, dq_added, saw_at_zero, .plain);
                    return;
                },
                '+' => {
                    if (!is_null) return expandAlternative(e, word, dq);
                    if (dq and !star) saw_at_zero.* = true; // no word at all, like "$@"
                    return;
                },
                else => {
                    if (is_null) {
                        const w = try wordText(e.a, word, dq);
                        return fatal(127, "{s}: {s}", .{ name, if (w.len == 0) "parameter null or not set" else w });
                    }
                    emitList(e, vals, star, dq, dq_added, saw_at_zero, .plain);
                    return;
                },
            }
        }
    }
    if (b[0] == '@' and b.len == 2) {
        const op = b[1];
        const v = vars.get(resolveRef(name));
        const arr = if (v) |x| x.arr else null;
        if (op == 'A') {
            var text: []const u8 = "";
            if (arr != null) text = declText(e.a, resolveRef(name), v.?) else if (vals.len > 0) {
                var o = u.Vec(u8).init(e.a);
                o.pushSlice("set --");
                for (vals) |x| {
                    o.push(' ');
                    o.pushSlice(quoteAlways(e.a, x));
                }
                text = o.items;
            }
            return emitList(e, &.{text}, star, dq, dq_added, saw_at_zero, .changed);
        }
        var out = u.Vec([]const u8).init(e.a);
        if ((op == 'K' or op == 'k') and arr != null) {
            for (arr.?.keys.items, arr.?.vals.items) |k, x| {
                if (op == 'K') {
                    out.push(u.allocPrint(e.a, "{s} {s}", .{ k, declQuote(e.a, x) }) catch "");
                } else out.pushSlice(&.{ k, x });
            }
            if (op == 'K') {
                const all = std.mem.join(e.a, " ", out.items) catch "";
                const end: []const u8 = if (arr.?.assoc and all.len > 0) " " else "";
                return emitList(e, &.{std.mem.concat(e.a, u8, &.{ all, end }) catch ""}, star, dq, dq_added, saw_at_zero, .changed);
            }
        } else for (vals) |x| out.push(try transform(e, name, null, x, op));
        return emitList(e, out.items, star, dq, dq_added, saw_at_zero, .changed);
    }
    if (std.mem.indexOfScalar(u8, "#%/^,~@", b[0]) != null) {
        var out = u.Vec([]const u8).init(e.a);
        for (vals) |x| out.push(try modVal(e.a, x, b[0], b[1..], dq));
        emitList(e, out.items, star, dq, dq_added, saw_at_zero, .changed);
        return;
    }
    return badSubst();
}

pub fn splitSubscript(nm: []const u8) ?struct { name: []const u8, sub: []const u8, rest: []const u8 } {
    const br = std.mem.indexOfScalar(u8, nm, '[') orelse return null;
    var depth: usize = 0;
    var i = br;
    while (i < nm.len) : (i += 1) {
        if (nm[i] == '[') depth += 1 else if (nm[i] == ']') {
            depth -= 1;
            if (depth == 0) return .{ .name = nm[0..br], .sub = nm[br + 1 .. i], .rest = nm[i + 1 ..] };
        }
    }
    return null;
}

fn expandBrace(e: *Exp, body: []const u8, dq: bool, dq_added: *bool, saw_at_zero: *bool) ShErr!void {
    var b = body;
    // ${#name}
    if (b.len > 1 and b[0] == '#') {
        const nm = b[1..];
        if (std.mem.eql(u8, nm, "@") or std.mem.eql(u8, nm, "*")) {
            const s = fmtU(e.a, pos_args.items.len);
            if (dq) e.addQ(s, true) else e.addSplit(s);
            return;
        }
        if (splitSubscript(nm)) |ss| {
            if (ss.sub.len == 1 and (ss.sub[0] == '@' or ss.sub[0] == '*')) {
                const cnt = arrayValues(e.a, ss.name).len;
                const s2 = fmtU(e.a, cnt);
                if (dq) e.addQ(s2, true) else e.addSplit(s2);
                dq_added.* = true;
                return;
            }
            const ev = try elemText(e.a, ss.name, ss.sub) orelse "";
            const s2 = fmtU(e.a, charCount(ev));
            if (dq) e.addQ(s2, true) else e.addSplit(s2);
            dq_added.* = true;
            return;
        }
        const v = lookup(e.a, nm);
        if (v == null and opt_u) return unbound(nm);
        // length in characters (UTF-8 aware)
        const val = v orelse "";
        const len = charCount(val);
        const s = fmtU(e.a, len);
        if (dq) e.addQ(s, true) else e.addSplit(s);
        dq_added.* = true;
        return;
    }
    if (b.len == 0) return badSubst();
    if (b.len > 1 and b[0] == '!') {
        const nm = b[1..];
        if (splitSubscript(nm)) |ss| {
            if (ss.rest.len == 0 and ss.sub.len == 1 and (ss.sub[0] == '@' or ss.sub[0] == '*')) {
                var keys = u.Vec([]const u8).init(e.a);
                if (dynArray(e.a, ss.name)) |vals| {
                    for (0..vals.len) |k| keys.push(fmtU(e.a, k));
                } else if (vars.get(resolveRef(ss.name))) |v| {
                    if (v.arr) |ar| {
                        keys.pushSlice(ar.keys.items);
                    } else keys.push("0");
                }
                emitList(e, keys.items, ss.sub[0] == '*', dq, dq_added, saw_at_zero, .keys);
                return;
            }
        }
        if (nm.len > 1 and (nm[nm.len - 1] == '*' or nm[nm.len - 1] == '@') and validName(nm[0 .. nm.len - 1])) {
            var names = u.Vec([]const u8).init(e.a);
            var it = vars.iterator();
            while (it.next()) |en| if (std.mem.startsWith(u8, en.key_ptr.*, nm[0 .. nm.len - 1])) names.push(en.key_ptr.*);
            u.sort([]const u8, names.items, {}, u.lessText);
            emitList(e, names.items, nm[nm.len - 1] == '*', dq, dq_added, saw_at_zero, .names);
            return;
        }
        // ${!name}: indirect expansion
        var ie: usize = 0;
        while (ie < nm.len and (isNameChar(nm[ie]))) ie += 1;
        if (ie == nm.len) if (vars.get(nm)) |v| if (v.nameref) return addParamVal(e, resolveRef(nm), dq, dq_added);
        if (nm.len == 1 and std.mem.indexOfScalar(u8, "#?$!@*", nm[0]) != null) ie = 1;
        // ${!name[sub]} and ${!name-word}: the rest applies to the variable that is named
        if (ie > 0 and ie < nm.len) {
            var rest = nm[ie..];
            var tn: []const u8 = "";
            if (splitSubscript(nm)) |ss| {
                if (ss.name.len == ie) {
                    tn = try elemText(e.a, ss.name, ss.sub) orelse "";
                    rest = ss.rest;
                }
            }
            if (rest.len == nm.len - ie) tn = lookup(e.a, nm[0..ie]) orelse "";
            if (tn.len == 0) return lineError("{s}: invalid indirect expansion", .{nm});
            return expandBrace(e, std.mem.concat(e.a, u8, &.{ tn, rest }) catch @panic("oom"), dq, dq_added, saw_at_zero);
        }
        if (ie == nm.len) {
            const target = lookup(e.a, nm);
            if (target == null and opt_u) return unbound(nm);
            const tn = target orelse "";
            if (splitSubscript(tn)) |ts| if (ts.sub.len == 1 and (ts.sub[0] == '@' or ts.sub[0] == '*'))
                return expandArrayAll(e, ts.name, ts.sub[0] == '*', "", dq, dq_added, saw_at_zero);
            if (tn.len == 1 and (tn[0] == '@' or tn[0] == '*')) return addParam(e, tn, dq, dq_added, saw_at_zero);
            const tv = if (splitSubscript(tn)) |ts| try elemText(e.a, ts.name, ts.sub) else lookup(e.a, tn);
            return addParamVal(e, tv orelse "", dq, dq_added);
        }
    }
    // name
    var k: usize = 0;
    if (isNameChar(b[0]) and !std.ascii.isDigit(b[0])) {
        while (k < b.len and isNameChar(b[k])) k += 1;
    } else if (std.ascii.isDigit(b[0])) {
        while (k < b.len and std.ascii.isDigit(b[k])) k += 1;
    } else if (std.mem.indexOfScalar(u8, "@*#?$!-", b[0]) != null) {
        k = 1;
    } else return badSubst();
    const name = b[0..k];
    b = b[k..];
    var sub: ?[]const u8 = null;
    if (b.len > 0 and b[0] == '[') {
        const ss = splitSubscript(b) orelse return badSubst();
        sub = ss.sub;
        b = ss.rest;
        if (ss.sub.len == 1 and (ss.sub[0] == '@' or ss.sub[0] == '*')) return expandArrayAll(e, name, ss.sub[0] == '*', b, dq, dq_added, saw_at_zero);
    } else if (name.len == 1 and (name[0] == '@' or name[0] == '*') and b.len > 0) {
        return expandArrayAll(e, name, name[0] == '*', b, dq, dq_added, saw_at_zero);
    }
    if (b.len == 0) {
        if (sub) |sv| {
            const ev = try elemText(e.a, name, sv);
            if (ev == null and opt_u) return fatal(127, "{s}[{s}]: unbound variable", .{ name, sv });
            return addParamVal(e, ev orelse "", dq, dq_added);
        }
        return addParam(e, name, dq, dq_added, saw_at_zero);
    }

    var colon = false;
    var op = b[0];
    var word: []const u8 = "";
    if (op == ':') {
        colon = true;
        if (b.len < 2) return badSubst();
        op = b[1];
        word = b[2..];
    } else word = b[1..];

    const v = if (sub) |sv| try elemText(e.a, name, sv) else lookup(e.a, name);
    const is_null = v == null or (colon and v.?.len == 0);

    switch (op) {
        '-', '+', '=', '?' => {
            switch (op) {
                '-' => {
                    if (is_null) return expandAlternative(e, word, dq);
                    return addParamVal(e, v.?, dq, dq_added);
                },
                '+' => {
                    if (!is_null) return expandAlternative(e, word, dq);
                    return;
                },
                '=' => {
                    if (is_null) {
                        const w = try wordText(e.a, word, dq);
                        if (!validName(name) or !setVar(name, w)) return if (opt_e) fatal(127, "{s}: cannot assign", .{name}) else discard("{s}: cannot assign", .{name});
                        return addParamVal(e, w, dq, dq_added);
                    }
                    return addParamVal(e, v.?, dq, dq_added);
                },
                else => {
                    if (is_null) {
                        const w = try wordText(e.a, word, dq);
                        if (w.len == 0) return fatal(127, "{s}: parameter {s}", .{ name, if (v == null) "not set" else "null or not set" });
                        return fatal(127, "{s}: {s}", .{ name, w });
                    }
                    return addParamVal(e, v.?, dq, dq_added);
                },
            }
        },
        '#', '%', '/', '^', ',', '~', '@' => {
            if (colon) return badSubst();
            if (op == '@' and word.len == 1) return addParamVal(e, try transform(e, name, sub, v, word[0]), dq, dq_added);
            if (v == null and opt_u) return unbound(name);
            return addParamVal(e, try modVal(e.a, v orelse "", op, word, dq), dq, dq_added);
        },
        else => {
            if (colon) {
                return addParamVal(e, try substring(e.a, v orelse "", b[1..], dq), dq, dq_added);
            }
            return badSubst();
        },
    }
}

fn addParamVal(e: *Exp, val: []const u8, dq: bool, dq_added: *bool) ShErr!void {
    if (dq) {
        e.addQ(val, true);
        if (val.len > 0) dq_added.* = true; // else beside an empty "$@" it does not make a word
    } else e.addSplit(val);
}

// ----- pathname expansion -----
fn hasGlob(f: Field) bool {
    for (f.buf, 0..) |ch, k| {
        if (f.q[k]) continue;
        if (ch == '*' or ch == '?') return true;
        if (sh_extglob and ch == '(' and k > 0 and (f.buf[k - 1] == '@' or f.buf[k - 1] == '+' or f.buf[k - 1] == '!') and !f.q[k - 1]) return true;
        if (ch == '[') {
            // a bracket expression needs a closing ']' after at least one character
            var j = k + 2;
            while (j < f.buf.len) : (j += 1) if (f.buf[j] == ']' and !f.q[j]) return true;
        }
    }
    return false;
}

fn globPattern(a: std.mem.Allocator, f: Field) []const u8 {
    var o = u.Vec(u8).init(a);
    for (f.buf, 0..) |ch, k| {
        if (f.q[k] and std.mem.indexOfScalar(u8, "*?[]\\", ch) != null) o.push('\\');
        o.push(ch);
    }
    return o.items;
}

fn segHasGlob(seg: []const u8) bool {
    if (no_case) for (seg) |ch| if (std.ascii.isAlphabetic(ch)) return true;
    var k: usize = 0;
    while (k < seg.len) : (k += 1) {
        if (seg[k] == '\\') {
            k += 1;
            continue;
        }
        if (seg[k] == '*' or seg[k] == '?' or seg[k] == '[') return true;
        if (sh_extglob and seg[k] == '(' and k > 0 and std.mem.indexOfScalar(u8, "@+!", seg[k - 1]) != null) return true;
    }
    return false;
}

fn unescapeSeg(a: std.mem.Allocator, seg: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var k: usize = 0;
    while (k < seg.len) : (k += 1) {
        if (seg[k] == '\\' and k + 1 < seg.len) k += 1;
        o.push(seg[k]);
    }
    return o.items;
}

fn globWalk(a: std.mem.Allocator, base: []const u8, segs: []const []const u8, out: *u.Vec([]const u8)) void {
    if (segs.len == 0) {
        out.push(base);
        return;
    }
    const seg = segs[0];
    const dir = if (base.len == 0) "." else base;
    if (sh_globstar and std.mem.eql(u8, seg, "**")) {
        // everything below; not through links to directories
        if (segs.len > 1) globWalk(a, base, segs[1..], out) else if (base.len > 0) out.push(u.allocPrint(a, "{s}/", .{base}) catch return);
        return globBelow(a, base, segs[1..], out);
    }
    if (!segHasGlob(seg)) {
        const lit = unescapeSeg(a, seg);
        const next = if (base.len == 0) lit else if (std.mem.eql(u8, base, "/")) u.allocPrint(a, "/{s}", .{lit}) catch return else u.allocPrint(a, "{s}/{s}", .{ base, lit }) catch return;
        if (segs.len == 1) {
            if (u.stat(next, false) != null) out.push(next);
        } else if (u.isDir(next)) globWalk(a, next, segs[1..], out);
        return;
    }
    var ents = u.Vec(u.DirEnt).init(a);
    if (!u.listDir(dir, &ents)) return;
    for (ents.items) |en| {
        const name: []const u8 = en.name;
        if (name[0] == '.' and seg[0] != '.' and !sh_dotglob) continue;
        if (!fnm(seg, std.mem.sliceTo(en.name, 0))) continue;
        const next = if (base.len == 0) u.allocPrint(a, "{s}", .{name}) catch continue else if (std.mem.eql(u8, base, "/")) u.allocPrint(a, "/{s}", .{name}) catch continue else u.allocPrint(a, "{s}/{s}", .{ base, name }) catch continue;
        if (segs.len > 1) {
            if (u.isDir(next)) globWalk(a, next, segs[1..], out);
        } else out.push(next);
    }
}

fn globBelow(a: std.mem.Allocator, base: []const u8, rest: []const []const u8, out: *u.Vec([]const u8)) void {
    var ents = u.Vec(u.DirEnt).init(a);
    if (!u.listDir(if (base.len == 0) "." else base, &ents)) return;
    for (ents.items) |en| {
        if (en.name[0] == '.' and !sh_dotglob) continue;
        const sep: []const u8 = if (base.len == 0 or std.mem.eql(u8, base, "/")) "" else "/";
        const next = u.allocPrint(a, "{s}{s}{s}", .{ base, sep, std.mem.sliceTo(en.name, 0) }) catch return;
        const st = u.stat(next, false) orelse continue;
        const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
        if (rest.len == 0) out.push(next) else if (is_dir) globWalk(a, next, rest, out);
        if (is_dir) globBelow(a, next, rest, out);
    }
}

fn globExpand(a: std.mem.Allocator, f: Field, out: *u.Vec([]const u8)) void {
    const pat = globPattern(a, f);
    var segs = u.Vec([]const u8).init(a);
    var it = std.mem.splitScalar(u8, pat, '/');
    var base: []const u8 = "";
    var first = true;
    while (it.next()) |s| {
        if (first and s.len == 0 and pat.len > 0) {
            base = "/";
            first = false;
            continue;
        }
        first = false;
        if (s.len == 0) continue;
        if (sh_globstar and s.len == 2 and std.mem.eql(u8, s, "**") and segs.items.len > 0 and std.mem.eql(u8, segs.items[segs.items.len - 1], s)) continue;
        segs.push(s);
    }
    var res = u.Vec([]const u8).init(a);
    no_case = sh_nocaseglob;
    globWalk(a, base, segs.items, &res);
    no_case = false;
    if (pat.len > 1 and pat[pat.len - 1] == '/') {
        // only directories, and the slash stays
        var n: usize = 0;
        for (res.items) |x| if (u.isDir(x)) {
            res.items[n] = if (x[x.len - 1] == '/') x else u.allocPrint(a, "{s}/", .{x}) catch x;
            n += 1;
        };
        res.items.len = n;
    }
    if (bash_mode) if (getVar("GLOBIGNORE")) |list| if (list.len > 0) {
        var n: usize = 0;
        for (res.items) |x| {
            var pats = std.mem.splitScalar(u8, list, ':');
            while (pats.next()) |g| {
                if (g.len > 0 and fnm(g, x)) break;
            } else {
                res.items[n] = x;
                n += 1;
            }
        }
        res.items.len = n;
    };
    if (res.items.len == 0) {
        if (sh_failglob) {
            _ = discard("no match: {s}", .{unquoteField(a, f)}) catch {};
            return;
        }
        if (sh_nullglob) return;
        out.push(unquoteField(a, f));
        return;
    }
    u.sort([]const u8, res.items, {}, u.lessText);
    out.pushSlice(res.items);
}

fn unquoteField(a: std.mem.Allocator, f: Field) []const u8 {
    _ = a;
    return f.buf;
}

// ----- brace expansion -----
pub fn skipQuotedRaw(raw: []const u8, start: usize) usize {
    // returns the index just past a quoted / substitution construct that starts at i0 (or i0 + 1 when none)
    const ch = raw[start];
    var i = start;
    switch (ch) {
        '\\' => return @min(i + 2, raw.len),
        '\'' => {
            i += 1;
            while (i < raw.len and raw[i] != '\'') i += 1;
            return @min(i + 1, raw.len);
        },
        '"' => {
            i += 1;
            while (i < raw.len and raw[i] != '"') {
                if (raw[i] == '\\') {
                    i += 2;
                    continue;
                }
                // "$(echo "a")" is one string
                if (raw[i] == '$' and i + 1 < raw.len and (raw[i + 1] == '(' or raw[i + 1] == '{')) if (P.closing(A, raw, i + 1, true)) |end| {
                    i = end;
                    continue;
                };
                i += 1;
            }
            return @min(i + 1, raw.len);
        },
        '`' => {
            i += 1;
            while (i < raw.len and raw[i] != '`') {
                if (raw[i] == '\\') i += 1;
                i += 1;
            }
            return @min(i + 1, raw.len);
        },
        '$' => {
            if (i + 1 < raw.len and (raw[i + 1] == '(' or raw[i + 1] == '{')) {
                if (P.closing(A, raw, i + 1, false)) |end| return end;
                const open = raw[i + 1];
                const close: u8 = if (open == '(') ')' else '}';
                var depth: usize = 0;
                i += 1;
                while (i < raw.len) {
                    const k = raw[i];
                    if (k == '\\') {
                        i += 2;
                        continue;
                    }
                    if (k == '\'' or k == '"') {
                        i = skipQuotedRaw(raw, i);
                        continue;
                    }
                    if (k == open) depth += 1 else if (k == close) {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    }
                    i += 1;
                }
                return raw.len;
            }
            return i + 1;
        },
        else => return i + 1,
    }
}

const BraceHit = struct { open: usize, close: usize, parts: [][]const u8, seq: ?[]const []const u8 };

fn seqItems(a: std.mem.Allocator, body: []const u8) ?[]const []const u8 {
    // {x..y} or {x..y..step} with integers or single letters
    var it = std.mem.splitSequence(u8, body, "..");
    const f = it.next() orelse return null;
    const t = it.next() orelse return null;
    const st = it.next();
    if (it.next() != null) return null;
    var out = u.Vec([]const u8).init(a);
    const fi = std.fmt.parseInt(i64, f, 10) catch null;
    const ti = std.fmt.parseInt(i64, t, 10) catch null;
    if (fi != null and ti != null) {
        var step: i64 = 1;
        if (st) |sv| step = std.fmt.parseInt(i64, sv, 10) catch return null;
        if (step == 0) step = 1;
        if (step < 0) step = -step;
        const pad = blk: {
            const lead = struct {
                fn f2(x: []const u8) bool {
                    var y = x;
                    if (y.len > 0 and (y[0] == '-' or y[0] == '+')) y = y[1..];
                    return y.len > 1 and y[0] == '0';
                }
            }.f2;
            if (lead(f) or lead(t)) break :blk @max(f.len, t.len);
            break :blk 0;
        };
        var v = fi.?;
        const asc = fi.? <= ti.?;
        var guard: usize = 0;
        while (guard < 100000) : (guard += 1) {
            if (asc and v > ti.?) break;
            if (!asc and v < ti.?) break;
            const mag: u64 = @intCast(if (v < 0) -v else v);
            const digits = u.allocPrint(a, "{d}", .{mag}) catch return null;
            var tb = u.Vec(u8).init(a);
            if (v < 0) tb.push('-');
            const used: usize = digits.len + (if (v < 0) @as(usize, 1) else 0);
            if (pad > used) tb.pushN('0', pad - used);
            tb.pushSlice(digits);
            const txt = tb.items;
            out.push(txt);
            if (asc) v += step else v -= step;
        }
        // zsh: a negative step turns the list round
        if (zsh_mode) if (st) |sv| if (sv.len > 0 and sv[0] == '-') std.mem.reverse([]const u8, out.items);
        return out.items;
    }
    if (zsh_mode) {
        // the characters between any two
        if (st != null or f.len == 0 or t.len == 0) return null;
        if (f.len != charLen(f, 0, isWide(f)) or t.len != charLen(t, 0, isWide(t))) return null;
        var v: u21 = if (f.len == 1) f[0] else std.unicode.utf8Decode(f) catch return null;
        const e: u21 = if (t.len == 1) t[0] else std.unicode.utf8Decode(t) catch return null;
        while (true) {
            var b: [5]u8 = undefined;
            const n = std.unicode.utf8Encode(v, b[1..]) catch 0;
            b[0] = '\\';
            out.push(a.dupe(u8, if (n == 1 and !std.ascii.isAlphanumeric(b[1])) b[0..2] else b[1..][0..n]) catch return null);
            if (v == e) break;
            if (v < e) v += 1 else v -= 1;
        }
        return out.items;
    }
    if (f.len == 1 and t.len == 1 and std.ascii.isAlphabetic(f[0]) and std.ascii.isAlphabetic(t[0])) {
        var step: i64 = 1;
        if (st) |sv| step = std.fmt.parseInt(i64, sv, 10) catch return null;
        if (step == 0) step = 1;
        if (step < 0) step = -step;
        var v: i64 = f[0];
        const e: i64 = t[0];
        const asc = v <= e;
        while (if (asc) v <= e else v >= e) {
            out.push(a.dupe(u8, &[_]u8{@intCast(v)}) catch return null);
            if (asc) v += step else v -= step;
        }
        return out.items;
    }
    return null;
}

fn braceFind(a: std.mem.Allocator, raw: []const u8) ?BraceHit {
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == '\\' or ch == '\'' or ch == '"' or ch == '`' or ch == '$') {
            i = skipQuotedRaw(raw, i);
            continue;
        }
        if (ch != '{') {
            i += 1;
            continue;
        }
        // look for the matching close brace
        var j = i + 1;
        var depth: usize = 1;
        var parts = u.Vec([]const u8).init(a);
        var seg_start = i + 1;
        var have_comma = false;
        var close: ?usize = null;
        while (j < raw.len) {
            const k = raw[j];
            if (k == '\\' or k == '\'' or k == '"' or k == '`' or k == '$') {
                j = skipQuotedRaw(raw, j);
                continue;
            }
            if (k == '{') depth += 1 else if (k == '}') {
                depth -= 1;
                if (depth == 0) {
                    close = j;
                    break;
                }
            } else if (k == ',' and depth == 1) {
                parts.push(raw[seg_start..j]);
                seg_start = j + 1;
                have_comma = true;
            }
            j += 1;
        }
        if (close) |cl| {
            if (have_comma) {
                parts.push(raw[seg_start..cl]);
                return .{ .open = i, .close = cl, .parts = parts.items, .seq = null };
            }
            if (seqItems(a, raw[i + 1 .. cl])) |items| return .{ .open = i, .close = cl, .parts = &.{}, .seq = items };
        }
        i += 1;
    }
    return null;
}

pub fn braceExpand(a: std.mem.Allocator, raw: []const u8, out: *u.Vec([]const u8)) void {
    if (out.items.len > 100000) {
        out.push(raw);
        return;
    }
    const hit = braceFind(a, raw) orelse {
        out.push(raw);
        return;
    };
    const prefix = raw[0..hit.open];
    const suffix = raw[hit.close + 1 ..];
    if (hit.seq) |items| {
        for (items) |it| {
            const w = u.allocPrint(a, "{s}{s}{s}", .{ prefix, it, suffix }) catch return;
            braceExpand(a, w, out);
        }
    } else {
        for (hit.parts) |part| {
            const w = u.allocPrint(a, "{s}{s}{s}", .{ prefix, part, suffix }) catch return;
            braceExpand(a, w, out);
        }
    }
}

/// full word-list expansion: split + pathname expansion
/// Where the value starts in an argument of `export` and the like that is an assignment.
fn declValue(w: []const u8) ?usize {
    var k: usize = 0;
    while (k < w.len and isNameChar(w[k])) k += 1;
    if (k == 0 or std.ascii.isDigit(w[0])) return null;
    if (k < w.len and w[k] == '[') k = w.len - (splitSubscript(w) orelse return null).rest.len;
    if (k < w.len and w[k] == '+') k += 1;
    return if (k < w.len and w[k] == '=') k + 1 else null;
}

pub fn shoptGet(name: []const u8) bool {
    return shopt_on[shoptIndex(name) orelse return false];
}
pub fn shoptSet(name: []const u8, on: bool) bool {
    const idx = shoptIndex(name) orelse return false;
    shopt_on[idx] = on;
    shoptSync(idx);
    return true;
}

/// `decl`: these are for `export` or the like, whose assignments are not split.
pub fn expandWords(a: std.mem.Allocator, words: []const []const u8, decl: bool) ShErr![][]const u8 {
    var out = u.Vec([]const u8).init(a);
    if (zsh_mode) {
        Z.csh_nomatch = false;
        G.any_match = false;
        if (opt_B and Z.opt(.braceccl)) return expandWordsPlain(a, C.braceSets(a, words), decl, &out);
    }
    return expandWordsPlain(a, words, decl, &out);
}
/// A word that every expansion leaves as it is ("[", "-lt", "done"): no quotes, parameters,
/// commands, tildes, patterns or braces.
fn plainWord(w: []const u8) bool {
    if (w.len == 0 or zsh_mode) return false;
    var close = false;
    for (w) |ch| switch (ch) {
        '$', '`', '\\', '\'', '"', '*', '?', '~', '(', '{' => return false,
        ']' => close = true,
        else => {},
    };
    return !close or std.mem.indexOfScalar(u8, w, '[') == null;
}
fn expandWordsPlain(a: std.mem.Allocator, words: []const []const u8, decl: bool, out_ptr: *u.Vec([]const u8)) ShErr![][]const u8 {
    const out = out_ptr;
    for (words) |w1| {
        if (plainWord(w1)) {
            out.push(w1);
            continue;
        }
        const w0 = if (zsh_mode and opt_B and std.mem.indexOf(u8, w1, "..") != null and std.mem.indexOfScalar(u8, w1, '$') != null) try Z.rangeEnds(a, w1) else w1;
        var bw = u.Vec([]const u8).init(a);
        if (opt_B and std.mem.indexOfScalar(u8, w0, '{') != null) braceExpand(a, w0, &bw) else bw.push(w0);
        for (bw.items) |w| {
            if (decl) if (declValue(w)) |at| {
                const name = try expandOne(a, w[0..at], false);
                const value = try expandOne(a, w[at..], true);
                out.push(std.mem.concat(a, u8, &.{ name, value }) catch @panic("oom"));
                continue;
            };
            var e = Exp.init(a, true);
            const eq = if (zsh_mode and Z.opt(.magicequalsubst)) std.mem.indexOf(u8, w, "=~") else null;
            if (eq) |at| {
                // a=~/x for all commands
                try expandInto(&e, w[0 .. at + 1], false, false);
                e.addQ(try expandOne(a, w[at + 1 ..], true), true);
            } else try expandInto(&e, w, false, false);
            if (zsh_mode and w.len == 0 and bw.items.len > 1) out.push(""); // {a,} is two words
            for (e.words()) |f| {
                if (zsh_mode) {
                    if (!opt_f and G.isPattern(f)) try G.expand(a, f, out) else out.push(f.buf);
                    continue;
                }
                if (!opt_f and hasGlob(f)) {
                    globExpand(a, f, out);
                    if (sh_failglob and flow != .none) return error.Abort;
                } else out.push(f.buf);
            }
        }
    }
    if (zsh_mode and Z.csh_nomatch) {
        // cshnullglob: one of the patterns has to match
        Z.csh_nomatch = false;
        if (!G.any_match) return fatal(1, "no match", .{});
    }
    return out.items;
}

pub fn expandOne(a: std.mem.Allocator, word: []const u8, assign: bool) ShErr![]const u8 {
    if (plainWord(word)) return word;
    var e = Exp.init(a, false);
    e.assign = assign;
    try expandInto(&e, word, false, assign);
    e.finish();
    if (e.fields.items.len == 1) return e.fields.items[0].buf;
    var o = u.Vec(u8).init(a);
    for (e.fields.items) |f| o.pushSlice(f.buf);
    return o.items;
}

// ===================== arithmetic =====================
const ArithErr = error{ArithError};
var arith_text: []const u8 = ""; // the expression being evaluated, for messages
var arith_reported = false; // the reason of the ArithError has been printed

const AP = struct {
    s: []const u8,
    i: usize = 0,
    a: std.mem.Allocator,
    dead: u32 = 0, // > 0: inside an operand that && || ?: do not evaluate, only parse

    /// A variable or an array element.
    const Ref = struct { name: []const u8, sub: ?[]const u8 = null };

    /// Parse NAME or NAME[SUBSCRIPT]; null if there is none here.
    fn ref(self: *AP) ArithErr!?Ref {
        self.skip();
        const start = self.i;
        if (start >= self.s.len or !(std.ascii.isAlphabetic(self.s[start]) or self.s[start] == '_')) return null;
        while (self.i < self.s.len and isNameChar(self.s[self.i])) self.i += 1;
        var r = Ref{ .name = self.s[start..self.i] };
        if (self.i < self.s.len and self.s[self.i] == '[') {
            const from = self.i + 1;
            var depth: usize = 0;
            while (self.i < self.s.len) : (self.i += 1) {
                if (self.s[self.i] == '[') depth += 1 else if (self.s[self.i] == ']') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (self.i >= self.s.len) return error.ArithError;
            r.sub = self.s[from..self.i];
            self.i += 1;
        }
        return r;
    }
    /// The key a subscript stands for. Evaluates it, so call this once per access.
    fn elemKey(self: *AP, r: Ref) ArithErr!?[]const u8 {
        const v = vars.get(resolveRef(r.name));
        return subKey(self.a, if (v) |x| x.arr else null, r.sub.?) orelse if (flow != .none) error.ArithError else null;
    }
    fn load(self: *AP, r: Ref, key: []const u8) ArithErr!i64 {
        if (r.sub == null) return self.varValue(r.name);
        const v = vars.get(resolveRef(r.name)) orelse return 0;
        const ar = v.arr orelse return if (std.mem.eql(u8, key, "0")) self.number(v.val) else 0;
        return self.number(if (arrFind(ar, key)) |at| ar.vals.items[at] else "");
    }
    fn store(self: *AP, r: Ref, key: []const u8, value: i64) ArithErr!void {
        const text = fmtU(self.a, value);
        if (r.sub == null) return if (setVar(r.name, text)) {} else error.ArithError;
        const v = elemTarget(resolveRef(r.name)) orelse return error.ArithError;
        arrPut(v.arr.?, key, caseAttr(self.a, v.*, text));
        arrSync(v);
    }
    /// ++ and --; returns the old value.
    fn step(self: *AP, r: Ref, op: u8) ArithErr!i64 {
        if (self.dead > 0) return 0;
        const key = if (r.sub == null) "" else try self.elemKey(r) orelse return 0;
        const old = try self.load(r, key);
        try self.store(r, key, if (op == '+') old +% 1 else old -% 1);
        return old;
    }
    /// The number a variable's text stands for; it may itself be an expression.
    fn number(self: *AP, text: []const u8) ArithErr!i64 {
        const t = std.mem.trim(u8, text, " \t");
        if (t.len == 0) return 0;
        // a copy: evaluating it could assign to the very variable that holds it
        return parseNum(t) orelse evalArith(self.a, self.a.dupe(u8, t) catch return error.ArithError);
    }
    fn apply(self: *AP, op: []const u8, l: i64, r: i64) ArithErr!i64 {
        return if (self.dead > 0) 0 else applyOp(op, l, r);
    }

    fn skip(self: *AP) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == '\t' or self.s[self.i] == '\n')) self.i += 1;
    }

    fn peekOp(self: *AP, ops: []const []const u8) ?[]const u8 {
        self.skip();
        for (ops) |op| {
            if (std.mem.startsWith(u8, self.s[self.i..], op)) return op;
        }
        return null;
    }

    fn varValue(self: *AP, name: []const u8) ArithErr!i64 {
        const v = lookup(self.a, name) orelse {
            if (opt_u) {
                unbound(name) catch {};
                return error.ArithError;
            }
            return 0;
        };
        return self.number(v);
    }

    fn expr(self: *AP) ArithErr!i64 {
        var v = try self.assign();
        while (true) {
            self.skip();
            if (self.i < self.s.len and self.s[self.i] == ',') {
                self.i += 1;
                v = try self.assign();
            } else break;
        }
        return v;
    }

    fn assign(self: *AP) ArithErr!i64 {
        self.skip();
        const save = self.i;
        if (try self.ref()) |r| {
            self.skip();
            const aops = [_][]const u8{ "<<=", ">>=", "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=", "=" };
            for (aops) |op| {
                if (!std.mem.startsWith(u8, self.s[self.i..], op)) continue;
                const plain = op.len == 1;
                if (plain and self.i + 1 < self.s.len and self.s[self.i + 1] == '=') break;
                self.i += op.len;
                if (self.dead > 0) return self.assign();
                // like bash: `=` looks at the subscript last, the others first
                var key: ?[]const u8 = "";
                var cur: i64 = 0;
                if (!plain) {
                    if (r.sub != null) key = try self.elemKey(r);
                    if (key) |k| cur = try self.load(r, k);
                }
                var value = try self.assign();
                if (plain) {
                    if (r.sub != null) key = try self.elemKey(r);
                } else value = try applyOp(op[0 .. op.len - 1], cur, value);
                if (key) |k| try self.store(r, k, value);
                return value;
            }
            self.i = save;
        }
        return self.ternary();
    }

    fn ternary(self: *AP) ArithErr!i64 {
        const cond = try self.binary(0);
        self.skip();
        if (self.i < self.s.len and self.s[self.i] == '?') {
            self.i += 1;
            self.dead += @intFromBool(cond == 0);
            const a1 = try self.assign();
            self.dead -= @intFromBool(cond == 0);
            self.skip();
            if (self.i >= self.s.len or self.s[self.i] != ':') return error.ArithError;
            self.i += 1;
            self.dead += @intFromBool(cond != 0);
            const b1 = try self.assign();
            self.dead -= @intFromBool(cond != 0);
            return if (cond != 0) a1 else b1;
        }
        return cond;
    }

    const BinOp = struct { text: []const u8, lvl: u8 };

    /// The binary operator at the cursor and its level, from 0 for || to 9 for * / %; null
    /// where there is none (an assignment operator such as += is none).
    fn binOp(self: *AP) ?BinOp {
        self.skip();
        const s = self.s[self.i..];
        if (s.len == 0) return null;
        const nx: u8 = if (s.len > 1) s[1] else 0;
        const at: u8 = if (s.len > 2) s[2] else 0;
        return switch (s[0]) {
            '|' => if (nx == '|') .{ .text = "||", .lvl = 0 } else if (nx == '=') null else .{ .text = "|", .lvl = 2 },
            '&' => if (nx == '&') .{ .text = "&&", .lvl = 1 } else if (nx == '=') null else .{ .text = "&", .lvl = 4 },
            '^' => if (nx == '=') null else .{ .text = "^", .lvl = 3 },
            '=' => if (nx == '=') .{ .text = "==", .lvl = 5 } else null,
            '!' => if (nx == '=') .{ .text = "!=", .lvl = 5 } else null,
            '<' => if (nx == '=') .{ .text = "<=", .lvl = 6 } else if (nx == '<') (if (at == '=') null else .{ .text = "<<", .lvl = 7 }) else .{ .text = "<", .lvl = 6 },
            '>' => if (nx == '=') .{ .text = ">=", .lvl = 6 } else if (nx == '>') (if (at == '=') null else .{ .text = ">>", .lvl = 7 }) else .{ .text = ">", .lvl = 6 },
            '+' => if (nx == '=') null else .{ .text = "+", .lvl = 8 },
            '-' => if (nx == '=') null else .{ .text = "-", .lvl = 8 },
            '*' => if (nx == '=' or nx == '*') null else .{ .text = "*", .lvl = 9 },
            '/' => if (nx == '=') null else .{ .text = "/", .lvl = 9 },
            '%' => if (nx == '=') null else .{ .text = "%", .lvl = 9 },
            else => null,
        };
    }

    /// Operators of level `lvl` and above, left to right (precedence climbing).
    fn binary(self: *AP, lvl: u8) ArithErr!i64 {
        var l = try self.unary();
        while (self.binOp()) |op| {
            if (op.lvl < lvl) break;
            self.i += op.text.len;
            if (op.lvl <= 1) {
                const both = op.lvl == 1;
                const decided = (l != 0) != both; // the right side does not matter any more
                self.dead += @intFromBool(decided);
                const r = try self.binary(op.lvl + 1);
                self.dead -= @intFromBool(decided);
                l = @intFromBool(if (decided) !both else r != 0);
            } else {
                const r = try self.binary(op.lvl + 1);
                l = try self.apply(op.text, l, r);
            }
        }
        return l;
    }

    fn unary(self: *AP) ArithErr!i64 {
        self.skip();
        if (self.i >= self.s.len) return error.ArithError;
        const ch = self.s[self.i];
        if ((ch == '+' or ch == '-') and self.i + 2 < self.s.len and self.s[self.i + 1] == ch) {
            const save = self.i;
            self.i += 2;
            if (try self.ref()) |r| {
                const old = try self.step(r, ch);
                return if (ch == '+') old +% 1 else old -% 1;
            }
            self.i = save;
        }
        if (ch == '-' or ch == '+' or ch == '!' or ch == '~') {
            self.i += 1;
            const v = try self.unary();
            return switch (ch) {
                '-' => -%v,
                '+' => v,
                '!' => @intFromBool(v == 0),
                else => ~v,
            };
        }
        return self.power();
    }

    fn power(self: *AP) ArithErr!i64 {
        const base = try self.primary();
        self.skip();
        if (std.mem.startsWith(u8, self.s[self.i..], "**")) {
            self.i += 2;
            const ex = try self.unary();
            if (ex < 0) return error.ArithError;
            var r: i64 = 1;
            var k: i64 = 0;
            while (k < ex) : (k += 1) r *%= base;
            return r;
        }
        return base;
    }

    fn primary(self: *AP) ArithErr!i64 {
        self.skip();
        if (self.i >= self.s.len) return error.ArithError;
        const ch = self.s[self.i];
        if (ch == '(') {
            self.i += 1;
            const v = try self.expr();
            self.skip();
            if (self.i >= self.s.len or self.s[self.i] != ')') return error.ArithError;
            self.i += 1;
            return v;
        }
        if (std.ascii.isDigit(ch)) {
            var j = self.i;
            while (j < self.s.len and (std.ascii.isAlphanumeric(self.s[j]) or self.s[j] == '_' or self.s[j] == '#' or self.s[j] == '@')) j += 1;
            const v = parseNum(self.s[self.i..j]) orelse return error.ArithError;
            self.i = j;
            return v;
        }
        if (try self.ref()) |r| {
            var k = self.i;
            while (k < self.s.len and (self.s[k] == ' ' or self.s[k] == '\t')) k += 1;
            if (k + 1 < self.s.len and (self.s[k] == '+' or self.s[k] == '-') and self.s[k + 1] == self.s[k]) {
                self.i = k + 2;
                return self.step(r, self.s[k]);
            }
            if (self.dead > 0) return 0;
            if (r.sub) |st| return self.number((elemText(self.a, r.name, st) catch return error.ArithError) orelse "");
            return self.varValue(r.name);
        }
        return error.ArithError;
    }
};

fn parseNum(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    if (std.mem.indexOfScalar(u8, s, '#')) |h| {
        const base = std.fmt.parseInt(u8, s[0..h], 10) catch return null;
        if (base < 2 or base > 64) return null;
        var v: i64 = 0;
        if (h + 1 >= s.len) return null;
        for (s[h + 1 ..]) |ch| {
            var d: u8 = undefined;
            if (ch >= '0' and ch <= '9') d = ch - '0' else if (ch >= 'a' and ch <= 'z') d = ch - 'a' + 10 else if (ch >= 'A' and ch <= 'Z') d = if (base <= 36) ch - 'A' + 10 else ch - 'A' + 36 else if (ch == '@') d = 62 else if (ch == '_') d = 63 else return null;
            if (d >= base) return null;
            v = v *% base +% d;
        }
        return v;
    }
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) return std.fmt.parseInt(i64, s[2..], 16) catch null;
    if (s.len > 1 and s[0] == '0') return std.fmt.parseInt(i64, s[1..], 8) catch null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn applyOp(op: []const u8, l: i64, r: i64) ArithErr!i64 {
    if (std.mem.eql(u8, op, "+")) return l +% r;
    if (std.mem.eql(u8, op, "-")) return l -% r;
    if (std.mem.eql(u8, op, "*")) return l *% r;
    if (std.mem.eql(u8, op, "/")) {
        if (r == 0) {
            if (bash_mode) serr("{s}: division by 0", .{arith_text}) else serr("arithmetic: division by 0", .{});
            arith_reported = true;
            return error.ArithError;
        }
        return @divTrunc(l, r);
    }
    if (std.mem.eql(u8, op, "%")) {
        if (r == 0) {
            if (bash_mode) serr("{s}: division by 0", .{arith_text}) else serr("arithmetic: division by 0", .{});
            arith_reported = true;
            return error.ArithError;
        }
        return @rem(l, r);
    }
    if (std.mem.eql(u8, op, "<<")) return l << @intCast(@mod(r, 64));
    if (std.mem.eql(u8, op, ">>")) return l >> @intCast(@mod(r, 64));
    if (std.mem.eql(u8, op, "<")) return @intFromBool(l < r);
    if (std.mem.eql(u8, op, "<=")) return @intFromBool(l <= r);
    if (std.mem.eql(u8, op, ">")) return @intFromBool(l > r);
    if (std.mem.eql(u8, op, ">=")) return @intFromBool(l >= r);
    if (std.mem.eql(u8, op, "==")) return @intFromBool(l == r);
    if (std.mem.eql(u8, op, "!=")) return @intFromBool(l != r);
    if (std.mem.eql(u8, op, "&")) return l & r;
    if (std.mem.eql(u8, op, "^")) return l ^ r;
    if (std.mem.eql(u8, op, "|")) return l | r;
    return error.ArithError;
}

fn evalArith(a: std.mem.Allocator, text: []const u8) ArithErr!i64 {
    if (zsh_mode) return (Z.calc(a, text) catch return error.ArithError).int();
    var p = AP{ .s = text, .a = a };
    p.skip();
    if (p.i >= p.s.len) return 0;
    const outer = arith_text;
    arith_text = text[p.i..];
    const v = try p.expr();
    arith_text = outer;
    p.skip();
    if (p.i < p.s.len) {
        if (bash_mode) serr("{s}: arithmetic syntax error in expression (error token is \"{s}\")", .{ text, p.s[p.i..] }) else serr("arithmetic: syntax error: \"{s}\"", .{text});
        arith_reported = true;
        return error.ArithError;
    }
    return v;
}

// ===================== processes, redirections =====================
fn waitStatus(status: u32) u8 {
    if (status & 0x7f != 0 and status & 0x7f != 0x7f) return @intCast(128 + (status & 0x7f));
    return @intCast((status >> 8) & 0xff);
}

pub fn upperOf(ch: u21) u21 {
    return @intCast(wc.towupper(ch));
}
pub fn lowerOf(ch: u21) u21 {
    return @intCast(wc.towlower(ch));
}
pub fn runTraps() void {
    checkTraps();
}
fn checkTraps() void {
    if (pending_sigs == 0 or running_trap) return;
    if (interactive and (bash_mode or zsh_mode) and trap_cmd[2] == null and pending_sigs & 4 != 0) {
        // Ctrl-C: back to the prompt
        pending_sigs &= ~@as(u64, 4);
        last_status = 130;
        if (!in_subshell) flow = .discard;
    }
    var sig: u6 = 1;
    while (sig < 63) : (sig += 1) {
        const bit = @as(u64, 1) << sig;
        if (pending_sigs & bit == 0) continue;
        pending_sigs &= ~bit;
        if (trap_cmd[sig]) |cmd| {
            running_trap = true;
            const saved = last_status;
            const sf = flow;
            const sfn = flow_n;
            flow = .none;
            _ = contained(evalAs("trap", cmd), 1);
            if (flow == .none) {
                flow = sf;
                flow_n = sfn;
            }
            last_status = saved;
            running_trap = false;
        }
    }
}

/// Wait for a child, or for all of the job that it stands for; the job is forgotten then.
fn waitFor(pid: i32) u8 {
    while (findJobIdx(pid)) |k| {
        const j = &jobs.items[k];
        if (jobDone(j)) return takeJob(k);
        const next = for (j.pids) |x| {
            if (x > 0) break x;
        } else j.pid;
        var status: u32 = 0;
        const rc = linux.waitpid(next, &status, 0);
        if (u.errno(rc) == .INTR) checkTraps() else jobMember(j, next, if (u.ok(rc)) status else null);
    }
    var status: u32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (u.ok(rc)) return waitStatus(status);
        if (u.errno(rc) != .INTR) return 127;
        checkTraps();
    }
}
fn jobDone(j: *const Job) bool {
    return j.state == .done or j.pids.len == 0 and j.status != null;
}
/// A process of the job has ended; `status` is null if somebody else took it.
fn jobMember(j: *Job, pid: i32, status: ?u32) void {
    var alive = false;
    for (j.pids, 1..) |*x, n| {
        if (x.* == pid) {
            x.* = 0;
            if (n == j.pids.len) if (status) |s| {
                j.status = waitStatus(s);
            };
        }
        alive = alive or x.* > 0;
    }
    if (alive) return;
    if (j.pids.len == 0) if (status) |s| {
        j.status = waitStatus(s);
    };
    if (j.status == null) j.status = 127;
    j.state = .done;
    j.notified = false;
}
/// Remove a finished job; returns its status.
fn takeJob(k: usize) u8 {
    const st = jobs.items[k].status orelse 0;
    removeJobAt(k);
    return st;
}
// Finished jobs that have been reported: `wait PID` may still ask for them.
var past: [64]struct { pid: i32 = 0, status: u8 = 0 } = @splat(.{});
var past_n: usize = 0;

// ===================== job control =====================
pub var jc = false;
var jc_tty: i32 = -1;
var shell_pgid: i32 = 0;
var tio_saved: [64]u8 = undefined;
var tio_ok = false;
var job_cur: u32 = 0;
var job_prev: u32 = 0;
var fg_stopped = false;

fn tcSetPgrp(pg: i32) void {
    if (!jc or jc_tty < 0) return;
    var pgv: i32 = pg;
    _ = linux.syscall3(.ioctl, @as(usize, @intCast(jc_tty)), 0x5410, @intFromPtr(&pgv));
}

fn tcRestore() void {
    if (!jc or !tio_ok) return;
    _ = linux.syscall3(.ioctl, @as(usize, @intCast(jc_tty)), 0x5403, @intFromPtr(&tio_saved));
}

fn jcInit() void {
    if (!interactive or !u.isTty(0)) return;
    const rc = linux.fcntl(0, 1030, 10);
    if (!u.ok(rc)) return;
    jc_tty = @intCast(rc);
    setSignal(20, .ign);
    setSignal(21, .ign);
    setSignal(22, .ign);
    _ = linux.setpgid(0, 0);
    shell_pgid = @intCast(c.getpgrp());
    jc = true;
    tcSetPgrp(shell_pgid);
    tio_ok = u.ok(linux.syscall3(.ioctl, @as(usize, @intCast(jc_tty)), 0x5401, @intFromPtr(&tio_saved)));
}

/// child side right after fork: join (or create) the process group
fn jcChild(pgid: i32, fg: bool) void {
    if (!jc) return;
    _ = linux.setpgid(0, pgid);
    if (fg) tcSetPgrp(if (pgid == 0) @as(i32, @intCast(c.getpid())) else pgid);
}

fn jcParent(pid: i32, pgid: i32, fg: bool) void {
    if (!jc) return;
    const pg = if (pgid == 0) pid else pgid;
    _ = linux.setpgid(pid, pg);
    if (fg) tcSetPgrp(pg);
}

fn nodeText(a: std.mem.Allocator, n: *Node) []const u8 {
    var o = u.Vec(u8).init(a);
    if (zsh_mode) @import("sh_zprint.zig").command(&o, n) else Print.command(&o, n);
    return std.mem.trimEnd(u8, o.items, "\n");
}

fn jobNumExists(num: u32) bool {
    for (jobs.items) |j| if (j.num == num and j.num != 0) return true;
    return false;
}

fn highestJob(skip: u32) u32 {
    var m: u32 = 0;
    for (jobs.items) |j| if (j.num != skip and j.num > m) {
        m = j.num;
    };
    return m;
}

fn curJobNum() u32 {
    if (job_cur != 0 and jobNumExists(job_cur)) return job_cur;
    return highestJob(0);
}

fn prevJobNum() u32 {
    const cur = curJobNum();
    if (job_prev != 0 and job_prev != cur and jobNumExists(job_prev)) return job_prev;
    return highestJob(cur);
}

fn makeCurrent(num: u32) void {
    if (job_cur != num) {
        job_prev = job_cur;
        job_cur = num;
    }
}

fn nextJobNum() u32 {
    return highestJob(0) + 1;
}

fn findJobIdx(pid: i32) ?usize {
    for (jobs.items, 0..) |j, k| if (j.pid == pid) return k;
    return null;
}

fn removeJobAt(k: usize) void {
    u.move(Job, jobs.items[k .. jobs.items.len - 1], jobs.items[k + 1 ..]);
    jobs.items.len -= 1;
}

fn sigText(sig: u8) []const u8 {
    return switch (sig) {
        1 => "Hangup",
        2 => "Interrupt",
        3 => "Quit",
        4 => "Illegal instruction",
        6 => "Aborted",
        8 => "Floating point exception",
        9 => "Killed",
        11 => "Segmentation fault",
        13 => "Broken pipe",
        14 => "Alarm clock",
        15 => "Terminated",
        else => "Signaled",
    };
}

fn jobStateText(a: std.mem.Allocator, j: Job) []const u8 {
    switch (j.state) {
        .running => return "Running",
        .stopped => return if (j.stopsig == 20) "Stopped" else u.allocPrint(a, "Stopped (SIG{s})", .{if (j.stopsig == 21) "TTIN" else if (j.stopsig == 22) "TTOU" else "STOP"}) catch "Stopped",
        .done => {
            const st = j.status orelse 0;
            if (st == 0) return "Done";
            if (st > 128) return sigText(st - 128);
            return u.allocPrint(a, "Exit {d}", .{st}) catch "Exit";
        },
    }
}

fn zshState(a: std.mem.Allocator, j: Job) []const u8 {
    switch (j.state) {
        .running => return "running",
        .stopped => return if (j.stopsig == 20) "suspended" else if (j.stopsig == 21) "suspended (tty input)" else if (j.stopsig == 22) "suspended (tty output)" else "suspended (signal)",
        .done => {
            const st = j.status orelse 0;
            if (st == 0) return "done";
            if (st > 128) {
                const t = a.dupe(u8, sigText(st - 128)) catch return "killed";
                for (t) |*ch| ch.* = std.ascii.toLower(ch.*);
                return t;
            }
            return u.allocPrint(a, "exit {d}", .{st}) catch "exit";
        },
    }
}
/// For the line editor of zsh, which tells at once when a job is done.
pub fn jobsIdle() @import("sh_edit.zig").Idle {
    if (!jc or !Z.opt(.notify)) return .sleep;
    jcUpdate();
    var some = false;
    for (jobs.items) |j| {
        if (j.num == 0) continue;
        if (!j.notified and j.state != .running) return .report;
        if (j.state == .running) some = true;
    }
    return if (some) .ask_again else .sleep;
}
pub fn jobsReport() void {
    jcNotify(A);
}

fn printJobLine(a: std.mem.Allocator, j: Job, long: bool, to_err: bool) void {
    const cur = curJobNum();
    const prev = prevJobNum();
    const mark: u8 = if (j.num == cur) '+' else if (j.num == prev) '-' else ' ';
    const state = jobStateText(a, j);
    const amp: []const u8 = if (j.state == .running) " &" else "";
    var line: []const u8 = undefined;
    if (zsh_mode) {
        const t = zshState(a, j);
        line = (if (long) u.allocPrint(a, "[{d}]  {c} {d} {s: <9}  {s}\n", .{ j.num, mark, j.pid, t, j.cmd }) else u.allocPrint(a, "[{d}]  {c} {s: <9}  {s}\n", .{ j.num, mark, t, j.cmd })) catch return;
        return if (to_err) u.err(line) else u.out(line);
    }
    if (long) {
        line = u.allocPrint(a, "[{d}]{c} {d} {s: <27}{s}{s}\n", .{ j.num, mark, j.pid, state, j.cmd, amp }) catch return;
    } else {
        line = u.allocPrint(a, "[{d}]{c}  {s: <27}{s}{s}\n", .{ j.num, mark, state, j.cmd, amp }) catch return;
    }
    if (to_err) u.err(line) else u.out(line);
}

/// poll every job member without blocking and update the table
fn jcUpdate() void {
    for (jobs.items) |*j| {
        if (j.state == .done) continue;
        for (j.pids) |*pp| {
            if (pp.* <= 0) continue;
            var st: u32 = 0;
            const rc = linux.waitpid(pp.*, &st, 1 | 2 | 8); // WNOHANG | WUNTRACED | WCONTINUED
            if (!u.ok(rc)) {
                jobMember(j, pp.*, null);
                continue;
            }
            if (rc == 0) continue;
            if ((st & 0xff) == 0x7f) {
                j.stopsig = @intCast((st >> 8) & 0xff);
                if (j.state == .running) {
                    j.state = .stopped;
                    j.notified = false;
                }
                continue;
            }
            if (st == 0xffff) {
                if (j.state == .stopped) j.state = .running;
                continue;
            }
            jobMember(j, pp.*, st);
        }
    }
}

/// print state changes of background jobs before the next prompt
fn jcNotify(a: std.mem.Allocator) void {
    if (!jc) return;
    jcUpdate();
    var k: usize = 0;
    while (k < jobs.items.len) {
        const j = jobs.items[k];
        if (j.num != 0 and !j.notified and j.state != .running) {
            printJobLine(a, j, false, true);
            jobs.items[k].notified = true;
            if (j.state == .done) {
                past[past_n % past.len] = .{ .pid = j.pid, .status = j.status orelse 0 };
                past_n += 1;
                removeJobAt(k);
                continue;
            }
        }
        k += 1;
    }
}

fn dupPids(pids: []const i32) []i32 {
    return A.dupe(i32, pids) catch &.{};
}

fn jcStopped(pids: []const i32, pgid: i32, node: ?*Node, cmd: []const u8, sig: u8) void {
    var text = cmd;
    if (text.len == 0) {
        if (node) |nd| text = nodeText(A, nd);
    }
    if (findJobIdx(pgid)) |k| {
        jobs.items[k].state = .stopped;
        jobs.items[k].stopsig = sig;
        jobs.items[k].pids = dupPids(pids);
        jobs.items[k].notified = true;
        makeCurrent(jobs.items[k].num);
        printJobLine(A, jobs.items[k], false, true);
        return;
    }
    const num = nextJobNum();
    jobs.push(.{ .pid = pgid, .status = null, .num = num, .state = .stopped, .cmd = text, .pids = dupPids(pids), .stopsig = sig, .notified = true });
    makeCurrent(num);
    u.err("\n");
    printJobLine(A, jobs.items[jobs.items.len - 1], false, true);
}

fn waitForFg(pid: i32) u8 {
    if (!jc) return waitFor(pid);
    var status: u32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 2); // WUNTRACED
        if (u.ok(rc)) break;
        if (u.errno(rc) == .INTR) {
            checkTraps();
            continue;
        }
        return 127;
    }
    if ((status & 0xff) == 0x7f) {
        fg_stopped = true;
        return @intCast(128 + ((status >> 8) & 0xff));
    }
    return waitStatus(status);
}

/// wait for a foreground job; records PIPESTATUS when asked
fn waitJob(pids: []const i32, pgid: i32, node: ?*Node, cmd: []const u8, record: bool) u8 {
    var st: u8 = 0;
    fg_stopped = false;
    if (record) pipestatus_n = 0;
    var idx: usize = 0;
    while (idx < pids.len) : (idx += 1) {
        // of a job that was in the background some processes may have ended
        st = if (pids[idx] > 0) waitForFg(pids[idx]) else if (findJobIdx(pgid)) |k| jobs.items[k].status orelse 0 else 0;
        if (fg_stopped) break;
        if (record and pipestatus_n < pipestatus.len) {
            pipestatus[pipestatus_n] = st;
            pipestatus_n += 1;
        }
    }
    if (jc) {
        tcSetPgrp(shell_pgid);
        if (fg_stopped) {
            jcStopped(pids[idx..], pgid, node, cmd, st - 128);
            tcRestore();
        } else if (st > 128) tcRestore();
        if (st == 130 and bash_mode) pending_sigs |= 4; // Ctrl-C also ends the loop or list around it
        if (!fg_stopped) if (findJobIdx(pgid)) |k| removeJobAt(k);
    }
    return st;
}

pub fn jobBySpec(spec0: []const u8) ?usize {
    var spec = spec0;
    if (spec.len > 0 and spec[0] == '%') spec = spec[1..];
    if (spec.len == 0 or std.mem.eql(u8, spec, "+") or std.mem.eql(u8, spec, "%")) {
        const n = curJobNum();
        for (jobs.items, 0..) |j, k| if (j.num == n and n != 0) return k;
        return null;
    }
    if (std.mem.eql(u8, spec, "-")) {
        const n = prevJobNum();
        for (jobs.items, 0..) |j, k| if (j.num == n and n != 0) return k;
        return null;
    }
    if (std.fmt.parseInt(u32, spec, 10)) |n| {
        for (jobs.items, 0..) |j, k| if (j.num == n and n != 0) return k;
        return null;
    } else |_| {}
    var sub = false;
    var pat = spec;
    if (pat.len > 0 and pat[0] == '?') {
        sub = true;
        pat = pat[1..];
    }
    var k = jobs.items.len;
    while (k > 0) {
        k -= 1;
        const j = jobs.items[k];
        if (j.num == 0) continue;
        if (if (sub) std.mem.indexOf(u8, j.cmd, pat) != null else std.mem.startsWith(u8, j.cmd, pat)) return k;
    }
    return null;
}

fn builtinJobs(a: std.mem.Allocator, args: []const []const u8) u8 {
    var long = false;
    var pids_only = false;
    var only_running = false;
    var only_stopped = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        for (args[i][1..]) |ch| switch (ch) {
            'l' => long = true,
            'p' => pids_only = true,
            'r' => only_running = true,
            's' => only_stopped = true,
            'n' => {},
            else => return builtinErr("jobs", "-{c}: invalid option", .{ch}, 2),
        };
    }
    jcUpdate();
    var st: u8 = 0;
    var want = u.Vec(usize).init(a);
    for (args[i..]) |sp| {
        if (jobBySpec(sp)) |k| want.push(k) else {
            serr("jobs: {s}: no such job", .{sp});
            st = 1;
        }
    }
    var k: usize = 0;
    while (k < jobs.items.len) {
        const j = jobs.items[k];
        var show = j.num != 0;
        if (args[i..].len > 0) {
            show = false;
            for (want.items) |w| if (w == k) {
                show = true;
            };
        }
        if (only_running and j.state != .running) show = false;
        if (only_stopped and j.state != .stopped) show = false;
        if (show) {
            if (pids_only) u.outf("{d}\n", .{j.pid}) else printJobLine(a, j, long, false);
            jobs.items[k].notified = true;
        }
        if (show and j.state == .done) {
            removeJobAt(k);
            continue;
        }
        k += 1;
    }
    return st;
}

fn builtinFg(a: std.mem.Allocator, args: []const []const u8, is_bg: bool) u8 {
    const nm = if (is_bg) "bg" else "fg";
    if (!jc) return builtinErr("fg", "no job control", .{}, 1);
    var st: u8 = 0;
    var specs = u.Vec([]const u8).init(a);
    specs.pushSlice(args);
    if (specs.items.len == 0) specs.push("%+");
    for (specs.items) |sp| {
        const k = jobBySpec(sp) orelse {
            serr("{s}: {s}: no such job", .{ nm, if (args.len == 0) "current" else sp });
            st = 1;
            continue;
        };
        const j = jobs.items[k];
        if (j.state == .done) {
            serr("{s}: job has terminated", .{nm});
            st = 1;
            continue;
        }
        if (is_bg) {
            if (j.state == .running) {
                serr("bg: job {d} already in background", .{j.num});
                st = 1;
                continue;
            }
            _ = linux.kill(-j.pid, @enumFromInt(18)); // SIGCONT
            jobs.items[k].state = .running;
            jobs.items[k].notified = true;
            makeCurrent(j.num);
            if (zsh_mode) u.outf("[{d}]  {c} continued  {s}\n", .{ j.num, @as(u8, if (j.num == curJobNum()) '+' else if (j.num == prevJobNum()) '-' else ' '), j.cmd }) else u.outf("[{d}]{c} {s} &\n", .{ j.num, @as(u8, if (j.num == curJobNum()) '+' else if (j.num == prevJobNum()) '-' else ' '), j.cmd });
            continue;
        }
        if (zsh_mode) u.outf("[{d}]  {c} {s: <9}  {s}\n", .{ j.num, @as(u8, if (j.num == curJobNum()) '+' else if (j.num == prevJobNum()) '-' else ' '), if (j.state == .stopped) "continued" else "running", j.cmd }) else u.outf("{s}\n", .{j.cmd});
        jobs.items[k].state = .running;
        makeCurrent(j.num);
        tcSetPgrp(j.pid);
        if (j.state == .stopped) _ = linux.kill(-j.pid, @enumFromInt(18));
        st = waitJob(j.pids, j.pid, null, j.cmd, false);
    }
    return st;
}

fn builtinDisown(a: std.mem.Allocator, args: []const []const u8) u8 {
    _ = a;
    var st: u8 = 0;
    var all = false;
    var any = false;
    for (args) |x| {
        if (x.len > 1 and x[0] == '-') {
            for (x[1..]) |ch| if (ch == 'a') {
                all = true;
            };
            continue;
        }
        any = true;
        const k = jobBySpec(x) orelse {
            serr("disown: {s}: no such job", .{x});
            st = 1;
            continue;
        };
        removeJobAt(k);
    }
    if (all) jobs.items.len = 0;
    if (!any and !all) {
        if (jobBySpec("%+")) |k| removeJobAt(k) else st = 1;
    }
    return st;
}

/// rewrite %n arguments of kill into process-group targets
fn killArgs(a: std.mem.Allocator, argv: []const []const u8) []const []const u8 {
    var has = false;
    for (argv[1..]) |x| if (x.len > 0 and x[0] == '%') {
        has = true;
    };
    if (!has) return argv;
    var out = u.Vec([]const u8).init(a);
    out.push(argv[0]);
    var dashed = false;
    for (argv[1..]) |x| {
        if (x.len > 0 and x[0] == '%') {
            if (jobBySpec(x)) |k| {
                if (!dashed) {
                    out.push("--");
                    dashed = true;
                }
                out.push(u.allocPrint(a, "-{d}", .{jobs.items[k].pid}) catch x);
            } else {
                serr("kill: {s}: no such job", .{x});
                out.push("0");
            }
        } else out.push(x);
    }
    return out.items;
}

/// Children of "&!", which are no jobs.
var loose = u.Vec(i32).init(A);
fn notePast(pid: i32, status: u8) void {
    past[past_n % past.len] = .{ .pid = pid, .status = status };
    past_n += 1;
}
fn reapBg() void {
    var k: usize = 0;
    while (k < loose.items.len) {
        var st: u32 = 0;
        const rc = linux.waitpid(loose.items[k], &st, 1);
        if (rc == 0) {
            k += 1;
            continue;
        }
        if (u.ok(rc)) notePast(loose.items[k], waitStatus(st));
        loose.items[k] = loose.items[loose.items.len - 1];
        loose.pop();
    }
    if (jc) {
        // reported (and then forgotten) only before the next prompt: until then the line may
        // use them, however late it gets there, as in `cmd & kill %1; wait %1`
        jcUpdate();
        return;
    }
    for (jobs.items) |*j| {
        if (j.status != null) continue;
        var st: u32 = 0;
        const rc = linux.waitpid(j.pid, &st, 1); // WNOHANG
        if (u.ok(rc) and rc != 0) j.status = waitStatus(st);
    }
}

fn setSignal(sig: usize, mode: enum { dfl, ign, catch_ }) void {
    var act = linux.Sigaction{
        .handler = .{ .handler = switch (mode) {
            .dfl => null,
            .ign => @ptrFromInt(1),
            .catch_ => sigHandler,
        } },
        .mask = @splat(0),
        .flags = 0,
    };
    _ = linux.sigaction(@enumFromInt(sig), &act, null);
}

var parent_trap_cmd: [65]?[]const u8 = @splat(null);
var parent_trap_ign: [65]bool = @splat(false);
var parent_exit: ?[]const u8 = null;
var parent_err: ?[]const u8 = null;
var trap_touched = false;

/// fork with all signals held back; the child takes them once childInit() has set up how it
/// handles them. Otherwise a `kill` right after `cmd &` would meet what the shell itself does
/// (an interactive one ignores SIGTERM) and get lost.
pub fn forkShell() usize {
    const all = linux.sigfillset();
    var before: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &all, &before);
    const pid = linux.fork();
    if (pid == 0) child_mask = before else _ = linux.sigprocmask(linux.SIG.SETMASK, &before, null);
    return pid;
}
var child_mask: linux.sigset_t = undefined;

pub fn childInit() void {
    if (!in_subshell) {
        parent_trap_cmd = trap_cmd;
        parent_trap_ign = trap_ign;
        parent_exit = trap_exit;
        parent_err = trap_err;
        trap_touched = false;
    }
    in_subshell = true;
    subshell_level += 1;
    jobs.items.len = 0;
    loose.items.len = 0;
    trap_exit = null;
    if (!opt_T) trap_debug = null;
    if (!opt_E) trap_err = null;
    var sig: usize = 1;
    while (sig < 64) : (sig += 1) {
        if (trap_cmd[sig] != null) {
            trap_cmd[sig] = null;
            setSignal(sig, .dfl);
        }
    }
    pending_sigs = 0;
    if (interactive) {
        // children of an interactive shell get default signal handling
        setSignal(2, .dfl);
        setSignal(3, .dfl);
        setSignal(15, .dfl);
        setSignal(20, .dfl);
        setSignal(21, .dfl);
        setSignal(22, .dfl);
    }
    jc = false;
    _ = linux.sigprocmask(linux.SIG.SETMASK, &child_mask, null);
}

pub fn exitChild(status: u8) noreturn {
    var code: u8 = if (flow == .exit_) @intCast(flow_n & 0xff) else status;
    if (trap_exit != null) {
        last_status = code;
        flow = .none;
        runExitTrap();
        if (flow == .exit_) code = @intCast(flow_n & 0xff);
    }
    linux.exit_group(code);
}

pub fn cmdSubst(a: std.mem.Allocator, text: []const u8) ShErr![]const u8 {
    const tt = std.mem.trim(u8, text, " \t\n");
    if (tt.len > 1 and tt[0] == '<' and tt[1] != '<' and tt[1] != '(' and tt[1] != '&') {
        const wd = std.mem.trim(u8, tt[1..], " \t");
        if (wd.len > 0 and std.mem.indexOfAny(u8, wd, " \t\n;&|<>()") == null) {
            const path = try expandOne(a, wd, false);
            if (readWhole(path)) |data| {
                var d = data;
                while (d.len > 0 and d[d.len - 1] == '\n') d = d[0 .. d.len - 1];
                last_status = 0;
                cmdsub_status = 0;
                return a.dupe(u8, d) catch return error.OutOfMemory;
            }
            if (zsh_mode) serr("no such file or directory: {s}", .{path}) else serr("{s}: No such file or directory", .{path});
            last_status = 1;
            cmdsub_status = 1;
            return "";
        }
    }
    var fds: [2]i32 = undefined;
    if (u.errno(linux.pipe(&fds)) != .SUCCESS) return fatal(1, "cannot create pipe", .{});
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) return fatal(1, "fork failed", .{});
    if (pid_raw == 0) {
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        _ = linux.close(fds[1]);
        childInit();
        cmd_mode = false;
        if (!posix and !shoptGet("inherit_errexit")) opt_e = false;
        const st = evalAs("cmdsubst", text);
        exitChild(st);
    }
    _ = linux.close(fds[1]);
    var out = u.Vec(u8).init(a);
    var buf: [4096]u8 = undefined;
    while (true) {
        const r = linux.read(fds[0], &buf, buf.len);
        if (u.errno(r) == .INTR) continue;
        if (!u.ok(r) or r == 0) break;
        out.pushSlice(buf[0..r]);
    }
    _ = linux.close(fds[0]);
    last_status = waitFor(@intCast(pid_raw));
    cmdsub_status = last_status;
    if (bash_mode and std.mem.indexOfScalar(u8, out.items, 0) != null) {
        serr("warning: command substitution: ignored null byte in input", .{});
        var kept: usize = 0;
        for (out.items) |ch| if (ch != 0) {
            out.items[kept] = ch;
            kept += 1;
        };
        out.items.len = kept;
    }
    var s = out.items;
    while (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
    return s;
}

var cmdsub_status: u8 = 0;

/// Standard output into a file in memory, for what runs in the shell itself.
const Capture = struct {
    file: i32,
    saved: i32,

    fn start() ?Capture {
        u.flush();
        const mfd = linux.memfd_create("sh-capture", linux.MFD.CLOEXEC);
        const saved = linux.fcntl(1, 1030, 10);
        if (!u.ok(mfd)) return null;
        _ = linux.dup2(@intCast(mfd), 1);
        return .{ .file = @intCast(mfd), .saved = if (u.ok(saved)) @intCast(saved) else -1 };
    }
    fn end(self: Capture, a: std.mem.Allocator) []const u8 {
        u.flush();
        if (self.saved >= 0) {
            _ = linux.dup2(self.saved, 1);
            _ = linux.close(self.saved);
        } else _ = linux.close(1);
        _ = u.seek(self.file, 0, 0);
        var all = u.Vec(u8).init(a);
        var buf: [4096]u8 = undefined;
        while (true) {
            const r = linux.read(self.file, &buf, buf.len);
            if (!u.ok(r) or r == 0) break;
            all.pushSlice(buf[0..r]);
        }
        _ = linux.close(self.file);
        return all.items;
    }
};

/// ${ commands; } runs in this shell and gives its output, ${| commands; } gives $REPLY.
fn hereSubst(a: std.mem.Allocator, body: []const u8) ShErr![]const u8 {
    var result: []const u8 = "";
    if (body[0] == '|') {
        const old = copyVar(vars.get("REPLY"));
        dropVar("REPLY");
        _ = evalString(body[1..]);
        result = a.dupe(u8, getVar("REPLY") orelse "") catch return error.OutOfMemory;
        restoreVar("REPLY", old);
    } else {
        const cap = Capture.start() orelse return fatal(1, "cannot create a temporary file", .{});
        _ = evalString(body);
        result = cap.end(a);
        while (result.len > 0 and result[result.len - 1] == '\n') result = result[0 .. result.len - 1];
    }
    if (flow == .return_) flow = .none;
    cmdsub_status = last_status;
    return if (flow == .none) result else error.Abort;
}

/// Of zsh: for `read -p` and `print -p`.
pub var coproc_ends = [2]i32{ -1, -1 };
/// coproc: the command with both ends in ${NAME[0]} (its output) and ${NAME[1]} (its input).
fn execCoproc(n: *Node) u8 {
    var from: [2]i32 = undefined;
    var to: [2]i32 = undefined;
    if (!u.ok(linux.pipe2(&from, .{ .CLOEXEC = true })) or !u.ok(linux.pipe2(&to, .{ .CLOEXEC = true }))) {
        serr("cannot create pipe", .{});
        return 1;
    }
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) {
        serr("fork failed", .{});
        return 1;
    }
    if (pid_raw == 0) {
        jcChild(0, false);
        childInit();
        _ = linux.dup2(to[0], 0);
        _ = linux.dup2(from[1], 1);
        for ([_]i32{ from[0], from[1], to[0], to[1] }) |fd| if (fd > 2) {
            _ = linux.close(fd);
        };
        const ch = n.children[0];
        exitChild(if (ch.kind == .simple) execSimple(ch, true) else execNode(ch));
    }
    _ = linux.close(from[1]);
    _ = linux.close(to[0]);
    var ends = [2]i32{ from[0], to[1] };
    for (&ends) |*fd| {
        // out of the way of the numbers that scripts use
        const high = linux.fcntl(fd.*, 1030, 60);
        if (!u.ok(high)) continue;
        _ = linux.close(fd.*);
        fd.* = @intCast(high);
    }
    const pid: i32 = @intCast(pid_raw);
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    if (zsh_mode) {
        for (coproc_ends) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        coproc_ends = ends;
        startedJob(pid, n);
        return 0;
    }
    _ = setElem(a, n.name, "0", fmtU(a, ends[0]), false);
    _ = setElem(a, n.name, "1", fmtU(a, ends[1]), false);
    _ = setVar(u.allocPrint(a, "{s}_PID", .{n.name}) catch return 1, fmtU(a, pid));
    startedJob(pid, n);
    return 0;
}

const PsEntry = struct { fd: i32, pid: i32, in: bool };
var ps_list = u.Vec(PsEntry).init(A);

fn procSubst(a: std.mem.Allocator, text: []const u8, is_input: bool) ShErr![]const u8 {
    var fds: [2]i32 = undefined;
    if (u.errno(linux.pipe(&fds)) != .SUCCESS) return fatal(1, "cannot create pipe", .{});
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) return fatal(1, "fork failed", .{});
    if (pid_raw == 0) {
        for (ps_list.items) |pe| if (pe.fd >= 0) {
            _ = linux.close(pe.fd);
        };
        if (is_input) {
            _ = linux.close(fds[0]);
            _ = linux.dup2(fds[1], 1);
            _ = linux.close(fds[1]);
        } else {
            _ = linux.close(fds[1]);
            _ = linux.dup2(fds[0], 0);
            _ = linux.close(fds[0]);
        }
        childInit();
        const st = evalAs(if (is_input) "outsubst" else "insubst", text);
        exitChild(st);
    }
    const mine = if (is_input) fds[0] else fds[1];
    _ = linux.close(if (is_input) fds[1] else fds[0]);
    last_ps = @intCast(pid_raw);
    ps_list.push(.{ .fd = mine, .pid = last_ps, .in = is_input });
    if (bash_mode) last_bg = last_ps;
    return u.allocPrint(a, "/dev/fd/{d}", .{mine}) catch return error.OutOfMemory;
}

/// The last <(...) or >(...), for $sysparams.
pub fn procSubstPid() i32 {
    return last_ps;
}
var last_ps: i32 = 0;

/// Files of =(...), which go away with the command that they are for.
var temp_files = u.Vec([]const u8).init(A);
fn tempSubst(a: std.mem.Allocator, text: []const u8) ShErr![]const u8 {
    const path = std.mem.concat(a, u8, &.{ getVar("TMPPREFIX") orelse "/tmp/zsh", "XXXXXX" }) catch return error.OutOfMemory;
    const z = u.zstr(path);
    const fd = c.mkstemp(@constCast(z.ptr));
    if (fd < 0) return fatal(1, "process substitution failed", .{});
    const pid = forkShell();
    if (pid == 0) {
        _ = linux.dup2(fd, 1);
        childInit();
        exitChild(evalAs("equalsubst", text));
    }
    _ = linux.close(fd);
    if (u.ok(pid)) _ = waitFor(@intCast(pid));
    temp_files.push(own(z));
    return a.dupe(u8, z) catch return error.OutOfMemory;
}

var exec_redirects = false; // the redirections of this command stay
fn psCleanup(mark: usize) void {
    defer exec_redirects = false;
    if (temp_files.items.len > 0 and !in_subshell and func_depth == 0) {
        for (temp_files.items) |x| {
            _ = linux.unlink(u.zstr(x));
            A.free(x);
        }
        temp_files.items.len = 0;
    }
    while (ps_list.items.len > mark) {
        const pe = ps_list.items[ps_list.items.len - 1];
        ps_list.pop();
        if (pe.fd >= 0) _ = linux.close(pe.fd);
        // what a command writes to is given the time to end; `exec > >(...)` goes on with it
        if (pe.in or exec_redirects) {
            loose.push(pe.pid);
            continue;
        }
        const st = waitFor(pe.pid);
        notePast(pe.pid, st);
    }
}

const Saved = struct { fd: i32, saved: i32 };

fn saveFd(saves: ?*u.Vec(Saved), fd: i32) void {
    const sv = saves orelse return;
    for (sv.items) |e| if (e.fd == fd) return;
    const rc = linux.fcntl(fd, 1030, 10); // F_DUPFD_CLOEXEC >= 10
    sv.push(.{ .fd = fd, .saved = if (u.ok(rc)) @intCast(rc) else -1 });
}

fn restoreFds(saves: *u.Vec(Saved)) void {
    var i = saves.items.len;
    while (i > 0) {
        i -= 1;
        const e = saves.items[i];
        if (e.saved >= 0) {
            _ = linux.dup2(e.saved, e.fd);
            _ = linux.close(e.saved);
        } else _ = linux.close(e.fd);
    }
    saves.deinit();
}

fn redirErr(comptime fmt: []const u8, args: anytype) bool {
    serr(fmt, args);
    last_status = 1;
    return false;
}

fn moveFd(fd: i32, target: i32) bool {
    if (fd == target) return true;
    const rc = linux.dup2(fd, target);
    _ = linux.close(fd);
    return u.ok(rc);
}

/// zsh: `> a > b` writes to both, `< a < b` reads one after the other.
var pipe_redirs: ?[*]const P.Redir = null; // of the command whose output is a pipe already
fn sharesFd(redirs: []const P.Redir, k: usize) bool {
    const r = redirs[k];
    if (r.fdvar.len > 0 or !Z.opt(.multios)) return false;
    const input = r.op == .in;
    if (!input and r.op != .out and r.op != .append and r.op != .clobber) return false;
    // `cmd > file | cat`: the pipe comes first
    if (!input and r.fd == 1 and pipe_redirs == redirs.ptr) return for (redirs[0..k]) |x| {
        if (x.fd == 1 and (x.op == .dup_out or x.op == .dup_in)) break false;
    } else true;
    for (redirs[0..k]) |x| if (x.fd == r.fd and x.fdvar.len == 0) {
        if (if (input) x.op == .in else x.op == .out or x.op == .append or x.op == .clobber) return true;
    };
    return false;
}
fn hasShared(redirs: []const P.Redir) bool {
    if (!zsh_mode or redirs.len == 0) return false;
    for (0..redirs.len) |k| if (sharesFd(redirs, k)) return true;
    return false;
}
/// Puts a process between `fd`, which has been opened already, and the file `second`.
fn shareFd(fd: i32, second: i32, input: bool) bool {
    var fds: [2]i32 = undefined;
    if (!u.ok(linux.pipe(&fds))) return false;
    const pid = forkShell();
    if (pid == 0) {
        childInit();
        const mine = if (input) fds[1] else fds[0];
        _ = linux.close(if (input) fds[0] else fds[1]);
        var buf: [8192]u8 = undefined;
        const from = [_]i32{ if (input) fd else mine, second };
        for (from[0 .. 1 + @as(usize, @intFromBool(input))]) |f| while (true) {
            const n = linux.read(f, &buf, buf.len);
            if (u.errno(n) == .INTR) continue;
            if (!u.ok(n) or n == 0) break;
            const to = [_]i32{ if (input) mine else fd, second };
            for (to[0 .. 2 - @as(usize, @intFromBool(input))]) |t| {
                var at: usize = 0;
                while (at < n) {
                    const w = linux.write(t, buf[at..].ptr, n - at);
                    if (!u.ok(w)) break;
                    at += w;
                }
            }
        };
        linux.exit_group(0);
    }
    _ = linux.close(second);
    _ = linux.dup2(if (input) fds[0] else fds[1], fd);
    _ = linux.close(fds[0]);
    _ = linux.close(fds[1]);
    if (!u.ok(pid)) return false;
    ps_list.push(.{ .fd = -1, .in = false, .pid = @intCast(pid) });
    return true;
}
fn openError(path: []const u8, en: linux.E) bool {
    return redirErr("{s}: {s}", .{ lowerErr(en), path });
}

fn applyRedirs(a: std.mem.Allocator, redirs: []const P.Redir, saves: ?*u.Vec(Saved)) bool {
    for (redirs, 0..) |r0, at| {
        var r = r0;
        if (r.fdvar.len > 0) {
            if ((r.op == .dup_out or r.op == .dup_in) and std.mem.eql(u8, r.word, "-")) {
                const fv = lookup(a, r.fdvar) orelse return redirErr("{s}: ambiguous redirect", .{r.fdvar});
                const nfd = std.fmt.parseInt(i32, fv, 10) catch return redirErr("{s}: bad fd number", .{fv});
                _ = linux.close(nfd);
                continue;
            }
            const nf = linux.fcntl(2, 0, 10);
            if (!u.ok(nf)) return redirErr("cannot allocate a file descriptor", .{});
            r.fd = @intCast(nf);
            if (!setVar(r.fdvar, fmtU(a, nf))) return false;
        }
        if (r.fdvar.len == 0) saveFd(saves, r.fd); // {name}> stays open
        switch (r.op) {
            .in, .out, .append, .rdwr, .clobber => {
                const path = expandOne(a, r.word, false) catch return false;
                var flags: std.posix.O = undefined;
                switch (r.op) {
                    .in => flags = .{ .ACCMODE = .RDONLY },
                    .out, .clobber => flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
                    .append => flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
                    else => flags = .{ .ACCMODE = .RDWR, .CREAT = true },
                }
                if (r.op == .out and opt_C) {
                    if (u.stat(path, true)) |st| {
                        if (st.mode & linux.S.IFMT == linux.S.IFREG) return if (zsh_mode) openError(path, .EXIST) else redirErr("cannot create {s}: File exists", .{path});
                    }
                    flags.EXCL = false;
                }
                var z = u.PathZ{};
                defer z.deinit();
                const rc = u.open(z.set(path), flags, 0o666);
                if (!u.ok(rc)) {
                    const en = u.errno(rc);
                    if (zsh_mode) return openError(path, en);
                    if (r.op == .in or en == .NOENT and r.op == .rdwr) return redirErr("cannot open {s}: {s}", .{ path, u.strerr(en) });
                    return redirErr("cannot create {s}: {s}", .{ path, u.strerr(en) });
                }
                if (zsh_mode and sharesFd(redirs, at)) {
                    if (!shareFd(r.fd, @intCast(rc), r.op == .in)) return redirErr("cannot create pipe", .{});
                    continue;
                }
                if (!moveFd(@intCast(rc), r.fd)) return redirErr("{d}: Bad file descriptor", .{r.fd});
            },
            .dup_in, .dup_out => {
                const w = expandOne(a, r.word, false) catch return false;
                if (std.mem.eql(u8, w, "-")) {
                    _ = linux.close(r.fd);
                    continue;
                }
                const src = if (zsh_mode and std.mem.eql(u8, w, "p")) blk: {
                    // what the coprocess writes or reads
                    const end = coproc_ends[@intFromBool(r.op == .dup_out)];
                    if (end < 0) return redirErr("no coprocess", .{});
                    break :blk end;
                } else std.fmt.parseInt(i32, w, 10) catch return redirErr("{s}: bad fd number", .{w});
                if (src == r.fd) continue;
                if (!u.ok(linux.dup2(src, r.fd))) return if (zsh_mode) redirErr("{d}: bad file descriptor", .{src}) else redirErr("{d}: Bad file descriptor", .{src});
            },
            .herestr => {
                var e = Exp.init(a, false);
                e.assign = true;
                expandInto(&e, r.word, false, false) catch return false;
                e.finish();
                var o = u.Vec(u8).init(a);
                for (e.fields.items) |f| o.pushSlice(f.buf);
                o.push('\n');
                const mfd = linux.memfd_create("sh-herestring", 0);
                if (!u.ok(mfd)) return redirErr("cannot create here-string", .{});
                const fd: i32 = @intCast(mfd);
                var off: usize = 0;
                while (off < o.items.len) {
                    const w = linux.write(fd, o.items.ptr + off, o.items.len - off);
                    if (!u.ok(w)) break;
                    off += w;
                }
                _ = u.seek(@intCast(fd), 0, 0);
                if (!moveFd(fd, r.fd)) return redirErr("here-string failed", .{});
            },
            .both_out, .both_append => {
                const path = expandOne(a, r.word, false) catch return false;
                var flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = r.op == .both_out, .APPEND = r.op == .both_append };
                if (r.op == .both_out and opt_C) {
                    if (u.stat(path, true)) |st| {
                        if (st.mode & linux.S.IFMT == linux.S.IFREG) return redirErr("cannot create {s}: File exists", .{path});
                    }
                }
                flags.EXCL = false;
                var z = u.PathZ{};
                defer z.deinit();
                const rc = u.open(z.set(path), flags, 0o666);
                if (!u.ok(rc)) return if (zsh_mode) openError(path, u.errno(rc)) else redirErr("cannot create {s}: {s}", .{ path, u.strerr(u.errno(rc)) });
                saveFd(saves, 2);
                if (!u.ok(linux.dup2(@intCast(rc), 2))) return redirErr("2: Bad file descriptor", .{});
                if (!moveFd(@intCast(rc), 1)) return redirErr("1: Bad file descriptor", .{});
            },
            .heredoc => {
                const hd = r.heredoc.?;
                var body: []const u8 = hd.body;
                if (!hd.quoted) {
                    var e = Exp.init(a, false);
                    expandInto(&e, hd.body, true, false) catch return false;
                    e.finish();
                    var o = u.Vec(u8).init(a);
                    for (e.fields.items) |f| o.pushSlice(f.buf);
                    body = o.items;
                }
                const mfd = linux.memfd_create("sh-heredoc", 0);
                if (!u.ok(mfd)) return redirErr("cannot create here-document", .{});
                const fd: i32 = @intCast(mfd);
                var off: usize = 0;
                while (off < body.len) {
                    const w = linux.write(fd, body.ptr + off, body.len - off);
                    if (!u.ok(w)) break;
                    off += w;
                }
                _ = u.seek(@intCast(fd), 0, 0);
                if (!moveFd(fd, r.fd)) return redirErr("here-document failed", .{});
            },
        }
    }
    return true;
}

// ===================== execution =====================
/// Before a command: note it for $BASH_COMMAND and run the DEBUG trap.
fn beforeCommand(n: *Node) void {
    if (running_trap) return;
    cur_cmd = n;
    const cmd = trap_debug orelse return;
    if (!opt_T and !zsh_mode and func_depth + source_depth > trap_debug_depth) return;
    runTrap(cmd);
}
fn runTrap(cmd: []const u8) void {
    running_trap = true;
    const saved = last_status;
    const line = cur_line;
    _ = contained(evalAs("trap", cmd), 1);
    cur_line = line;
    last_status = saved;
    running_trap = false;
}

var err_told = false; // zsh: the function has already run the trap for this
fn errCheck(status: u8) void {
    if (status == 0 or noerr > 0 or flow == .exit_ or flow == .discard) return;
    if (trap_err) |cmd| {
        // functions do not inherit it without `set -E`
        if (!running_trap and (opt_E or zsh_mode or func_depth <= trap_err_depth) and !err_told) {
            const saved = last_status;
            last_status = status;
            runTrap(cmd);
            last_status = saved;
            err_told = zsh_mode;
        }
    }
    if (opt_e) {
        flow = .exit_;
        flow_n = status;
    } else if (zsh_mode and Z.opt(.errreturn)) {
        flow = if (func_depth + source_depth > 0) .return_ else .exit_;
        flow_n = status;
    }
}

fn execNode(n: *Node) u8 {
    const st: u8 = switch (n.kind) {
        .list => execList(n),
        .andor => execAndOr(n),
        .pipeline => execPipeline(n),
        .simple => execSimple(n, false),
        .subshell, .group, .if_, .while_, .until_, .for_, .case_, .for_arith, .dbracket, .arith, .select_, .repeat_, .anon, .always => execCompound(n),
        .autoload => 1,
        .coproc => execCoproc(n),
        .time_ => execTime(n),
        .funcdef => blk: {
            if (posix and bash_mode and isSpecial(n.name)) {
                serr("`{s}': is a special builtin", .{n.name});
                break :blk 1;
            }
            // zsh: function name"$suffix"() { ... }
            if (zsh_mode and std.mem.indexOfAny(u8, n.name, "$\"'\\`{") != null) {
                // and function hook_${^list} { ... } makes several
                var arena = takeArena();
                defer giveArena(&arena);
                for (expandWords(arena.allocator(), &.{n.name}, false) catch break :blk 1) |x| defineFunction(x, n.children[0]);
                break :blk 0;
            }
            const name = n.name;
            defineFunction(name, n.children[0]);
            break :blk 0;
        },
    };
    last_status = st;
    // bash: what ran inside a compound command has set PIPESTATUS already
    if (!zsh_mode) switch (n.kind) {
        .group, .if_, .while_, .until_, .for_, .case_, .for_arith => return st,
        else => {},
    };
    switch (n.kind) {
        .simple, .subshell, .group, .if_, .while_, .until_, .for_, .case_, .for_arith, .dbracket, .arith, .repeat_, .anon, .always => {
            pipestatus[0] = st;
            pipestatus_n = 1;
        },
        else => {},
    }
    return st;
}

fn execList(n: *Node) u8 {
    var st: u8 = 0;
    for (n.children, 0..) |ch, i| {
        if (flow != .none) break;
        err_told = false;
        if (n.ops[i] == '&' or n.ops[i] == '!') {
            quiet_job = n.ops[i] == '!';
            defer quiet_job = false;
            st = execBackground(ch);
            if (n.ops[i] == '!' and jobs.items.len > 0) { // no job of the shell
                loose.push(jobs.items[jobs.items.len - 1].pid);
                jobs.pop();
            }
        } else {
            st = execNode(ch);
        }
        checkTraps();
        reapBg();
    }
    return st;
}

fn execBackground(n: *Node) u8 {
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) {
        serr("fork failed", .{});
        return 1;
    }
    if (pid_raw == 0) {
        jcChild(0, false);
        childInit();
        if (!interactive) {
            const fd = u.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
            if (u.ok(fd)) _ = moveFd(@intCast(fd), 0);
            // ignore INT/QUIT for async commands when job control is off
            setSignal(2, .ign);
            setSignal(3, .ign);
        }
        const st = if (n.kind == .simple) execSimple(n, true) else execNode(n);
        exitChild(st);
    }
    startedJob(@intCast(pid_raw), n);
    return 0;
}

var quiet_job = false; // of "&!"
fn startedJob(pid: i32, n: *Node) void {
    last_bg = pid;
    jcParent(last_bg, 0, false);
    if (jc) {
        const num = nextJobNum();
        jobs.push(.{ .pid = last_bg, .status = null, .num = num, .cmd = nodeText(A, n), .pids = dupPids(&.{last_bg}), .notified = true });
        makeCurrent(num);
        if (!in_subshell and !quiet_job) u.errf("[{d}] {d}\n", .{ num, last_bg });
    } else jobs.push(.{ .pid = last_bg, .status = null });
}

fn execAndOr(n: *Node) u8 {
    var st: u8 = 0;
    var i: usize = 0;
    const last = n.children.len - 1;
    while (i <= last) : (i += 1) {
        if (i > 0) {
            const op = n.ops[i - 1];
            // skip the operand if the short-circuit condition says so
            if ((op == '&' and st != 0) or (op == '|' and st == 0)) continue;
        }
        const guarded = i < last;
        if (guarded) noerr += 1;
        st = execNode(n.children[i]);
        if (guarded) noerr -= 1;
        if (flow != .none) return st;
        // the status decides whether the next operand runs; later operands see this status
    }
    return st;
}

fn execPipeline(n: *Node) u8 {
    if (n.children.len == 1) {
        if (n.negate) {
            noerr += 1;
            const st = execNode(n.children[0]);
            noerr -= 1;
            return if (flow != .none) st else if (st == 0) 1 else 0;
        }
        return execNode(n.children[0]);
    }
    const count = n.children.len;
    var pids = u.Vec(i32).init(A);
    var prev_read: i32 = -1;
    var i: usize = 0;
    if (n.negate) noerr += 1;
    while (i < count) : (i += 1) {
        var fds: [2]i32 = .{ -1, -1 };
        if (i + 1 < count) {
            if (u.errno(linux.pipe(&fds)) != .SUCCESS) {
                serr("pipe failed", .{});
                break;
            }
        }
        if (i + 1 == count and prev_read >= 0 and (sh_lastpipe and !interactive or zsh_mode and staysHere(n.children[i]))) {
            // last element runs in the current shell
            const saved0 = linux.dup(0);
            _ = linux.dup2(prev_read, 0);
            _ = linux.close(prev_read);
            prev_read = -1;
            const lst = execNode(n.children[i]);
            if (u.ok(saved0)) {
                _ = linux.dup2(@intCast(saved0), 0);
                _ = linux.close(@intCast(saved0));
            }
            lastpipe_status = lst;
            lastpipe_ran = true;
            break;
        }
        const pid_raw = forkShell();
        if (u.errno(pid_raw) != .SUCCESS) {
            serr("fork failed", .{});
            break;
        }
        if (pid_raw == 0) {
            jcChild(if (pids.items.len > 0) pids.items[0] else 0, true);
            if (prev_read >= 0) {
                _ = linux.dup2(prev_read, 0);
                _ = linux.close(prev_read);
            }
            if (fds[1] >= 0) {
                _ = linux.dup2(fds[1], 1);
                _ = linux.close(fds[0]);
                _ = linux.close(fds[1]);
            }
            childInit();
            const ch = n.children[i];
            pipe_redirs = if (fds[1] >= 0 and ch.redirs.len > 0) ch.redirs.ptr else null;
            const st = if (ch.kind == .simple) execSimple(ch, true) else execNode(ch);
            exitChild(st);
        }
        jcParent(@intCast(pid_raw), if (pids.items.len > 0) pids.items[0] else 0, true);
        pids.push(@intCast(pid_raw));
        if (prev_read >= 0) _ = linux.close(prev_read);
        if (fds[1] >= 0) _ = linux.close(fds[1]);
        prev_read = fds[0];
    }
    if (prev_read >= 0) _ = linux.close(prev_read);
    var st: u8 = 0;
    var any_fail: u8 = 0;
    if (pids.items.len > 0) {
        st = waitJob(pids.items, pids.items[0], n, "", true);
        if (bash_mode) cur_line = n.children[count - 1].line;
        for (pipestatus[0..pipestatus_n]) |ps| if (ps != 0) {
            any_fail = ps;
        };
        if (fg_stopped) any_fail = st;
    } else pipestatus_n = 0;
    if (lastpipe_ran) {
        lastpipe_ran = false;
        st = lastpipe_status;
        if (st != 0) any_fail = st;
        if (pipestatus_n < pipestatus.len) {
            pipestatus[pipestatus_n] = st;
            pipestatus_n += 1;
        }
    }
    if (opt_pipefail and any_fail != 0) st = any_fail;
    if (n.negate) {
        noerr -= 1;
        st = if (st == 0) 1 else 0;
    } else errCheck(st);
    return st;
}

/// zsh runs the last part of a pipeline itself, unless that is another program.
fn staysHere(n: *Node) bool {
    if (n.kind == .subshell) return false;
    if (n.kind != .simple or n.words.len == 0) return true;
    return funcs.contains(n.words[0]) or C.isBuiltin(n.words[0]);
}
/// TRAPINT() { ... } is a trap.
fn defineFunction(name: []const u8, body: *Node) void {
    if (funcs.getPtr(name)) |old| old.* = body else funcs.put(A, own(name), body) catch return;
    func_source.put(A, funcs.getKey(name).?, if (cur_source.len > 0) cur_source else if (zsh_mode) script_name else shellName()) catch {};
    if (!zsh_mode) return;
    const top = if (frames.items.len > 0) frames.items[frames.items.len - 1] else null;
    const in_eval: u32 = @intFromBool(top != null and top.?.eval); // zsh counts one too many
    func_line.put(A, funcs.getKey(name).?, fileLine(body.line -| if (top) |f| f.first else 0) + in_eval) catch {};
    if (std.mem.startsWith(u8, name, "TRAP")) trapFunction(name);
}
fn trapFunction(name: []const u8) void {
    const sig = sigByName(if (std.mem.eql(u8, name[4..], "ZERR")) "ERR" else name[4..]) orelse return;
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    _ = builtinTrap(a, &.{ std.mem.concat(a, u8, &.{ name, " ", fmtU(a, sig) }) catch return, if (sig == 65) "ERR" else name[4..] });
}
pub fn dropFunction(name: []const u8) void {
    _ = funcs.remove(name);
    _ = func_exported.remove(name);
}

fn aliasesOn() bool {
    if (zsh_mode) return Z.opt(.aliases);
    return posix or interactive or shoptGet("expand_aliases");
}
fn aliasLookup(name: []const u8) ?[]const u8 {
    return aliases.get(name);
}

fn execCompound(n: *Node) u8 {
    const ps_mark = ps_list.items.len;
    defer psCleanup(ps_mark);
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    var saves = u.Vec(Saved).init(A);
    if (n.redirs.len > 0 and n.kind != .subshell) {
        if (!applyRedirs(a, n.redirs, &saves)) {
            restoreFds(&saves);
            return 1;
        }
    }
    const st: u8 = switch (n.kind) {
        .subshell => execSubshell(n, a),
        .group => execNode(n.children[0]),
        .if_ => execIf(n),
        .while_, .until_ => execWhile(n),
        .for_ => execFor(n, a),
        .for_arith => execForArith(n, a),
        .select_ => execSelect(n, a),
        .case_ => execCase(n, a),
        .dbracket, .arith => blk: {
            cur_line = n.line;
            beforeCommand(n);
            break :blk if (n.kind == .arith) execArithCmd(n, a) else execDbracket(n, a);
        },
        .repeat_ => execRepeat(n, a),
        .anon => blk: {
            var argv = u.Vec([]const u8).init(a);
            cur_line = n.line;
            argv.push("(anon)");
            argv.pushSlice(expandWords(a, n.words, false) catch break :blk 1);
            break :blk callFunction(n.children[0], argv.items);
        },
        .always => execAlways(n),
        else => 0,
    };
    if (saves.items.len > 0) restoreFds(&saves);
    if (n.kind == .dbracket or n.kind == .arith) errCheck(st);
    return st;
}

fn execRepeat(n: *Node, a: std.mem.Allocator) u8 {
    var st: u8 = 0;
    var left = (Z.calc(a, expandOne(a, n.words[0], false) catch return 1) catch return 1).int();
    loop_depth += 1;
    defer loop_depth -= 1;
    while (left > 0) : (left -= 1) {
        st = execNode(n.children[0]);
        checkTraps();
        if (loopFlow() == .stop) break;
    }
    return st;
}
/// { ... } always { ... }: the second part runs whatever the first one did.
fn execAlways(n: *Node) u8 {
    const st = execNode(n.children[0]);
    const f = flow;
    const k = flow_n;
    // the shell itself is about to end
    if (f == .return_ and func_depth + source_depth == 0 or f == .exit_ and func_depth == 0) return st;
    _ = setVar("TRY_BLOCK_ERROR", if (f == .discard) "1" else "0");
    flow = .none;
    last_status = st;
    _ = execNode(n.children[1]);
    if (flow == .none and !(f == .discard and std.mem.eql(u8, getVar("TRY_BLOCK_ERROR") orelse "", "0"))) {
        flow = f;
        flow_n = k;
    }
    return st;
}

fn execSubshell(n: *Node, a: std.mem.Allocator) u8 {
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) {
        serr("fork failed", .{});
        return 1;
    }
    if (pid_raw == 0) {
        jcChild(0, true);
        childInit();
        cmd_mode = false;
        if (n.redirs.len > 0 and !applyRedirs(a, n.redirs, null)) linux.exit_group(1);
        const st = execNode(n.children[0]);
        exitChild(st);
    }
    jcParent(@intCast(pid_raw), 0, true);
    const one = [1]i32{@intCast(pid_raw)};
    const st = waitJob(&one, @intCast(pid_raw), n, "", false);
    if (bash_mode) {
        cur_line = n.line;
        if (!running_trap) cur_cmd = n;
    }
    errCheck(st);
    return st;
}

fn execIf(n: *Node) u8 {
    const pairs = if (n.has_else) (n.children.len - 1) / 2 else n.children.len / 2;
    var k: usize = 0;
    while (k < pairs) : (k += 1) {
        noerr += 1;
        const cs = execNode(n.children[2 * k]);
        noerr -= 1;
        if (flow != .none) return cs;
        if (cs == 0) return execNode(n.children[2 * k + 1]);
    }
    if (n.has_else) return execNode(n.children[n.children.len - 1]);
    return 0;
}

fn loopFlow() enum { next, stop } {
    switch (flow) {
        .break_ => {
            if (flow_n > 1) {
                flow_n -= 1;
            } else flow = .none;
            return .stop;
        },
        .continue_ => {
            if (flow_n > 1) {
                flow_n -= 1;
                return .stop;
            }
            flow = .none;
            return .next;
        },
        .none => return .next,
        else => return .stop,
    }
}

fn execWhile(n: *Node) u8 {
    var st: u8 = 0;
    const until = n.kind == .until_;
    loop_depth += 1;
    defer loop_depth -= 1;
    while (true) {
        noerr += 1;
        const cs = execNode(n.children[0]);
        noerr -= 1;
        if (flow != .none) break;
        if ((cs == 0) == until) break;
        st = execNode(n.children[1]);
        checkTraps();
        if (loopFlow() == .stop) break;
    }
    return st;
}

fn execFor(n: *Node, a: std.mem.Allocator) u8 {
    var st: u8 = 0;
    var items: []const []const u8 = undefined;
    if (n.has_in) {
        items = expandWords(a, n.words, false) catch return last_status;
    } else {
        // copies: the body may use `set` or `shift`
        var copy = u.Vec([]const u8).init(a);
        for (pos_args.items) |x| copy.push(a.dupe(u8, x) catch return 1);
        items = copy.items;
    }
    loop_depth += 1;
    defer loop_depth -= 1;
    if (std.mem.indexOfScalar(u8, n.name, ' ') != null) {
        // zsh: for a b in ...
        var at: usize = 0;
        while (at < items.len) {
            cur_line = n.line;
            var names = std.mem.splitScalar(u8, n.name, ' ');
            while (names.next()) |nm| : (at += 1) if (!setLoopVar(a, nm, if (at < items.len) items[at] else "")) return 1;
            st = execNode(n.children[0]);
            checkTraps();
            if (loopFlow() == .stop) break;
        }
        return st;
    }
    for (items) |it| {
        cur_line = n.line;
        beforeCommand(n);
        if (opt_x and zsh_mode) traceText(std.mem.concat(a, u8, &.{ n.name, "=", it }) catch "") else if (opt_x) traceText(std.mem.concat(a, u8, &.{ "for ", n.name, " in ", std.mem.join(a, " ", if (n.has_in) n.words else &.{"\"$@\""}) catch "" }) catch "");
        if (!setLoopVar(a, n.name, it)) return 1;
        st = execNode(n.children[0]);
        checkTraps();
        if (loopFlow() == .stop) break;
    }
    return st;
}
/// zsh: `for 1 in ...` changes the parameters
fn setLoopVar(a: std.mem.Allocator, name: []const u8, val: []const u8) bool {
    if (std.ascii.isDigit(name[0])) return Z.setScalar(a, name, val, false) catch false;
    return setVar(name, val);
}

fn execCase(n: *Node, a: std.mem.Allocator) u8 {
    cur_line = n.line;
    beforeCommand(n);
    const word = expandOne(a, n.words[0], false) catch return last_status;
    if (opt_x and !zsh_mode) traceText(std.mem.concat(a, u8, &.{ "case ", quoteAsNeeded(a, word), " in" }) catch "");
    var st: u8 = 0;
    var i: usize = 0;
    var forced = false; // ";&" runs the next body without testing
    while (i < n.cases.len) : (i += 1) {
        const item = n.cases[i];
        var hit = forced;
        forced = false;
        if (opt_x and zsh_mode and !hit) traceText(std.mem.concat(a, u8, &.{ "case ", word, " (", std.mem.join(a, "|", item.patterns) catch "", ")" }) catch "");
        if (!hit) for (item.patterns) |p| {
            const pat = patternFrom(a, p, false) catch return last_status;
            if (if (zsh_mode) G.test_(a, pat, word) else fnm(pat, word)) {
                hit = true;
                break;
            }
        };
        if (!hit) continue;
        st = if (item.body) |b| execNode(b) else 0;
        if (item.term == 1) {
            forced = true;
            continue;
        }
        if (item.term >= 2) continue;
        return st;
    }
    return st;
}

fn arithText(a: std.mem.Allocator, expr: []const u8) ?i64 {
    var e = Exp.init(a, false);
    expandInto(&e, expr, true, false) catch return null;
    e.finish();
    var o = u.Vec(u8).init(a);
    for (e.fields.items) |f| o.pushSlice(f.buf);
    return evalArith(a, o.items) catch null;
}

fn execArithCmd(n: *Node, a: std.mem.Allocator) u8 {
    if (opt_x and !zsh_mode) traceText(std.mem.concat(a, u8, &.{ "((", n.words[0], "))" }) catch "");
    if (zsh_mode) {
        const t = quotedOrFail(a, n.words[0]) catch return 1;
        if (opt_x) traceText(std.mem.concat(a, u8, &.{ "((  ", std.mem.trim(u8, t, " "), "  ))" }) catch "");
        const x = Z.calc(a, t) catch {
            // only this command fails
            if (flow == .exit_ or flow == .discard) flow = .none;
            return 2;
        };
        return @intFromBool(!x.truth());
    }
    const v = arithText(a, n.words[0]) orelse {
        last_status = 1;
        arith_reported = false;
        return 1;
    };
    return if (v != 0) 0 else 1;
}

fn execForArith(n: *Node, a: std.mem.Allocator) u8 {
    var st: u8 = 0;
    if (n.words[0].len > 0) _ = arithText(a, n.words[0]) orelse return 1;
    loop_depth += 1;
    defer loop_depth -= 1;
    var arena = takeArena(); // for one step of the loop
    defer giveArena(&arena);
    while (true) : (_ = arena.reset(.{ .retain_with_limit = 16384 })) {
        if (n.words[1].len > 0) {
            const c0 = arithText(arena.allocator(), n.words[1]) orelse return 1;
            if (c0 == 0) break;
        }
        st = execNode(n.children[0]);
        checkTraps();
        if (loopFlow() == .stop) break;
        if (n.words[2].len > 0) _ = arithText(arena.allocator(), n.words[2]) orelse return 1;
    }
    return st;
}

fn execSelect(n: *Node, a: std.mem.Allocator) u8 {
    var items = u.Vec([]const u8).init(a);
    if (n.has_in) {
        const w = expandWords(a, n.words, false) catch return last_status;
        items.pushSlice(w);
    } else for (pos_args.items) |x| items.push(a.dupe(u8, x) catch return 1);
    if (items.items.len == 0) return 0;
    var st: u8 = 0;
    loop_depth += 1;
    defer loop_depth -= 1;
    var show = true;
    while (true) {
        if (show) {
            if (zsh_mode) C.selectList(items.items) else for (items.items, 0..) |it, k| u.errf("{d}) {s}\n", .{ k + 1, it });
        }
        show = false;
        u.err(getVar("PS3") orelse "#? ");
        var line = u.Vec(u8).init(a);
        var got = false;
        while (true) {
            const b = readByte(0) orelse break;
            got = true;
            if (b == '\n') break;
            line.push(b);
        }
        if (!got) {
            u.err("\n");
            break;
        }
        _ = setVar("REPLY", line.items);
        const num = std.fmt.parseInt(usize, std.mem.trim(u8, line.items, " \t"), 10) catch 0;
        if (line.items.len == 0) {
            show = true;
            continue;
        }
        _ = setVar(n.name, if (num >= 1 and num <= items.items.len) items.items[num - 1] else "");
        st = execNode(n.children[0]);
        checkTraps();
        if (loopFlow() == .stop) break;
    }
    return st;
}

fn execTime(n: *Node) u8 {
    var t0: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t0);
    var ru0: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_CHILDREN, &ru0);
    var self0: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_SELF, &self0);
    const st = execNode(n.children[0]);
    var t1: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t1);
    var ru1: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_CHILDREN, &ru1);
    var self1: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_SELF, &self1);
    const real_ms: i64 = (@as(i64, @intCast(t1.sec)) - @as(i64, @intCast(t0.sec))) * 1000 + @divTrunc(@as(i64, @intCast(t1.nsec)) - @as(i64, @intCast(t0.nsec)), 1000000);
    const user_ms: i64 = (@as(i64, @intCast(ru1.ru_utime.tv_sec)) - @as(i64, @intCast(ru0.ru_utime.tv_sec)) + @as(i64, @intCast(self1.ru_utime.tv_sec)) - @as(i64, @intCast(self0.ru_utime.tv_sec))) * 1000 + @divTrunc(@as(i64, @intCast(ru1.ru_utime.tv_usec)) - @as(i64, @intCast(ru0.ru_utime.tv_usec)) + @as(i64, @intCast(self1.ru_utime.tv_usec)) - @as(i64, @intCast(self0.ru_utime.tv_usec)), 1000);
    const sys_ms: i64 = (@as(i64, @intCast(ru1.ru_stime.tv_sec)) - @as(i64, @intCast(ru0.ru_stime.tv_sec)) + @as(i64, @intCast(self1.ru_stime.tv_sec)) - @as(i64, @intCast(self0.ru_stime.tv_sec))) * 1000 + @divTrunc(@as(i64, @intCast(ru1.ru_stime.tv_usec)) - @as(i64, @intCast(ru0.ru_stime.tv_usec)) + @as(i64, @intCast(self1.ru_stime.tv_usec)) - @as(i64, @intCast(self0.ru_stime.tv_usec)), 1000);
    const rs = @max(real_ms, 0);
    const us = @max(user_ms, 0);
    const ss = @max(sys_ms, 0);
    if (zsh_mode) {
        const what = n.children[0];
        // nothing for what the shell does by itself
        if (what.kind == .pipeline or what.kind == .subshell or what.kind == .simple and !staysHere(what)) C.printTimes(nodeText(A, what), rs, us, ss);
        return st;
    }
    const format = if (n.has_in or posix) null else getVar("TIMEFORMAT");
    if (format) |fm| {
        if (fm.len > 0) printTimes(fm, rs, us, ss);
    } else if (n.has_in) {
        u.errf("real {d}.{d:0>2}\nuser {d}.{d:0>2}\nsys {d}.{d:0>2}\n", .{ @divTrunc(rs, 1000), @divTrunc(@mod(rs, 1000), 10), @divTrunc(us, 1000), @divTrunc(@mod(us, 1000), 10), @divTrunc(ss, 1000), @divTrunc(@mod(ss, 1000), 10) });
    } else {
        u.errf("\nreal\t{d}m{d}.{d:0>3}s\nuser\t{d}m{d}.{d:0>3}s\nsys\t{d}m{d}.{d:0>3}s\n", .{ @divTrunc(rs, 60000), @divTrunc(@mod(rs, 60000), 1000), @mod(rs, 1000), @divTrunc(us, 60000), @divTrunc(@mod(us, 60000), 1000), @mod(us, 1000), @divTrunc(ss, 60000), @divTrunc(@mod(ss, 60000), 1000), @mod(ss, 1000) });
    }
    return st;
}

/// $TIMEFORMAT: %[p][l]R, U and S for the times, %P for the share of the CPU.
fn printTimes(format: []const u8, real: i64, user: i64, sys: i64) void {
    var arena = takeArena();
    defer giveArena(&arena);
    var o = u.Vec(u8).init(arena.allocator());
    const f = ansiText(arena.allocator(), format);
    var i: usize = 0;
    while (i < f.len) : (i += 1) {
        if (f[i] != '%' or i + 1 >= f.len) {
            o.push(f[i]);
            continue;
        }
        i += 1;
        var digits: usize = 3;
        if (std.ascii.isDigit(f[i]) and i + 1 < f.len) {
            digits = @min(f[i] - '0', 3);
            i += 1;
        }
        const long = f[i] == 'l' and i + 1 < f.len;
        if (long) i += 1;
        const ms: i64 = switch (f[i]) {
            'R' => real,
            'U' => user,
            'S' => sys,
            'P' => {
                const share = if (real == 0) 0 else @divTrunc((user + sys) * 10000, real);
                o.pushSlice(u.allocPrint(arena.allocator(), "{d}.{d:0>2}", .{ @divTrunc(share, 100), @as(u32, @intCast(@mod(share, 100))) }) catch "");
                continue;
            },
            else => {
                if (f[i] != '%') o.push('%');
                o.push(f[i]);
                continue;
            },
        };
        var secs = @divTrunc(ms, 1000);
        if (long) {
            o.pushSlice(fmtU(arena.allocator(), @divTrunc(secs, 60)));
            o.push('m');
            secs = @mod(secs, 60);
        }
        o.pushSlice(fmtU(arena.allocator(), secs));
        if (digits > 0) {
            const part = u.allocPrint(arena.allocator(), "{d:0>3}", .{@as(u32, @intCast(@mod(ms, 1000)))}) catch "000";
            o.push('.');
            o.pushSlice(part[0..digits]);
        }
        if (long) o.push('s');
    }
    o.push('\n');
    u.err(o.items);
}

// ----- [[ ... ]] -----
const DB = struct {
    a: std.mem.Allocator,
    t: []const []const u8,
    i: usize = 0,
    bad: bool = false,
    code: u8 = 0, // an error that is no syntax error
    seen: []const u8 = "", // for set -x

    fn peek(self: *DB) ?[]const u8 {
        return if (self.i < self.t.len) self.t[self.i] else null;
    }

    fn isOp(tok: []const u8) bool {
        return std.mem.eql(u8, tok, "&&") or std.mem.eql(u8, tok, "||") or std.mem.eql(u8, tok, "(") or std.mem.eql(u8, tok, ")");
    }

    fn isBinary(tok: []const u8) bool {
        const ops = [_][]const u8{ "==", "=", "!=", "=~", "<", ">", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef" };
        for (ops) |o| if (std.mem.eql(u8, o, tok)) return true;
        return zsh_mode and tok.len > 3 and tok[0] == '-' and std.ascii.isAlphabetic(tok[1]); // of a module
    }

    fn isUnary(tok: []const u8) bool {
        if (tok.len != 2 or tok[0] != '-') return false;
        return std.mem.indexOfScalar(u8, "abcdefghkprstuwxzGLNOSnovR", tok[1]) != null;
    }

    /// zsh shows all that it looked at in one line, the others every test.
    fn trace(self: *DB, parts: []const []const u8) void {
        const t = std.mem.concat(self.a, u8, parts) catch return;
        if (!zsh_mode) return traceText(std.mem.concat(self.a, u8, &.{ "[[ ", t, " ]]" }) catch "");
        self.note(t);
    }
    fn note(self: *DB, t: []const u8) void {
        if (opt_x and zsh_mode) self.seen = std.mem.concat(self.a, u8, &.{ self.seen, " ", t }) catch "";
    }

    fn orExpr(self: *DB, live: bool) bool {
        var r = self.andExpr(live);
        while (self.peek()) |t| {
            if (!std.mem.eql(u8, t, "||")) break;
            self.i += 1;
            if (live and !r) self.note("||");
            const r2 = self.andExpr(live and !r);
            r = r or r2;
        }
        return r;
    }

    fn andExpr(self: *DB, live: bool) bool {
        var r = self.notExpr(live);
        while (self.peek()) |t| {
            if (!std.mem.eql(u8, t, "&&")) break;
            self.i += 1;
            if (live and r) self.note("&&");
            const r2 = self.notExpr(live and r);
            r = r and r2;
        }
        return r;
    }

    fn notExpr(self: *DB, live: bool) bool {
        if (self.peek()) |t| if (std.mem.eql(u8, t, "!")) {
            self.i += 1;
            if (live) self.note("!");
            return !self.notExpr(live);
        };
        return self.primary(live);
    }

    fn word(self: *DB, raw: []const u8) []const u8 {
        return expandOne(self.a, raw, false) catch {
            self.bad = true;
            return "";
        };
    }

    fn primary(self: *DB, live: bool) bool {
        const t = self.peek() orelse {
            self.bad = true;
            return false;
        };
        if (std.mem.eql(u8, t, "(")) {
            self.i += 1;
            const r = self.orExpr(live);
            if (self.peek()) |c1| if (std.mem.eql(u8, c1, ")")) {
                self.i += 1;
                return r;
            };
            self.bad = true;
            return false;
        }
        if (zsh_mode and t.len > 5) for ([_][]const u8{ "-prefix", "-suffix", "-after", "-between" }, "PSNN") |w, kind| if (std.mem.eql(u8, t, w)) {
            var args: [2][]const u8 = undefined;
            var n: usize = 0;
            self.i += 1;
            while (n < 2 and self.i < self.t.len and !isOp(self.t[self.i])) : (n += 1) {
                args[n] = self.t[self.i];
                self.i += 1;
            }
            if (!live) return false;
            if (n == 0) {
                self.bad = true;
                return false;
            }
            if (!X.active) {
                serr("condition can only be used in completion function", .{});
                self.code = 2;
                return false;
            }
            const pat = patternFrom(self.a, args[if (kind == 'N') 0 else n - 1], false) catch return false;
            if (kind == 'N') return X.compTest('N', 0, pat, 0, if (n > 1) patternFrom(self.a, args[1], false) catch null else null, false);
            return X.compTest(kind, if (n > 1) parseInt(self.word(args[0])) orelse 0 else -1, pat, 0, null, false);
        };
        if (isUnary(t) and self.i + 1 < self.t.len and !isOp(self.t[self.i + 1]) and !(self.i + 2 < self.t.len and isBinary(self.t[self.i + 1]))) {
            self.i += 1;
            const arg_raw = self.t[self.i];
            self.i += 1;
            if (!live) return false;
            const arg = self.word(arg_raw);
            if (opt_x) self.trace(&.{ t, " ", quoteAsNeeded(self.a, arg) });
            return self.unary(t[1], arg);
        }
        self.i += 1;
        if (self.peek()) |op| if (isBinary(op) and self.i + 1 < self.t.len) {
            self.i += 1;
            const rhs_raw = self.t[self.i];
            self.i += 1;
            if (!live) return false;
            return self.binary(t, op, rhs_raw);
        };
        if (!live) return false;
        return self.word(t).len > 0;
    }

    fn unary(self: *DB, op: u8, arg: []const u8) bool {
        switch (op) {
            'z' => return arg.len == 0,
            'n' => return arg.len > 0,
            'o' => {
                if (zsh_mode and Z.findOption(arg) == null) {
                    serr("no such option: {s}", .{arg});
                    self.code = 3;
                }
                return optEnabled(arg);
            },
            'v' => return isSet(self.a, arg),
            't' => return u.isTty(std.fmt.parseInt(i32, arg, 10) catch return false),
            'R' => return if (vars.get(arg)) |v| v.nameref else false,
            else => {},
        }
        var path = u.PathZ{};
        defer path.deinit();
        const z = path.set(arg);
        switch (op) {
            'r' => return u.ok(linux.access(z, 4)),
            'w' => return u.ok(linux.access(z, 2)),
            'x' => return u.ok(linux.access(z, 1)),
            else => {},
        }
        const follow = op != 'h' and op != 'L';
        const st = u.stat(arg, follow) orelse return false;
        const ty = st.mode & linux.S.IFMT;
        return switch (op) {
            'a', 'e' => true,
            'b' => ty == linux.S.IFBLK,
            'c' => ty == linux.S.IFCHR,
            'd' => ty == linux.S.IFDIR,
            'f' => ty == linux.S.IFREG,
            'g' => st.mode & 0o2000 != 0,
            'h', 'L' => ty == linux.S.IFLNK,
            'k' => st.mode & 0o1000 != 0,
            'p' => ty == linux.S.IFIFO,
            's' => st.size > 0,
            'u' => st.mode & 0o4000 != 0,
            'G' => st.gid == c.getegid(),
            'O' => st.uid == c.geteuid(),
            'S' => ty == linux.S.IFSOCK,
            'N' => st.mtime > st.atime,
            else => false,
        };
    }

    fn binary(self: *DB, lhs_raw: []const u8, op: []const u8, rhs_raw: []const u8) bool {
        const lhs = self.word(lhs_raw);
        if (opt_x) self.trace(&.{ quoteAsNeeded(self.a, lhs), " ", op, " ", self.word(rhs_raw) });
        if (std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "!=")) {
            const pat = patternFrom(self.a, rhs_raw, false) catch {
                self.bad = true;
                return false;
            };
            const m = if (zsh_mode) G.test_(self.a, pat, lhs) else fnmAlwaysExt(pat, lhs);
            return if (op[0] == '!') !m else m;
        }
        if (std.mem.eql(u8, op, "=~") or op.len > 3) {
            if (op.len > 3 and !C.condition(op)) {
                fatal(2, "unknown condition: {s}", .{op}) catch {};
                self.code = 2;
                return false;
            }
            if (zsh_mode and op[0] == '=') C.bring("zsh/regex");
            return self.regexMatch(lhs, rhs_raw, op[1] == 'p' or op[0] == '=' and zsh_mode and Z.opt(.rematchpcre));
        }
        if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, lhs, self.word(rhs_raw)) == .lt;
        if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, lhs, self.word(rhs_raw)) == .gt;
        const rhs = self.word(rhs_raw);
        if (op[1] == 'n' and op[2] == 't' or op[1] == 'o' and op[2] == 't' or op[1] == 'e' and op[2] == 'f') {
            const l = u.stat(lhs, true);
            const r = u.stat(rhs, true);
            if (std.mem.eql(u8, op, "-nt")) return l != null and (r == null and !zsh_mode or r != null) and (r == null or l.?.mtime > r.?.mtime or (l.?.mtime == r.?.mtime and l.?.mtime_nsec > r.?.mtime_nsec));
            if (std.mem.eql(u8, op, "-ot")) return r != null and (l == null and !zsh_mode or l != null) and (l == null or l.?.mtime < r.?.mtime or (l.?.mtime == r.?.mtime and l.?.mtime_nsec < r.?.mtime_nsec));
            return l != null and r != null and l.?.dev == r.?.dev and l.?.ino == r.?.ino;
        }
        if (zsh_mode) {
            const x = Z.calc(self.a, lhs) catch {
                self.bad = true;
                return false;
            };
            const y = Z.calc(self.a, rhs) catch {
                self.bad = true;
                return false;
            };
            if (x == .f or y == .f) {
                const l = x.float();
                const r = y.float();
                return switch (op[1]) {
                    'e' => l == r,
                    'n' => l != r,
                    'l' => if (op[2] == 't') l < r else l <= r,
                    else => if (op[2] == 't') l > r else l >= r,
                };
            }
        }
        const li = arithText(self.a, lhs) orelse {
            self.bad = true;
            return false;
        };
        const ri = arithText(self.a, rhs) orelse {
            self.bad = true;
            return false;
        };
        if (std.mem.eql(u8, op, "-eq")) return li == ri;
        if (std.mem.eql(u8, op, "-ne")) return li != ri;
        if (std.mem.eql(u8, op, "-lt")) return li < ri;
        if (std.mem.eql(u8, op, "-le")) return li <= ri;
        if (std.mem.eql(u8, op, "-gt")) return li > ri;
        return li >= ri;
    }

    fn regexMatch(self: *DB, text: []const u8, rhs_raw: []const u8, perl: bool) bool {
        var e = Exp.init(self.a, false);
        expandInto(&e, rhs_raw, false, false) catch {
            self.bad = true;
            return false;
        };
        e.finish();
        var pat = u.Vec(u8).init(self.a);
        for (e.fields.items) |f| for (f.buf, 0..) |ch, k| {
            if (!zsh_mode and f.q[k] and std.mem.indexOfScalar(u8, "\\.[]{}()*+?^$|", ch) != null) pat.push('\\');
            pat.push(ch);
        };
        if (perl) return @import("sh_zmods.zig").perlMatch(self.a, text, pat.items);
        var re = regex.Regex.init(pat.items, true, if (zsh_mode) !Z.opt(.casematch) else nocasematch) orelse {
            self.bad = true;
            return false;
        };
        defer re.deinit();
        const m = re.parts(self.a, text) orelse {
            setRematch(self.a, null, text);
            return false;
        };
        setRematch(self.a, m, text);
        return true;
    }
};

fn execDbracket(n: *Node, a: std.mem.Allocator) u8 {
    var db = DB{ .a = a, .t = n.words };
    const r = db.orExpr(true);
    if (db.seen.len > 0) traceText(std.mem.concat(a, u8, &.{ "[[", db.seen, " ]]" }) catch "");
    if (db.code != 0) return db.code;
    if (db.bad or db.i < db.t.len) {
        if (flow != .none) return 1;
        if (last_status == 0 or !db.bad) serr("conditional expression: syntax error", .{});
        last_status = 2;
        return 2;
    }
    return if (r) 0 else 1;
}

var nocasematch = false;

fn optEnabled(name: []const u8) bool {
    if (zsh_mode) {
        const o = Z.findOption(name) orelse return false;
        return Z.opt(o.opt) == o.value;
    }
    for (set_opts) |so| if (std.mem.eql(u8, so.name, name)) return so.on.*;
    return false;
}

fn setRematch(a: std.mem.Allocator, m: ?[]const ?regex.Span, text: []const u8) void {
    if (zsh_mode) {
        const mm = m orelse return;
        if (Z.opt(.bashrematch)) {
            var all = u.Vec([]const u8).init(a);
            for (mm) |g| all.push(if (g) |x| text[x.start..x.end] else "");
            return setArrayVar("BASH_REMATCH", all.items);
        }
        const base: i64 = @intFromBool(!Z.opt(.ksharrays));
        var list = u.Vec([]const u8).init(a);
        var from = u.Vec([]const u8).init(a);
        var to = u.Vec([]const u8).init(a);
        for (mm, 0..) |g0, ix| {
            const g = g0 orelse {
                if (ix > 0) for ([_]*u.Vec([]const u8){ &list, &from, &to }, 0..) |v, k| v.push(if (k == 0) "" else "-1");
                continue;
            };
            const b = fmtU(a, @as(i64, @intCast(charCount(text[0..g.start]))) + base);
            const e = fmtU(a, @as(i64, @intCast(charCount(text[0..g.end]))) + base - 1);
            if (ix == 0) {
                _ = setVar("MATCH", text[g.start..g.end]);
                _ = setVar("MBEGIN", b);
                _ = setVar("MEND", e);
                continue;
            }
            list.push(text[g.start..g.end]);
            from.push(b);
            to.push(e);
        }
        if (list.items.len == 0) return;
        setArrayVar("match", list.items);
        setArrayVar("mbegin", from.items);
        setArrayVar("mend", to.items);
        return;
    }
    const v = getOrCreateVar("BASH_REMATCH") orelse return;
    const ar = newArr(false);
    if (m) |mm| for (mm, 0..) |g, ix| {
        arrPut(ar, fmtU(a, ix), if (g) |gg| text[gg.start..gg.end] else "");
    };
    setArr(v, ar);
}

// ----- simple commands -----
const inproc_applets = [_][]const u8{ "echo", "printf", "test", "[", "[[", "true", "false", "kill", "pwd", "basename", "dirname" };

pub fn isDisabled(name: []const u8) bool {
    return disabled.count() > 0 and disabled.contains(name);
}
fn isInproc(name: []const u8) bool {
    if (zsh_mode and (std.mem.eql(u8, name, "echo") or std.mem.eql(u8, name, "pwd") or std.mem.eql(u8, name, "test") or std.mem.eql(u8, name, "[") or std.mem.eql(u8, name, "kill"))) return false;
    if (disabled.count() > 0 and disabled.contains(name)) return false;
    for (inproc_applets) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

const builtin_names = [_][]const u8{ ":", ".", "source", "break", "continue", "eval", "exec", "exit", "export", "readonly", "return", "set", "shift", "times", "trap", "unset", "alias", "unalias", "cd", "read", "command", "type", "hash", "wait", "umask", "getopts", "local", "ulimit", "jobs", "fg", "bg", "let", "declare", "typeset", "mapfile", "readarray", "shopt", "pushd", "popd", "dirs", "disown", "builtin", "complete", "compopt", "compgen", "bind", "history", "fc", "caller", "enable", "help", "logout", "suspend" };
pub var disabled: std.StringHashMapUnmanaged(void) = .{}; // enable -n

/// What bash knows as builtin commands ("dirname" and the like only run without a new process).
pub fn isShellBuiltin(name: []const u8) bool {
    if (std.mem.eql(u8, name, "basename") or std.mem.eql(u8, name, "dirname") or std.mem.eql(u8, name, "[[")) return false;
    return isBuiltin(name) or isInproc(name);
}
/// Their names, sorted.
pub fn builtinNames(a: std.mem.Allocator) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    o.pushSlice(&builtin_names);
    for (inproc_applets) |x| if (isShellBuiltin(x) and !isBuiltin(x)) o.push(x);
    u.sort([]const u8, o.items, {}, u.lessText);
    return o.items;
}

fn isBuiltin(name: []const u8) bool {
    if (disabled.count() > 0 and disabled.contains(name)) return false;
    if (zsh_mode) return C.isBuiltin(name) and !isInproc(name);
    return builtin_set.has(name);
}
const builtin_set = std.StaticStringMap(void).initComptime(blk: {
    var kv: [builtin_names.len]struct { []const u8 } = undefined;
    for (builtin_names, &kv) |n, *e| e.* = .{n};
    break :blk kv;
});

fn isSpecial(name: []const u8) bool {
    const sp = [_][]const u8{ ":", ".", "break", "continue", "eval", "exec", "exit", "export", "readonly", "return", "set", "shift", "times", "trap", "unset" };
    for (sp) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

pub fn findCmd(a: std.mem.Allocator, name: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        const cand = u.allocPrint(a, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }) catch return null;
        const st = u.stat(cand, true) orelse continue;
        if (st.mode & linux.S.IFMT != linux.S.IFREG) continue;
        var z = u.PathZ{};
        defer z.deinit();
        if (u.ok(linux.access(z.set(cand), 1))) return cand;
    }
    return null;
}

/// Every place of PATH that has it.
pub fn findAll(a: std.mem.Allocator, name: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    var it = std.mem.splitScalar(u8, getVar("PATH") orelse "", ':');
    while (it.next()) |dir| if (findCmd(a, name, dir)) |p| o.push(p);
    return o.items;
}

fn appletFn(name: []const u8) ?*const fn ([]const []const u8) u8 {
    return @import("main.zig").findApplet(name);
}

/// Where commands were found (`hash`); emptied when PATH changes.
const Hashed = struct { path: []const u8, hits: u32 };
pub var hashed: std.StringHashMapUnmanaged(Hashed) = .{};

pub fn remember(name: []const u8, path: []const u8, hits: u32) void {
    if (hashed.getPtr(name)) |h| {
        A.free(h.path);
        h.* = .{ .path = own(path), .hits = hits };
    } else hashed.put(A, own(name), .{ .path = own(path), .hits = hits }) catch {};
}
/// Before a command is started: look it up once and count its use.
fn countCommand(a: std.mem.Allocator, name: []const u8) void {
    if (!opt_h or std.mem.indexOfScalar(u8, name, '/') != null) return;
    if (hashed.getPtr(name)) |h| {
        if (u.stat(h.path, true) != null) {
            h.hits += 1;
            return;
        }
    }
    if (findCmd(a, name, getVar("PATH") orelse "/bin:/usr/bin")) |p| remember(name, p, 1);
}

/// The name for what does not come from a file.
fn shellName() []const u8 {
    return if (bash_mode) arg0 else "sh";
}

/// Does the file start like a program, not like a script?
fn looksBinary(path: []const u8) bool {
    var file = u.File.open(path, .{ .ACCMODE = .RDONLY }, 0) orelse return false;
    defer file.close();
    var buf: [256]u8 = undefined;
    const head = buf[0..file.read(&buf)];
    const first = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
    return std.mem.indexOfScalar(u8, first, 0) != null;
}

var exec_name: ?[]const u8 = null; // exec -a
var exec_clear = false; // exec -c
var exec_builtin = false; // started by `exec`

/// exec an external command (never returns on success); returns exit status on failure
fn execExternal(a: std.mem.Allocator, argv: []const []const u8, assigns: []const []const u8) u8 {
    var path: []const u8 = getVar("PATH") orelse "/bin:/usr/bin";
    for (assigns) |as| if (std.mem.startsWith(u8, as, "PATH=")) {
        path = as[5..];
    };
    const name = argv[0];
    const known = if (assigns.len == 0 and opt_h) hashed.get(name) else null;
    var resolved = if (known != null and u.stat(known.?.path, true) != null) known.?.path else findCmd(a, name, path);
    var use_applet = false;
    if (resolved == null) {
        if (std.mem.indexOfScalar(u8, name, '/') == null and appletFn(name) != null) {
            use_applet = true;
            resolved = std.mem.span(@as([*:0]const u8, @ptrCast(u.selfExe().ptr)));
        } else {
            if (funcs.get("command_not_found_handle")) |body| if (bash_mode) {
                var hv = u.Vec([]const u8).init(a);
                hv.push("command_not_found_handle");
                hv.pushSlice(argv);
                const st = callFunction(body, hv.items);
                return if (flow == .exit_) @intCast(flow_n & 0xff) else st;
            };
            if (zsh_mode) {
                if (funcs.get("command_not_found_handler")) |body| {
                    var hv = u.Vec([]const u8).init(a);
                    hv.push("command_not_found_handler");
                    hv.pushSlice(argv);
                    const st = callFunction(body, hv.items);
                    return if (flow == .exit_) @intCast(flow_n & 0xff) else st;
                }
                serr("command not found: {s}", .{name});
            } else if (bash_mode and exec_builtin) serr("exec: {s}: not found", .{name}) else serr("{s}: {s}", .{ name, if (bash_mode) "command not found" else "not found" });
            return 127;
        }
    }
    var argv_z = u.Vec([:0]const u8).init(a);
    for (argv) |x| argv_z.push(u.zstr(x));
    if (exec_name) |x| argv_z.items[0] = u.zstr(x);
    const envp = if (exec_clear) u.argvp(&.{}) else u.envp(assigns);
    const exe = u.zstr(resolved.?);
    const rc = linux.execve(exe.ptr, u.argvp(argv_z.items), envp);
    const en = u.errno(rc);
    if (en == .NOEXEC and bash_mode and looksBinary(resolved.?)) {
        serr("{s}: cannot execute binary file: Exec format error", .{name});
        return 126;
    }
    if (en == .NOEXEC and !use_applet) {
        // script without a shebang: run it with this shell
        var sv = u.Vec([:0]const u8).init(a);
        sv.push(if (bash_mode) "bash" else if (zsh_mode) "zsh" else "sh");
        sv.push(exe);
        for (argv[1..]) |x| sv.push(u.zstr(x));
        _ = linux.execve(u.selfExe().ptr, u.argvp(sv.items), envp);
    }
    if (zsh_mode) {
        const missing = en == .NOENT and u.stat(resolved.?, true) != null;
        if (missing) serr("{s}: bad interpreter: no such file or directory", .{name}) else serr("{s}: {s}", .{ if (u.isDir(resolved.?)) "permission denied" else lowerErr(en), name });
        return if (en == .NOENT) 127 else 126;
    }
    if (en == .NOENT) {
        const there = bash_mode and u.stat(resolved.?, true) != null;
        serr("{s}: {s}", .{ name, if (there) "cannot execute: required file not found" else if (bash_mode) "No such file or directory" else "not found" });
        return 127;
    }
    if (bash_mode and u.isDir(resolved.?)) {
        serr("{s}: Is a directory", .{name});
        return 126;
    }
    serr("{s}: {s}", .{ name, u.strerr(en) });
    return 126;
}

/// zsh: the assignments before a command, in the same line.
var trace_lead: []const u8 = "";
fn xtrace(argv: []const []const u8) void {
    if (!opt_x) return;
    var arena = takeArena();
    defer giveArena(&arena);
    var o = u.Vec(u8).init(arena.allocator());
    o.pushSlice(trace_lead);
    trace_lead = "";
    const declares = zsh_mode and for ([_][]const u8{ "typeset", "local", "declare", "integer", "float", "export", "readonly" }) |x| {
        if (std.mem.eql(u8, argv[0], x)) break true;
    } else false;
    for (argv, 0..) |x, i| {
        if (i > 0) o.push(' ');
        if (declares and i > 0) if (std.mem.indexOfScalar(u8, x, '=')) |k| if (k > 0 and for (x[0..k]) |ch| {
            if (!isNameChar(ch)) break false;
        } else true) {
            o.pushSlice(x[0 .. k + 1]);
            o.pushSlice(C.quote(arena.allocator(), x[k + 1 ..]));
            continue;
        };
        o.pushSlice(if (zsh_mode) (if (i == 0) x else C.quote(arena.allocator(), x)) else quoteAsNeeded(arena.allocator(), x));
    }
    traceText(o.items);
}
/// One line of `set -x`: $PS4, whose first character is repeated for eval and the like, and `text`.
pub fn traceText(text: []const u8) void {
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    opt_x = false;
    defer opt_x = true;
    const saved = last_status;
    const ps4 = getVar("PS4") orelse "+ ";
    const lead = if (zsh_mode) C.promptPlain(a, ps4) else quotedText(a, ps4);
    last_status = saved;
    var o = u.Vec(u8).init(a);
    if (lead.len > 0 and !zsh_mode) o.pushN(lead[0], @max(run_depth, 1) - 1);
    o.pushSlice(lead);
    o.pushSlice(text);
    o.push('\n');
    if (getVar("BASH_XTRACEFD")) |fd| if (parseInt(fd)) |n| if (bash_mode and n > 0) {
        _ = linux.write(@intCast(n), o.items.ptr, o.items.len);
        return;
    };
    u.err(o.items);
}

const LocalSave = struct { name: []const u8, old: ?Var, editor: bool = false };
var locals = u.Vec(LocalSave).init(A);

var trap_return: ?[]const u8 = null;
var trap_return_depth: u32 = 0;

pub fn isLocalHere(name: []const u8) bool {
    for (locals.items[local_base..]) |l| if (std.mem.eql(u8, l.name, name)) return true;
    return false;
}
/// A parameter of the line editor stays what it is, and has its old value again after the function.
pub fn makeEditorLocal(name: []const u8, value: []const u8) void {
    locals.push(.{ .name = own(name), .old = .{ .val = own(value) }, .editor = true });
}
/// zsh: a new parameter that goes away with the function; tied ones stay what they are.
pub fn makeLocal(name0: []const u8) void {
    const name = sameParameter(name0);
    const old = vars.get(name);
    locals.push(.{ .name = own(name), .old = copyVar(old) });
    const exported = old != null and old.?.exported and !Z.opt(.kshtypeset) and Z.tieOf(name) != null;
    const list = old != null and old.?.arr != null and Z.tieOf(name) != null;
    const e = vars.fetchRemove(name);
    if (e) |kv| {
        freeVar(kv.value);
        A.free(kv.key);
    }
    const v = getOrCreateVar(name) orelse return;
    v.val = own("");
    v.local = true;
    v.exported = exported;
    if (list) setArr(v, newArr(false));
}
var local_base: usize = 0;
var trace_here = false;
fn setTracing(on: bool) void {
    opt_x = on;
    Z.on[@intFromEnum(Z.Opt.xtrace)] = on;
}

pub fn callFunction(body0: *Node, argv: []const []const u8) u8 {
    var body = body0;
    if (body.kind == .autoload) {
        var arena = takeArena();
        defer giveArena(&arena);
        const by_path = body.name;
        body = C.load(arena.allocator(), if (std.mem.indexOfScalar(u8, by_path, '/') != null) by_path else argv[0]) orelse return 1;
    }
    const outer_options = Z.on;
    const outer_emulation = Z.emulation;
    const outer_seconds = seconds;
    seconds.local = false;
    defer if (seconds.local) {
        seconds = outer_seconds;
    } else {
        seconds.local = outer_seconds.local;
    };
    const outer_exit = trap_exit;
    const outer_base = local_base;
    local_base = locals.items.len;
    defer local_base = outer_base;
    if (zsh_mode) trap_exit = null; // functions have one of their own
    if (func_depth > 1000) {
        serr("function nesting too deep", .{});
        return 1;
    }
    const saved_args = pos_args;
    pos_args = ownArgs(argv[1..]);
    func_depth += 1;
    const line = cur_line;
    const source = cur_source;
    frames.push(.{ .name = argv[0], .source = func_source.get(argv[0]) orelse if (!zsh_mode) shellName() else if (cur_source.len > 0) cur_source else script_name, .line = if (zsh_mode) lineNow() else line, .first = if (body.kind == .list) 0 else body.line, .file_line = if (body.kind == .list) 0 else func_line.get(argv[0]) orelse body.line });
    // getopts starts again in every function of zsh
    const outer_pos = optind_pos;
    var outer_optind: i64 = 1;
    if (zsh_mode) {
        outer_optind = parseInt(getVar("OPTIND") orelse "1") orelse 1;
        if (outer_optind != 1) _ = setVar("OPTIND", "1");
        optind_pos = 0;
    }
    const completion = if (zsh_mode) X.save() else X.Saved{};
    if (frames.items.len > 1 or !cmd_mode) cur_source = if (cmd_mode and std.mem.eql(u8, frames.items[frames.items.len - 1].source, shellName())) "" else frames.items[frames.items.len - 1].source;
    if (trap_debug != null and opt_T) beforeCommand(body);
    const base = locals.items.len;
    // functions do not inherit the RETURN trap without `set -T`
    const outer_return = trap_return_depth;
    trap_return_depth = if (opt_T) func_depth else 0;
    // functions -t / -T: this one is traced (and with -T, not what it calls)
    const outer_x = opt_x;
    const mark = if (zsh_mode) C.traced.get(argv[0]) else null;
    if (mark != null) setTracing(true) else if (trace_here) setTracing(false);
    const outer_here = trace_here;
    trace_here = mark != null and mark.? == 'T';
    const depth = contexts.items.len;
    contexts.push("shfunc");
    if (body0.kind == .autoload) contexts.push("loadautofunc");
    const st = execNode(body);
    contexts.items.len = depth;
    if (mark != null or outer_here) setTracing(outer_x);
    trace_here = outer_here;
    var rs = st;
    if (flow == .return_) {
        rs = @intCast(flow_n & 0xff);
        flow = .none;
    }
    if (trap_return) |tr| if (flow != .discard) {
        if (trap_return_depth == func_depth and func_depth > 0) {
            const sv = last_status;
            _ = evalString(tr);
            last_status = sv;
        }
    };
    trap_return_depth = outer_return;
    if (zsh_mode) {
        var num: [24]u8 = undefined;
        const now = getVar("OPTIND") orelse "";
        const before = u.bufPrint(&num, "{d}", .{outer_optind}) catch "1";
        if (!std.mem.eql(u8, now, before)) _ = setVar("OPTIND", before);
        optind_pos = outer_pos;
        if (trap_exit != null) {
            const sv = last_status;
            last_status = rs;
            runExitTrap();
            last_status = sv;
        }
        trap_exit = outer_exit;
        if (Z.opt(.localoptions)) {
            const keep = .{ Z.opt(.privileged), Z.opt(.restricted) };
            Z.on = outer_options;
            Z.on[@intFromEnum(Z.Opt.privileged)] = keep[0];
            Z.on[@intFromEnum(Z.Opt.restricted)] = keep[1];
            Z.emulation = outer_emulation;
            Z.syncOptions();
        }
    }
    frames.pop();
    cur_line = line;
    cur_source = source;
    func_depth -= 1;
    if (zsh_mode) B.leaveFunction(func_depth + 1);
    // restore locals
    while (locals.items.len > base) {
        const l = locals.items[locals.items.len - 1];
        locals.pop();
        if (l.editor) {
            _ = L.set(l.name, l.old.?.val);
            freeVar(l.old.?);
            A.free(l.name);
            continue;
        }
        restoreVar(l.name, l.old);
        if (l.old) |o| if (o.exported) u.setEnv(l.name, o.val);
        A.free(l.name);
    }
    X.restore(completion);
    setArgs(saved_args);
    return rs;
}

/// Arenas for the life of one command, kept between commands so that a loop does not go to
/// malloc for every step. Nesting (functions, command lists) takes several at a time.
var spare_arenas: [8]u.Arena = undefined;
var spare_count: usize = 0;

fn takeArena() u.Arena {
    if (spare_count == 0) return u.Arena.init(A);
    spare_count -= 1;
    return spare_arenas[spare_count];
}
fn giveArena(arena: *u.Arena) void {
    if (spare_count == spare_arenas.len or !arena.reset(.{ .retain_with_limit = 16384 })) return arena.deinit();
    spare_arenas[spare_count] = arena.*;
    spare_count += 1;
}

/// The parameters that `typeset a=(...)` is about to give a list to.
var pending_lists: []const Pend = &.{};
pub fn isPending(name: []const u8) bool {
    for (pending_lists) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

/// A command from the builtin `noglob` and the like.
pub fn runNamed(a: std.mem.Allocator, argv: []const []const u8) u8 {
    if (funcs.get(argv[0])) |body| return callFunction(body, argv);
    if (isInproc(argv[0]) or isBuiltin(argv[0])) return runOwn(a, argv);
    return runExternal(a, argv);
}
fn runOwn(a: std.mem.Allocator, argv: []const []const u8) u8 {
    if (isInproc(argv[0])) return if (std.mem.eql(u8, argv[0], "kill")) appletFn("kill").?(killArgs(a, argv)[1..]) else runInproc(a, argv);
    return runBuiltin(a, argv);
}
/// Past what zsh does differently: the builtins that both shells share.
pub fn runEngine(a: std.mem.Allocator, argv: []const []const u8) u8 {
    if (isInproc(argv[0])) return runOwn(a, argv);
    in_engine = true;
    defer in_engine = false;
    return runBuiltin(a, argv);
}
var in_engine = false;

/// `command name`: no function; a program if there is one.
pub fn runExternal(a: std.mem.Allocator, argv: []const []const u8) u8 {
    const name = argv[0];
    if ((isBuiltin(name) or isInproc(name)) and findCmd(a, name, getVar("PATH") orelse "") == null or isSpecial(name)) return runOwn(a, argv);
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) return 1;
    if (pid_raw == 0) {
        jcChild(0, true);
        childInit();
        childRestoreSignals();
        linux.exit_group(execExternal(a, argv, &.{}));
    }
    const pid: i32 = @intCast(pid_raw);
    jcParent(pid, 0, true);
    return waitJob(&.{pid}, pid, null, std.mem.join(A, " ", argv) catch name, false);
}

/// alias -s: file.txt stands for `command file.txt`
fn bySuffix(a: std.mem.Allocator, argv: []const []const u8) ?u8 {
    if (C.saliases.count() == 0) return null;
    const dot = std.mem.lastIndexOfScalar(u8, argv[0], '.') orelse return null;
    if (dot == 0) return null;
    const cmd = C.saliases.get(argv[0][dot + 1 ..]) orelse return null;
    var o = u.Vec(u8).init(a);
    o.pushSlice(cmd);
    for (argv) |x| {
        o.push(' ');
        o.pushSlice(quoteSingle(a, x));
    }
    return evalString(o.items);
}

fn execSimple(n: *Node, in_place: bool) u8 {
    const ps_mark = ps_list.items.len;
    defer psCleanup(ps_mark);
    cur_line = n.line;
    beforeCommand(n);
    if (flow != .none) return last_status;
    cmdsub_status = 0;
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();

    var pend = u.Vec(Pend).init(a);
    var words_use = n.words;
    const decl = n.words.len > 1 and isDeclCmd(n.words[0]);
    if (decl) {
        var fw = u.Vec([]const u8).init(a);
        for (n.words, 0..) |w, wi| {
            if (wi > 0) if (arrayLitWord(w)) |al| {
                pend.push(al);
                fw.push(al.name);
                continue;
            };
            fw.push(w);
        }
        words_use = fw.items;
    }
    G.no_match = false;
    var dash = false;
    const no_glob = opt_f;
    if (zsh_mode) while (words_use.len > 1 and !funcs.contains(words_use[0])) {
        // words that change how the rest is run
        if (std.mem.eql(u8, words_use[0], "noglob")) opt_f = true else if (std.mem.eql(u8, words_use[0], "-")) dash = true else if (!std.mem.eql(u8, words_use[0], "nocorrect")) break;
        words_use = words_use[1..];
    };
    const expanded = expandWords(a, words_use, decl);
    opt_f = no_glob;
    var argv = expanded catch {
        if (G.no_match and flow == .exit_ and words_use.len > 0 and !staysHere(n)) {
            // a program is not run then, but the shell goes on
            flow = .none;
            last_status = 1;
            errCheck(1);
            return 1;
        }
        return if (last_status == 0) 1 else last_status;
    };
    if (zsh_mode and n.words.len == 0 and n.assigns.len == 0 and n.redirs.len > 0) {
        // < file shows it, > file takes what is typed
        const reads = n.redirs.len == 1 and n.redirs[0].op == .in;
        argv = a.dupe([]const u8, &.{if (reads and u.isTty(1)) getVar("READNULLCMD") orelse "more" else getVar("NULLCMD") orelse "cat"}) catch return 1;
    }

    // assignments
    if (argv.len == 0) {
        // one after the other: in x=1 y=$x the second sees the first
        var st: u8 = cmdsub_status;
        var shown: []const u8 = "";
        defer if (shown.len > 0) traceText(shown);
        // zsh has the redirections in place while it assigns: x= 2>/dev/null
        var early = u.Vec(Saved).init(A);
        defer if (zsh_mode) restoreFds(&early);
        if (zsh_mode and n.redirs.len > 0 and !applyRedirs(a, n.redirs, &early)) {
            errCheck(1);
            return 1;
        }
        for (n.assigns) |as| {
            const plain = isPlainAssign(as) and !zsh_mode;
            const value = if (plain) expandOne(a, as.value, true) catch return if (last_status == 0) 1 else last_status else as.value;
            if (opt_x and !zsh_mode) traceText(std.mem.concat(a, u8, &.{ as.name, if (as.append) "+=" else "=", if (plain) quoteAsNeeded(a, value) else value }) catch "");
            const okay = if (plain) setVar(as.name, value) else applyAssign(a, as);
            if (opt_x and zsh_mode) shown = std.mem.concat(a, u8, &.{ shown, as.name, if (as.append) "+=" else "=", Z.assigned, " " }) catch "";
            st = cmdsub_status;
            if (!okay) {
                st = 1;
                if (posix) giveUp(fatalCode()) else giveUpLine(1);
            }
        }
        if (n.redirs.len > 0 and !zsh_mode) {
            var saves = u.Vec(Saved).init(A);
            if (!applyRedirs(a, n.redirs, &saves)) st = 1;
            restoreFds(&saves);
        }
        errCheck(st);
        return st;
    }
    // here too, but only until the last one has its value
    var assign_strs = u.Vec([]const u8).init(a);
    {
        var before = u.Vec(struct { name: []const u8, old: ?Var }).init(a);
        defer while (before.items.len > 0) {
            const b = before.items[before.items.len - 1];
            before.pop();
            restoreVar(b.name, b.old);
        };
        for (n.assigns, 0..) |as, i| {
            if (!isPlainAssign(as)) {
                assign_strs.push("");
                continue;
            }
            const v = expandOne(a, as.value, true) catch return if (last_status == 0) 1 else last_status;
            assign_strs.push(u.allocPrint(a, "{s}={s}", .{ as.name, v }) catch return 1);
            const used = for (n.assigns[i + 1 ..]) |x| {
                if (std.mem.indexOfAny(u8, x.value, "$`") != null) break true;
            } else false;
            const old = vars.get(as.name);
            if (used and (old == null or !old.?.readonly)) {
                before.push(.{ .name = as.name, .old = copyVar(old) });
                _ = setVar(as.name, v);
            }
        }
    }
    if (opt_x) for (n.assigns, 0..) |as, i| {
        const value = if (isPlainAssign(as)) quoteAsNeeded(a, assign_strs.items[i][as.name.len + 1 ..]) else as.value;
        const text = std.mem.concat(a, u8, &.{ as.name, if (as.append) "+=" else "=", value }) catch "";
        if (zsh_mode) trace_lead = std.mem.concat(a, u8, &.{ trace_lead, text, " " }) catch "" else traceText(text);
    };

    xtrace(argv);
    const name = argv[0];
    defer if (!in_place) {
        const old = last_arg;
        last_arg = own(argv[argv.len - 1]);
        if (old.len > 0) A.free(old);
    };

    const func = funcs.get(name);
    if (zsh_mode and func == null and !isInproc(name)) {
        if (bySuffix(a, argv)) |st| return st;
        if (interactive and argv.len == 1 and Z.opt(.autocd) and !isBuiltin(name) and !in_subshell and u.isDir(name)) {
            if (std.mem.indexOfScalar(u8, name, '/') != null or findCmd(a, name, getVar("PATH") orelse "") == null) return runBuiltin(a, &.{ "cd", name });
        }
    }
    const builtin = func == null and isBuiltin(name);
    const inproc = func == null and !builtin and isInproc(name);

    if (func != null or builtin or inproc) {
        var saves = u.Vec(Saved).init(A);
        var only: usize = 0; // `builtin exec` and `command exec` are the same thing
        while (builtin and only + 1 < argv.len and (std.mem.eql(u8, argv[only], "builtin") or std.mem.eql(u8, argv[only], "command"))) only += 1;
        const permanent_exec = builtin and std.mem.eql(u8, argv[only], "exec") and argv.len == only + 1;
        if (permanent_exec) exec_redirects = true;
        if (!applyRedirs(a, n.redirs, if (permanent_exec) null else &saves)) {
            restoreFds(&saves);
            last_status = 1;
            errCheck(1);
            return 1;
        }
        // temporary assignments (persistent for special builtins)
        var olds = u.Vec(struct { name: []const u8, old: ?Var }).init(a);
        const persist = builtin and posix and isSpecial(name);
        for (n.assigns, 0..) |as, i| {
            const eq = assign_strs.items[i];
            const base = if (std.mem.indexOfScalar(u8, as.name, '[')) |b| as.name[0..b] else as.name;
            if (!persist) olds.push(.{ .name = base, .old = copyVar(vars.get(base)) });
            if (isPlainAssign(as)) _ = setVar(as.name, eq[as.name.len + 1 ..]) else _ = applyAssign(a, as);
            if (!persist) {
                if (vars.getPtr(base)) |p| {
                    p.exported = true;
                    u.setEnv(base, p.val);
                }
            }
        }
        var st: u8 = 0;
        if (func) |body| {
            st = callFunction(body, argv);
        } else if (builtin) {
            const outer_lists = pending_lists;
            pending_lists = pend.items;
            st = runBuiltin(a, argv);
            pending_lists = outer_lists;
            if (pend.items.len > 0) {
                const ps = applyPending(a, pend.items);
                if (st == 0) st = ps;
            }
        } else if (std.mem.eql(u8, name, "kill") and argv.len > 1 and !std.mem.eql(u8, argv[1], "-l")) {
            const kargs = killArgs(a, argv);
            st = appletFn("kill").?(kargs[1..]);
        } else if (std.mem.eql(u8, name, "printf") and argv.len >= 3 and std.mem.eql(u8, argv[1], "-v")) {
            st = printfToVar(a, argv);
        } else {
            st = runInproc(a, argv);
        }
        for (olds.items) |o| {
            restoreVar(o.name, o.old);
            if (o.old) |ov| if (ov.exported) u.setEnv(o.name, ov.val) else u.setVar(o.name, ov.val);
        }
        if (saves.items.len > 0) restoreFds(&saves);
        checkTraps();
        errCheck(st);
        return st;
    }

    // external command
    if (in_place) {
        if (!applyRedirs(a, n.redirs, null)) linux.exit_group(1);
        childRestoreSignals();
        const code = execExternal(a, argv, assign_strs.items);
        linux.exit_group(code);
    }
    if (bash_mode and n.assigns.len == 0) countCommand(a, name);
    // the processes of `> a > b` have to be children of the shell that waits for them
    const shared = hasShared(n.redirs);
    var kept = u.Vec(Saved).init(A);
    if (shared and !applyRedirs(a, n.redirs, &kept)) {
        restoreFds(&kept);
        return 1;
    }
    if (dash) exec_name = std.mem.concat(a, u8, &.{ "-", name }) catch null;
    defer exec_name = null;
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) {
        serr("fork failed", .{});
        return 1;
    }
    if (pid_raw == 0) {
        jcChild(0, true);
        childInit();
        if (!shared and !applyRedirs(a, n.redirs, null)) linux.exit_group(1);
        childRestoreSignals();
        const code = execExternal(a, argv, assign_strs.items);
        linux.exit_group(code);
    }
    jcParent(@intCast(pid_raw), 0, true);
    const one = [1]i32{@intCast(pid_raw)};
    const st = waitJob(&one, @intCast(pid_raw), n, "", false);
    if (shared) restoreFds(&kept);
    checkTraps();
    errCheck(st);
    return st;
}

/// The applets that work as builtins.
fn runInproc(a: std.mem.Allocator, argv: []const []const u8) u8 {
    const name = argv[0];
    if (name.len == 4 and sh_xpg_echo and std.mem.eql(u8, name, "echo")) {
        var v = u.Vec([]const u8).init(a);
        v.push("-e");
        v.pushSlice(argv[1..]);
        return appletFn(name).?(v.items);
    }
    if (std.mem.eql(u8, name, "pwd")) physical: {
        // the way that the shell came here, if it still leads here
        for (argv[1..]) |x| if (!std.mem.eql(u8, x, "-L")) break :physical;
        const w = getVar("PWD") orelse break :physical;
        const x = u.stat(w, true) orelse break :physical;
        const y = u.stat(".", true) orelse break :physical;
        if (w.len == 0 or w[0] != '/' or x.ino != y.ino or x.dev != y.dev) break :physical;
        u.outf("{s}\n", .{w});
        return 0;
    }
    if (argv.len == 2 and std.mem.eql(u8, name, "kill") and (std.mem.eql(u8, argv[1], "-l") or std.mem.eql(u8, argv[1], "-L"))) return if (zsh_mode) C.listSignals() else listSignals();
    if (bash_mode and std.mem.eql(u8, name, "kill")) {
        if (argv.len < 2) return builtinErr("kill", "usage: kill [-s sigspec | -n signum | -sigspec] pid | jobspec ... or kill -l [sigspec]", .{}, 2);
        if (argv.len > 3 and std.mem.eql(u8, argv[1], "-l")) {
            var st: u8 = 0;
            for (argv[2..]) |x| st |= runInproc(a, &.{ "kill", "-l", x });
            return st;
        }
        if (argv.len == 3 and std.mem.eql(u8, argv[1], "-l") and !std.ascii.isDigit(if (argv[2].len > 0) argv[2][0] else '0')) {
            const sig = sigByName(argv[2]) orelse return builtinErr("kill", "{s}: invalid signal specification", .{argv[2]}, 1);
            u.outf("{d}\n", .{sig});
            return 0;
        }
    }
    return appletFn(name).?(argv[1..]);
}

/// The table of `trap -l` and `kill -l`.
fn listSignals() u8 {
    var o = u.Vec(u8).init(A);
    defer o.deinit();
    var n: usize = 1;
    var col: usize = 0;
    while (n <= 64) : (n += 1) {
        if (n == 32 or n == 33) continue;
        var buf: [32]u8 = undefined;
        const text = if (n < 32) u.bufPrint(&buf, "{d: >2}) SIG{s}", .{ n, u.signals[n] }) else if (n == 34) u.bufPrint(&buf, "34) SIGRTMIN", .{}) else if (n == 64) u.bufPrint(&buf, "64) SIGRTMAX", .{}) else if (n < 50) u.bufPrint(&buf, "{d}) SIGRTMIN+{d}", .{ n, n - 34 }) else u.bufPrint(&buf, "{d}) SIGRTMAX-{d}", .{ n, 64 - n });
        o.pushSlice(text catch "");
        col += 1;
        o.push(if (col % 5 == 0 or n == 64) '\n' else '\t');
    }
    u.out(o.items);
    return 0;
}

pub fn printfToVar(a: std.mem.Allocator, argv: []const []const u8) u8 {
    const target = argv[2];
    const cap = Capture.start() orelse return 1;
    const st = appletFn("printf").?(argv[3..]);
    const text = cap.end(a);
    if (splitSubscript(target)) |ss| {
        if (!setElem(a, ss.name, ss.sub, text, false)) return 1;
    } else if (!validName(target)) {
        serr("printf: `{s}': not a valid identifier", .{target});
        return 2;
    } else if (!setVar(target, text)) return 1;
    return st;
}

fn childRestoreSignals() void {
    // caught signals go back to default in exec'd programs; ignored stay ignored
    var sig: usize = 1;
    while (sig < 64) : (sig += 1) {
        if (sig == 9 or sig == 19) continue;
        if (trap_cmd[sig] != null) setSignal(sig, .dfl);
    }
    if (interactive) {
        setSignal(2, .dfl);
        setSignal(3, .dfl);
        setSignal(15, .dfl);
        setSignal(20, .dfl);
        setSignal(21, .dfl);
        setSignal(22, .dfl);
    }
}

// ===================== builtins =====================
pub fn parseInt(s: []const u8) ?i64 {
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// Characters that only $'...' can show.
fn hasControl(s: []const u8) bool {
    for (s) |ch| if (ch < 32 or ch == 127) return true;
    return false;
}
fn quoteAnsi(a: std.mem.Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    o.pushSlice("$'");
    for (s) |ch| switch (ch) {
        7 => o.pushSlice("\\a"),
        8 => o.pushSlice("\\b"),
        9 => o.pushSlice("\\t"),
        10 => o.pushSlice("\\n"),
        11 => o.pushSlice("\\v"),
        12 => o.pushSlice("\\f"),
        13 => o.pushSlice("\\r"),
        27 => o.pushSlice("\\E"),
        '\\', '\'' => o.pushSlice(&.{ '\\', ch }),
        0...6, 14...26, 28...31, 127 => o.pushSlice(u.allocPrint(a, "\\{o:0>3}", .{ch}) catch ""),
        else => o.push(ch),
    };
    o.push('\'');
    return o.items;
}
pub fn quoteAlways(a: std.mem.Allocator, s: []const u8) []const u8 {
    return if (hasControl(s)) quoteAnsi(a, s) else quoteSingle(a, s);
}
/// Quoted only if the shell would read it differently otherwise.
pub fn quoteAsNeeded(a: std.mem.Allocator, s: []const u8) []const u8 {
    if (s.len == 0) return "''";
    if (hasControl(s)) return quoteAnsi(a, s);
    for (s, 0..) |ch, i| if (std.mem.indexOfScalar(u8, " '\"\\|&;()<>!{}*[]?^$`", ch) != null or i == 0 and (ch == '#' or ch == '~')) return quoteSingle(a, s);
    return s;
}

pub fn quoteSingle(a: std.mem.Allocator, s: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    o.push('\'');
    for (s) |ch| {
        if (ch == '\'') {
            o.pushSlice("'\\''");
        } else o.push(ch);
    }
    o.push('\'');
    return o.items;
}

pub fn builtinErr(comptime name: []const u8, comptime fmt: []const u8, args: anytype, status: u8) u8 {
    if (zsh_mode) warnFrom(name, fmt, args) else serr(name ++ ": " ++ fmt, args);
    return status;
}

pub fn sigByName(s: []const u8) ?usize {
    if (std.mem.eql(u8, s, "EXIT") or std.mem.eql(u8, s, "0")) return 0;
    if (std.mem.eql(u8, s, "ERR")) return 65;
    if (std.mem.eql(u8, s, "RETURN")) return 66;
    if (std.mem.eql(u8, s, "DEBUG")) return 67;
    return if (@import("kill.zig").sigNumLoose(s)) |n| n else null;
}

fn runBuiltin(a: std.mem.Allocator, argv: []const []const u8) u8 {
    const name = argv[0];
    const args = argv[1..];
    const eq = std.mem.eql;
    if (zsh_mode and !in_engine) {
        if (C.run(a, argv)) |st| return st;
    }
    in_engine = false;
    if (eq(u8, name, ":")) return 0;
    if (zsh_mode and args.len > 0 and (eq(u8, name, "exit") or eq(u8, name, "return") or eq(u8, name, "break") or eq(u8, name, "continue"))) if (parseInt(args[0]) == null or eq(u8, name, "return")) {
        // they take expressions
        const v = (Z.calc(a, args[0]) catch return 1).int();
        if (parseInt(args[0]) == null) return runEngine(a, &.{ name, fmtU(a, v) });
    };
    if (eq(u8, name, "exit")) {
        var code: u8 = last_status;
        if (args.len > 0) {
            const v = parseInt(args[0]) orelse {
                serr("exit: {s}{s}", .{ if (bash_mode) "" else "Illegal number: ", args[0] });
                if (!posix) serr("exit: numeric argument required", .{});
                flow = .exit_;
                flow_n = 2;
                return 2;
            };
            code = @intCast(v & 0xff);
        }
        flow = .exit_;
        flow_n = code;
        return code;
    }
    if (eq(u8, name, "return")) {
        var code: u8 = last_status;
        if (args.len > 0) code = @intCast((parseInt(args[0]) orelse blk: {
            serr("return: {s}: numeric argument required", .{args[0]});
            break :blk 2;
        }) & 0xff);
        if (bash_mode and func_depth == 0 and source_depth == 0) {
            serr("return: can only `return' from a function or sourced script", .{});
            return 2;
        }
        flow = .return_;
        flow_n = code;
        return code;
    }
    if (eq(u8, name, "break") or eq(u8, name, "continue")) {
        var n: u32 = 1;
        if (args.len > 0) {
            const v = parseInt(args[0]) orelse return builtinErr("break", "Illegal number: {s}", .{args[0]}, 2);
            if (v < 1) return builtinErr("break", "Illegal number: {s}", .{args[0]}, 1);
            n = @intCast(v);
        }
        if (loop_depth == 0) return 0;
        flow = if (name[0] == 'b') .break_ else .continue_;
        flow_n = @min(n, loop_depth);
        return 0;
    }
    if (eq(u8, name, "eval")) {
        if (args.len == 0) return 0;
        var o = u.Vec(u8).init(a);
        for (args, 0..) |x, i| {
            if (i > 0) o.push(' ');
            o.pushSlice(x);
        }
        if (zsh_mode) {
            const depth = contexts.items.len;
            contexts.push("eval");
            defer contexts.items.len = @min(depth, contexts.items.len);
            return evalText(o.items);
        }
        return evalString(o.items);
    }
    if (eq(u8, name, ".") or eq(u8, name, "source")) {
        if (args.len == 0) return if (zsh_mode) builtinErr(".", "not enough arguments", .{}, 1) else builtinErr(".", "filename argument required", .{}, 2);
        var path: []const u8 = args[0];
        if (zsh_mode and eq(u8, name, "source") and std.mem.indexOfScalar(u8, path, '/') == null and u.stat(path, true) != null) path = std.mem.concat(a, u8, &.{ "./", path }) catch path;
        if (std.mem.indexOfScalar(u8, path, '/') == null) {
            if (findCmdAny(a, path, getVar("PATH") orelse "/bin:/usr/bin")) |p| path = p else if (zsh_mode) {
                warnFrom(name, "no such file or directory: {s}", .{path});
                return 127;
            }
        }
        const text = readWhole(path) orelse {
            if (!zsh_mode) return builtinErr(".", "{s}: No such file or directory", .{path}, 1);
            warnFrom(name, "no such file or directory: {s}", .{path});
            return 127;
        };
        const saved = pos_args;
        if (args.len > 1) {
            pos_args = ownArgs(args[1..]);
        }
        const line = cur_line;
        const st = sourceText(text, own(path));
        cur_line = line;
        if (args.len > 1) setArgs(saved);
        var rs = st;
        if (flow == .return_) {
            rs = @intCast(flow_n & 0xff);
            flow = .none;
        }
        return rs;
    }
    if (eq(u8, name, "exec")) {
        var i: usize = 0;
        var login = false;
        exec_name = null;
        exec_clear = false;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
            if (eq(u8, args[i], "--")) {
                i += 1;
                break;
            }
            for (args[i][1..], 1..) |ch, k| switch (ch) {
                'c' => exec_clear = true,
                'l' => login = true,
                'a' => {
                    if (k + 1 < args[i].len) exec_name = args[i][k + 1 ..] else {
                        i += 1;
                        if (i >= args.len) return builtinErr("exec", "-a: option requires an argument", .{}, 2);
                        exec_name = args[i];
                    }
                    break;
                },
                else => return builtinErr("exec", "-{c}: invalid option", .{ch}, 2),
            };
        }
        if (i >= args.len) return 0;
        exec_builtin = true;
        defer exec_builtin = false;
        if (login) exec_name = std.mem.concat(a, u8, &.{ "-", exec_name orelse args[i] }) catch null;
        childRestoreSignals();
        if (jc) tcRestore();
        const code = execExternal(a, args[i..], &.{});
        exec_name = null;
        exec_clear = false;
        if (bash_mode and shoptGet("execfail")) return code;
        if (!interactive) {
            flow = .exit_;
            flow_n = code;
        }
        return code;
    }
    if (eq(u8, name, "export") or eq(u8, name, "readonly")) return builtinExport(a, name[0] == 'r', args);
    if (eq(u8, name, "set")) return builtinSet(a, args);
    if (eq(u8, name, "shift")) {
        var n: usize = 1;
        if (args.len > 0) n = @intCast(@max(parseInt(args[0]) orelse return builtinErr("shift", "Illegal number: {s}", .{args[0]}, 2), 0));
        if (n > pos_args.items.len) return builtinErr("shift", "can't shift that many", .{}, 1);
        for (pos_args.items[0..n]) |x| A.free(x);
        u.move([]const u8, pos_args.items, pos_args.items[n..]);
        pos_args.items.len -= n;
        return 0;
    }
    if (eq(u8, name, "times")) {
        var t: c.struct_tms = undefined;
        _ = c.times(&t);
        const hz: i64 = @intCast(c.sysconf(c._SC_CLK_TCK));
        for ([_]i64{ t.tms_utime, t.tms_stime, t.tms_cutime, t.tms_cstime }, 0..) |v, k| {
            const ms = @divTrunc(v * 1000, hz);
            u.outf("{d}m{d}.{d:0>3}s{s}", .{ @divTrunc(ms, 60000), @divTrunc(@mod(ms, 60000), 1000), @as(u32, @intCast(@mod(ms, 1000))), if (k % 2 == 0) " " else "\n" });
        }
        return 0;
    }
    if (eq(u8, name, "trap")) return builtinTrap(a, args);
    if (eq(u8, name, "unset")) {
        var funcs_mode = false;
        var vars_mode = false;
        var ref_mode = false;
        var st: u8 = 0;
        for (args) |x| {
            if (eq(u8, x, "-f")) {
                funcs_mode = true;
                continue;
            }
            if (eq(u8, x, "-v")) {
                funcs_mode = false;
                vars_mode = true;
                continue;
            }
            if (eq(u8, x, "-n")) {
                ref_mode = true;
                continue;
            }
            if (eq(u8, x, "--")) continue;
            if (funcs_mode) {
                _ = funcs.remove(x);
                _ = func_exported.remove(x);
                u.unsetVar(std.mem.concat(a, u8, &.{ "BASH_FUNC_", x, "%%" }) catch continue);
            } else if (splitSubscript(x)) |ss| {
                if (vars.getPtr(ss.name)) |vp| {
                    if (ss.sub.len == 1 and (ss.sub[0] == '@' or ss.sub[0] == '*')) {
                        _ = unsetVar(ss.name);
                    } else if (vp.arr) |ar| {
                        if (subKey(a, ar, ss.sub)) |kk| arrDel(ar, kk);
                        arrSync(vp);
                    } else if ((arithText(a, ss.sub) orelse 1) == 0) _ = unsetVar(ss.name);
                }
            } else if (!vars_mode and !ref_mode and !vars.contains(x) and funcs.contains(x)) {
                _ = funcs.remove(x);
            } else if (!unsetVar(if (ref_mode) x else resolveRef(x))) st = 1;
        }
        return st;
    }
    if (eq(u8, name, "alias")) {
        if (args.len == 0) {
            var it = aliases.iterator();
            var names = u.Vec([]const u8).init(a);
            while (it.next()) |en| names.push(en.key_ptr.*);
            u.sort([]const u8, names.items, {}, u.lessText);
            for (names.items) |k| u.outf("alias {s}={s}\n", .{ k, quoteSingle(a, aliases.get(k).?) });
            return 0;
        }
        var st: u8 = 0;
        for (args) |x| {
            if (std.mem.indexOfScalar(u8, x, '=')) |e| {
                aliases.put(A, A.dupe(u8, x[0..e]) catch continue, A.dupe(u8, x[e + 1 ..]) catch continue) catch {};
            } else if (aliases.get(x)) |v| {
                u.outf("alias {s}={s}\n", .{ x, quoteSingle(a, v) });
            } else {
                serr("alias: {s}: not found", .{x});
                st = 1;
            }
        }
        return st;
    }
    if (eq(u8, name, "unalias")) {
        var st: u8 = 0;
        for (args) |x| {
            if (eq(u8, x, "-a")) {
                aliases = .{};
                continue;
            }
            if (!aliases.remove(x)) {
                serr("unalias: {s}: not found", .{x});
                st = 1;
            }
        }
        return st;
    }
    if (eq(u8, name, "cd")) return builtinCd(a, args);
    if (eq(u8, name, "read")) return builtinRead(a, args);
    if (eq(u8, name, "command")) return builtinCommand(a, args);
    if (eq(u8, name, "type")) return builtinType(a, args);
    if (eq(u8, name, "hash")) return builtinHash(a, args);
    if (eq(u8, name, "wait")) return builtinWait(args);
    if (eq(u8, name, "umask")) return builtinUmask(args);
    if (eq(u8, name, "getopts")) return builtinGetopts(a, args);
    if (eq(u8, name, "local")) return builtinDeclare(a, args, true);
    if (eq(u8, name, "declare") or eq(u8, name, "typeset")) return builtinDeclare(a, args, false);
    if (eq(u8, name, "mapfile") or eq(u8, name, "readarray")) return builtinMapfile(a, args);
    if (eq(u8, name, "shopt")) return builtinShopt(a, args);
    if (eq(u8, name, "pushd")) return builtinPushd(a, args);
    if (eq(u8, name, "popd")) return builtinPopd(a, args);
    if (eq(u8, name, "dirs")) return builtinDirs(a, args);
    if (eq(u8, name, "disown")) return builtinDisown(a, args);
    if (eq(u8, name, "bind")) return 0;
    if (eq(u8, name, "compopt")) return B.builtinCompopt(args);
    if (eq(u8, name, "complete") or eq(u8, name, "compgen")) return B.builtinComplete(a, args, name[4] == 'g');
    if (eq(u8, name, "history")) return B.builtinHistory(a, args);
    if (eq(u8, name, "fc")) return if (zsh_mode) B.zshFc(a, "fc", args) else B.builtinFc(a, args);
    if (eq(u8, name, "help")) return B.builtinHelp(a, args);
    if (eq(u8, name, "caller")) return builtinCaller(args);
    if (eq(u8, name, "enable")) return builtinEnable(a, args);
    if (eq(u8, name, "logout")) {
        if (!login_shell) return builtinErr("logout", "not login shell: use `exit'", .{}, 1);
        flow = .exit_;
        flow_n = last_status;
        return last_status;
    }
    if (eq(u8, name, "suspend")) {
        if (!jc) return builtinErr("suspend", "cannot suspend: no job control", .{}, 1);
        setSignal(20, .dfl);
        _ = linux.kill(0, linux.SIG.STOP);
        setSignal(20, .ign);
        tcSetPgrp(shell_pgid);
        return 0;
    }
    if (eq(u8, name, "builtin")) {
        if (args.len == 0) return 0;
        if (isBuiltin(args[0])) return runBuiltin(a, args);
        if (isInproc(args[0])) return runInproc(a, args);
        if (zsh_mode) {
            serr("no such builtin: {s}", .{args[0]});
            return 1;
        }
        return builtinErr("builtin", "{s}: not a shell builtin", .{args[0]}, 1);
    }
    if (eq(u8, name, "ulimit")) return builtinUlimit(args);
    if (eq(u8, name, "jobs")) return builtinJobs(a, args);
    if (eq(u8, name, "fg")) return builtinFg(a, args, false);
    if (eq(u8, name, "bg")) return builtinFg(a, args, true);
    if (eq(u8, name, "let")) {
        var v: i64 = 0;
        for (args) |x| v = evalArith(a, x) catch {
            arith_reported = false;
            return 1;
        };
        return if (v == 0) 1 else 0;
    }
    return 127;
}

pub fn readWhole(path: []const u8) ?[]const u8 {
    var f = u.File.open(path, .{ .ACCMODE = .RDONLY }, 0) orelse return null;
    defer f.close();
    var all = u.Vec(u8).init(A);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = f.read(&buf);
        if (n == 0) break;
        all.pushSlice(buf[0..n]);
    }
    return all.items;
}

/// The commands of a file, run in this shell.
fn sourceText(text: []const u8, path: []const u8) u8 {
    const source = cur_source;
    const line = cur_line;
    const debug = trap_debug;
    if (!opt_T) trap_debug = null;
    frames.push(.{ .name = "source", .source = path, .line = if (zsh_mode) lineNow() else line });
    cur_source = path;
    source_depth += 1;
    const depth = contexts.items.len;
    contexts.push("file");
    P.err_msg = "";
    var st = contained(runText(text, null, 1), 126);
    if (zsh_mode and st == 1 and P.err_msg.len > 0 and flow == .none) st = 126;
    contexts.items.len = depth;
    source_depth -= 1;
    frames.pop();
    cur_source = source;
    if (!opt_T and trap_debug == null) trap_debug = debug;
    return st;
}
pub var source_depth: u32 = 0;

fn builtinCaller(args: []const []const u8) u8 {
    const n = if (args.len > 0) parseInt(args[0]) orelse return builtinErr("caller", "{s}: invalid number", .{args[0]}, 2) else 0;
    const count: i64 = @intCast(frames.items.len);
    if (func_depth == 0 and source_depth == 0 or n < 0 or n >= count) return 1;
    const at: usize = @intCast(count - 1 - n);
    const fr = frames.items[at];
    const outer = if (at > 0) frames.items[at - 1] else null;
    if (args.len == 0) {
        u.outf("{d} {s}\n", .{ fr.line, if (outer) |o| o.source else "NULL" });
        return 0;
    }
    const o = outer orelse return 1;
    u.outf("{d} {s} {s}\n", .{ fr.line, o.name, o.source });
    return 0;
}

fn builtinEnable(a: std.mem.Allocator, args: []const []const u8) u8 {
    var off = false;
    var all = false;
    var special = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        'n' => off = true,
        'a' => all = true,
        'p' => {},
        's' => special = true,
        else => return builtinErr("enable", "-{c}: invalid option", .{ch}, 2),
    };
    if (i >= args.len) {
        for (builtinNames(a)) |nm| {
            const dead = disabled.contains(nm);
            if (special and !isSpecial(nm) or !all and dead != off) continue;
            u.outf("enable {s}{s}\n", .{ if (dead) "-n " else "", nm });
        }
        var it = disabled.keyIterator();
        while (it.next()) |k| if ((off or all) and !special and !isListed(k.*)) u.outf("enable -n {s}\n", .{k.*});
        return 0;
    }
    var st: u8 = 0;
    for (args[i..]) |nm| {
        if (!isListed(nm) and !disabled.contains(nm)) {
            _ = builtinErr("enable", "{s}: not a shell builtin", .{nm}, 1);
            st = 1;
        } else if (off) {
            disabled.put(A, own(nm), {}) catch {};
        } else _ = disabled.remove(nm);
    }
    return st;
}
fn isListed(name: []const u8) bool {
    return !disabled.contains(name) and isShellBuiltin(name);
}

fn builtinHash(a: std.mem.Allocator, args: []const []const u8) u8 {
    var mode: u8 = 0;
    var list = false;
    var path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        'r' => hashed.clearRetainingCapacity(),
        'd', 't' => mode = ch,
        'l' => list = true,
        'p' => {
            i += 1;
            if (i >= args.len) return builtinErr("hash", "-p: option requires an argument", .{}, 2);
            path = args[i];
            break;
        },
        else => return builtinErr("hash", "-{c}: invalid option", .{ch}, 2),
    };
    const names = args[i..];
    if (names.len == 0) {
        if (args.len > 0 and !list) return 0;
        if (hashed.count() == 0) {
            if (bash_mode) u.out("hash: hash table empty\n");
            return 0;
        }
        if (!list) u.out("hits\tcommand\n");
        var it = hashed.iterator();
        while (it.next()) |en| if (list) u.outf("builtin hash -p {s} {s}\n", .{ en.value_ptr.path, en.key_ptr.* }) else u.outf("{d: >4}\t{s}\n", .{ en.value_ptr.hits, en.value_ptr.path });
        return 0;
    }
    var st: u8 = 0;
    for (names) |nm| {
        if (path) |p| {
            remember(nm, p, 0);
            continue;
        }
        if (mode == 0) {
            if (std.mem.indexOfScalar(u8, nm, '/') != null or isListed(nm) or funcs.contains(nm)) continue;
            if (findCmd(a, nm, getVar("PATH") orelse "/bin:/usr/bin")) |p| {
                remember(nm, p, 0);
                continue;
            }
            if (appletFn(nm) != null) continue;
        } else if (hashed.get(nm)) |h| {
            if (mode == 'd') _ = hashed.remove(nm) else if (names.len > 1) u.outf("{s}\t{s}\n", .{ nm, h.path }) else u.outf("{s}\n", .{h.path});
            continue;
        }
        _ = builtinErr("hash", "{s}: not found", .{nm}, 1);
        st = 1;
    }
    return st;
}

fn findCmdAny(a: std.mem.Allocator, name: []const u8, path: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        const cand = u.allocPrint(a, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }) catch return null;
        const st = u.stat(cand, true) orelse continue;
        if (st.mode & linux.S.IFMT == linux.S.IFREG) return cand;
    }
    return null;
}

fn builtinExport(a: std.mem.Allocator, readonly: bool, args: []const []const u8) u8 {
    var print = false;
    var any = false;
    var st: u8 = 0;
    var off = false;
    var functions = false;
    var options = true;
    for (args) |x| {
        if (options and std.mem.eql(u8, x, "--")) {
            options = false;
            continue;
        }
        if (options and x.len > 1 and x[0] == '-') {
            for (x[1..]) |ch| switch (ch) {
                'p' => print = true,
                'n' => off = !readonly,
                'f' => functions = true,
                'a', 'A' => if (!readonly) return builtinErr("export", "-{c}: invalid option", .{ch}, 2),
                else => {
                    serr("{s}: -{c}: invalid option", .{ if (readonly) "readonly" else "export", ch });
                    return 2;
                },
            };
            continue;
        }
        any = true;
        if (functions) {
            if (readonly) continue;
            if (!exportFunction(a, x, !off)) {
                serr("export: {s}: not a function", .{x});
                st = 1;
            }
            continue;
        }
        if (off) {
            if (vars.getPtr(x[0 .. std.mem.indexOfScalar(u8, x, '=') orelse x.len])) |p| {
                p.exported = false;
                u.unsetVar(x);
            }
            continue;
        }
        const e = std.mem.indexOfScalar(u8, x, '=');
        const nm = if (e) |i| x[0..i] else x;
        if (!validName(nm)) {
            serr("{s}: `{s}': not a valid identifier", .{ if (readonly) "readonly" else "export", x });
            st = 1;
            continue;
        }
        if (readonly) {
            if (e) |i| if (!setVar(nm, x[i + 1 ..])) {
                st = 1;
                continue;
            };
            if (vars.getPtr(nm)) |p| p.readonly = true else {
                vars.put(A, A.dupe(u8, nm) catch continue, .{ .val = "", .readonly = true }) catch {};
            }
        } else {
            if (!markExport(nm, if (e) |i| x[i + 1 ..] else null)) st = 1;
        }
    }
    if (!any or print) {
        var names = u.Vec([]const u8).init(a);
        var it = vars.iterator();
        while (it.next()) |en| {
            if (readonly and en.value_ptr.readonly or !readonly and en.value_ptr.exported) names.push(en.key_ptr.*);
        }
        u.sort([]const u8, names.items, {}, u.lessText);
        if (!posix) {
            for (names.items) |k| declPrintVar(a, k, vars.get(k).?);
        } else for (names.items) |k| u.outf("{s} {s}={s}\n", .{ if (readonly) "readonly" else "export", k, quoteSingle(a, vars.get(k).?.val) });
    }
    return st;
}

fn exportFunction(a: std.mem.Allocator, name: []const u8, on: bool) bool {
    const body = funcs.get(name) orelse return false;
    const key = std.mem.concat(a, u8, &.{ "BASH_FUNC_", name, "%%" }) catch return false;
    if (!on) {
        _ = func_exported.remove(name);
        u.unsetVar(key);
        return true;
    }
    func_exported.put(A, funcs.getKey(name).?, {}) catch return false;
    var o = u.Vec(u8).init(a);
    Print.function(&o, "", body);
    u.setEnv(key, std.mem.trimEnd(u8, o.items, "\n"));
    return true;
}

fn setOpt(ch: u8, on: bool) bool {
    for (set_opts) |so| if (so.ch == ch and ch != 0) {
        so.on.* = on;
        return true;
    };
    return false;
}

pub fn setNamedOpt(name: []const u8, on: bool) bool {
    for (set_opts) |so| if (std.mem.eql(u8, so.name, name)) {
        so.on.* = on;
        if (so.on == &posix) posix = on or !bash_mode; // `sh` stays what it is
        return true;
    };
    return false;
}

fn listSetOpts(commands: bool) void {
    for (set_opts) |so| {
        if (commands) u.outf("set {s}o {s}\n", .{ if (so.on.*) "-" else "+", so.name }) else u.outf("{s: <15}\t{s}\n", .{ so.name, if (so.on.*) "on" else "off" });
    }
}

fn builtinSet(a: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len == 0) {
        var names = u.Vec([]const u8).init(a);
        var it = vars.iterator();
        while (it.next()) |en| names.push(en.key_ptr.*);
        u.sort([]const u8, names.items, {}, u.lessText);
        for (names.items) |k| {
            const v = vars.get(k).?;
            const text = if (v.arr != null) std.mem.trimStart(u8, declText(a, k, v)[8..], "-aAilurx ") else u.allocPrint(a, "{s}={s}", .{ k, if (v.val.len == 0) "" else quoteAsNeeded(a, v.val) }) catch continue;
            u.outf("{s}\n", .{if (v.arr != null) text[(std.mem.indexOf(u8, text, k) orelse 0)..] else text});
        }
        if (!posix) printFunctions(a);
        return 0;
    }
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, x, "-")) {
            // the rest are parameters, and -x and -v are switched off
            opt_x = false;
            opt_v = false;
            i += 1;
            if (i >= args.len) return 0;
            break;
        }
        if (x.len < 2 or (x[0] != '-' and x[0] != '+')) break;
        const on = x[0] == '-';
        for (x[1..]) |ch| {
            if (ch == 'o') {
                if (i + 1 >= args.len) {
                    listSetOpts(!on);
                    return 0;
                }
                i += 1;
                if (!setNamedOpt(args[i], on)) return builtinErr("set", "{s}: invalid option name", .{args[i]}, 2);
            } else if (!setOpt(ch, on)) return builtinErr("set", "{c}{c}: invalid option", .{ x[0], ch }, 2);
        }
    }
    if (i <= args.len and (i > 0 and std.mem.eql(u8, args[i - 1], "--") or i < args.len)) {
        setArgs(ownArgs(args[i..]));
    }
    return 0;
}

/// The name in what `trap` prints.
fn trapName(a: std.mem.Allocator, sig: usize) []const u8 {
    if (sig == 0) return "EXIT";
    if (sig == 65 and zsh_mode) return "ZERR";
    if (sig >= 65) return ([_][]const u8{ "ERR", "RETURN", "DEBUG" })[sig - 65];
    const nm = if (sig < u.signals.len) u.signals[sig] else fmtU(a, sig);
    return if (posix or zsh_mode) nm else std.mem.concat(a, u8, &.{ "SIG", nm }) catch nm;
}

pub fn builtinTrap(a: std.mem.Allocator, args0: []const []const u8) u8 {
    var args = args0;
    if (args.len > 0 and std.mem.eql(u8, args[0], "-l") and !zsh_mode) return listSignals();
    if (args.len > 1 and std.mem.eql(u8, args[0], "--")) args = args[1..];
    if (args.len >= 1 and std.mem.eql(u8, args[0], "-p") and args.len > 1) {
        for (args[1..]) |nm| {
            const sg = sigByName(nm) orelse continue;
            const cmd2: ?[]const u8 = if (sg == 0) trap_exit else if (sg == 65) trap_err else if (sg == 66) trap_return else if (sg == 67) trap_debug else if (sg < 65) trap_cmd[sg] else null;
            const empty: ?[]const u8 = if (sg > 0 and sg < 65 and trap_ign[sg]) "" else null;
            if (cmd2 orelse empty) |cc| u.outf("trap -- {s} {s}\n", .{ quoteSingle(a, cc), if (posix) nm else trapName(a, sg) });
        }
        return 0;
    }
    if (args.len == 0 or (args.len == 1 and std.mem.eql(u8, args[0], "-p"))) {
        var sig: usize = 0;
        const use_parent = in_subshell and !trap_touched;
        while (sig <= 65) : (sig += 1) {
            const cmd: ?[]const u8 = if (sig == 0) (if (use_parent) parent_exit else trap_exit) else if (sig == 65) (if (use_parent) parent_err else trap_err) else (if (use_parent) parent_trap_cmd[sig] else trap_cmd[sig]);
            const ign = sig > 0 and sig < 65 and (if (use_parent) parent_trap_ign[sig] else trap_ign[sig]);
            if (cmd == null and !ign) continue;
            if (zsh_mode and C.trapIsFunction(a, cmd orelse "")) continue;
            u.outf("trap -- {s} {s}\n", .{ quoteSingle(a, cmd orelse ""), trapName(a, sig) });
        }
        if (trap_return) |t| u.outf("trap -- {s} RETURN\n", .{quoteSingle(a, t)});
        if (trap_debug) |t| u.outf("trap -- {s} DEBUG\n", .{quoteSingle(a, t)});
        return 0;
    }
    var i: usize = 0;
    var cmd: ?[]const u8 = args[0];
    // `trap SIG...` / `trap - SIG...` reset
    if (sigByName(args[0]) != null and args.len == 1 or std.mem.eql(u8, args[0], "-")) {
        cmd = null;
        i = if (std.mem.eql(u8, args[0], "-")) 1 else 0;
    } else {
        i = 1;
    }
    if (i >= args.len) return 0;
    var st: u8 = 0;
    trap_touched = true;
    for (args[i..]) |s| {
        const sig = sigByName(s) orelse {
            if (zsh_mode) warnFrom("trap", "undefined signal: {s}", .{s}) else serr("trap: {s}: {s}", .{ s, if (bash_mode) "invalid signal specification" else "bad trap" });
            st = 1;
            continue;
        };
        const stored: ?[]const u8 = if (cmd) |c0| (A.dupe(u8, c0) catch c0) else null;
        if (sig == 0) {
            trap_exit = if (stored != null and stored.?.len == 0) null else stored;
        } else if (sig == 65) {
            trap_err_depth = func_depth;
            trap_err = if (stored != null and stored.?.len == 0) null else stored;
        } else if (sig == 66) {
            trap_return = if (stored != null and stored.?.len == 0) null else stored;
            trap_return_depth = func_depth;
        } else if (sig == 67) {
            trap_debug = if (stored != null and stored.?.len == 0) null else stored;
            trap_debug_depth = func_depth + source_depth;
        } else {
            if (sig == 9 or sig == 19) {
                serr("trap: {s}: cannot trap", .{s});
                st = 1;
                continue;
            }
            if (stored) |c1| {
                if (c1.len == 0) {
                    trap_cmd[sig] = null;
                    trap_ign[sig] = true;
                    setSignal(sig, .ign);
                } else {
                    trap_cmd[sig] = c1;
                    trap_ign[sig] = false;
                    setSignal(sig, .catch_);
                }
            } else {
                trap_cmd[sig] = null;
                trap_ign[sig] = false;
                setSignal(sig, if (interactive and sig == 2 and (bash_mode or zsh_mode)) .catch_ else if (interactive and (sig == 2 or sig == 3 or sig == 15)) .ign else .dfl);
            }
        }
    }
    return st;
}

pub fn normalizePath(a: std.mem.Allocator, path: []const u8) []const u8 {
    var parts = u.Vec([]const u8).init(a);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.items.len > 0) parts.pop();
            continue;
        }
        parts.push(p);
    }
    var o = u.Vec(u8).init(a);
    for (parts.items) |p| {
        o.push('/');
        o.pushSlice(p);
    }
    if (o.items.len == 0) o.push('/');
    return o.items;
}

pub fn builtinCd(a: std.mem.Allocator, args: []const []const u8) u8 {
    var physical = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-' and !std.mem.eql(u8, args[i], "-")) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |ch| {
            if (ch == 'P') physical = true else if (ch == 'L') physical = false else return builtinErr("cd", "Illegal option -{c}", .{ch}, 2);
        }
    }
    var dir: []const u8 = undefined;
    var print = false;
    if (i >= args.len) {
        dir = getVar("HOME") orelse return builtinErr("cd", "HOME not set", .{}, 1);
    } else if (std.mem.eql(u8, args[i], "-")) {
        dir = getVar("OLDPWD") orelse return builtinErr("cd", "OLDPWD not set", .{}, 1);
        print = true;
    } else dir = args[i];
    if (bash_mode and i + 1 < args.len) return builtinErr("cd", "too many arguments", .{}, 1);
    if (dir.len == 0) return 0;
    var target = dir;
    if (dir[0] != '/' and !std.mem.startsWith(u8, dir, "./") and !std.mem.startsWith(u8, dir, "../") and !std.mem.eql(u8, dir, ".") and !std.mem.eql(u8, dir, "..")) {
        if (getVar("CDPATH")) |cp| {
            var it = std.mem.splitScalar(u8, cp, ':');
            while (it.next()) |d| {
                const cand = if (d.len == 0) dir else u.allocPrint(a, "{s}/{s}", .{ d, dir }) catch continue;
                if (u.isDir(cand)) {
                    target = cand;
                    if (d.len > 0) print = true;
                    break;
                }
            }
        }
    }
    const old = getVar("PWD") orelse "";
    var logical: []const u8 = target;
    if (target[0] != '/') logical = u.allocPrint(a, "{s}/{s}", .{ old, target }) catch target;
    var z = u.PathZ{};
    defer z.deinit();
    const rc = linux.chdir(z.set(target));
    if (!u.ok(rc)) {
        serr("cd: {s}: {s}", .{ dir, u.strerr(u.errno(rc)) });
        return 1;
    }
    var newpwd: []const u8 = undefined;
    if (physical) {
        var buf: [u.PATH_MAX]u8 = undefined;
        const g = linux.getcwd(&buf, buf.len);
        newpwd = if (u.ok(g)) a.dupe(u8, std.mem.sliceTo(&buf, 0)) catch logical else logical;
    } else newpwd = normalizePath(a, logical);
    _ = setVar("OLDPWD", old);
    if (vars.getPtr("OLDPWD")) |p| {
        p.exported = true;
        u.setEnv("OLDPWD", p.val);
    }
    _ = setVar("PWD", newpwd);
    if (vars.getPtr("PWD")) |p| {
        p.exported = true;
        u.setEnv("PWD", p.val);
    }
    if (print) u.outf("{s}\n", .{newpwd});
    return 0;
}

fn readByte(fd: i32) ?u8 {
    var b: [1]u8 = undefined;
    while (true) {
        const r = linux.read(fd, &b, 1);
        if (u.errno(r) == .INTR) {
            checkTraps();
            continue;
        }
        if (!u.ok(r) or r == 0) return null;
        return b[0];
    }
}

/// Do the shell's locale variables ask for UTF-8? As in musl, everything but C and POSIX does,
/// and so does having none. The C library, which matches patterns, is told when that changes.
fn utf8Vars() bool {
    const now = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const v = getVar(name) orelse continue;
        if (v.len > 0) break !std.mem.eql(u8, v, "C") and !std.mem.eql(u8, v, "POSIX");
    } else true;
    if (utf8_now == null or utf8_now.? != now) {
        _ = lc.setlocale(lc.LC_CTYPE, if (now) "C.UTF-8" else "C");
        utf8_now = now;
    }
    return now;
}
var utf8_now: ?bool = null;

/// Byte input that leaves the rest for whoever reads next: from a file in blocks, setting the
/// position back in done(), from anything else one at a time.
const ByteInput = struct {
    fd: i32,
    base: ?u64, // file offset of buf; null: no block reads
    pos: usize = 0,
    len: usize = 0,
    buf: [512]u8 = undefined,

    fn init(fd: i32) ByteInput {
        return .{ .fd = fd, .base = u.seek(fd, 0, std.posix.SEEK.CUR) };
    }
    fn next(self: *ByteInput) ?u8 {
        if (self.pos == self.len) {
            const base = self.base orelse return readByte(self.fd);
            const rc = linux.pread(self.fd, &self.buf, self.buf.len, @intCast(base + self.len));
            if (!u.ok(rc)) {
                self.done();
                self.base = null;
                return readByte(self.fd);
            }
            if (rc == 0) return null;
            self.base = base + self.len;
            self.pos = 0;
            self.len = rc;
        }
        self.pos += 1;
        return self.buf[self.pos - 1];
    }
    fn done(self: *ByteInput) void {
        if (self.base) |base| _ = u.seek(self.fd, @intCast(base + self.pos), std.posix.SEEK.SET);
    }
};

/// The names of `read` may be elements: read "a[1]"
pub fn setReadVar(a: std.mem.Allocator, name: []const u8, val: []const u8) bool {
    if (zsh_mode or bash_mode) if (splitSubscript(name)) |s| if (s.rest.len == 0 and s.sub.len > 0 and validName(s.name)) return setElem(a, s.name, s.sub, val, false);
    return setVar(name, val);
}
pub fn builtinRead(a: std.mem.Allocator, args: []const []const u8) u8 {
    var raw = false;
    var prompt: ?[]const u8 = null;
    var delim: ?u8 = '\n';
    var nchars: ?usize = null;
    var exact = false;
    var arr_name: ?[]const u8 = null;
    var fd: i32 = 0;
    var timeout_ms: ?i32 = null;
    var silent = false;
    var edit = false;
    var initial: []const u8 = "";
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        var k: usize = 1;
        while (k < args[i].len) : (k += 1) {
            const ch = args[i][k];
            switch (ch) {
                'r' => raw = true,
                's' => silent = true,
                'e', 'E' => edit = true,
                'p', 'd', 'n', 'N', 'a', 't', 'u', 'i' => {
                    var optarg: []const u8 = "";
                    if (k + 1 < args[i].len) {
                        optarg = args[i][k + 1 ..];
                    } else if (i + 1 < args.len) {
                        i += 1;
                        optarg = args[i];
                    } else return builtinErr("read", "-{c}: option requires an argument", .{ch}, 2);
                    k = args[i].len;
                    switch (ch) {
                        'p' => prompt = optarg,
                        'i' => initial = optarg,
                        'd' => delim = if (optarg.len == 0) 0 else optarg[0],
                        'n', 'N' => {
                            nchars = std.fmt.parseInt(usize, optarg, 10) catch return builtinErr("read", "{s}: invalid number", .{optarg}, 2);
                            if (ch == 'N') exact = true;
                        },
                        'a' => arr_name = optarg,
                        't' => {
                            const f = std.fmt.parseFloat(f64, optarg) catch return builtinErr("read", "{s}: invalid timeout specification", .{optarg}, 2);
                            timeout_ms = @intFromFloat(f * 1000);
                        },
                        'u' => fd = std.fmt.parseInt(i32, optarg, 10) catch return builtinErr("read", "{s}: invalid file descriptor specification", .{optarg}, 2),
                        else => {},
                    }
                },
                else => return builtinErr("read", "-{c}: invalid option", .{ch}, 2),
            }
        }
    }
    const tty = u.isTty(fd);
    if (edit and tty and fd == 0 and arr_name == null and nchars == null) {
        const text = B.readEdited(a, prompt orelse "", initial) orelse return 1;
        const names = args[i..];
        if (names.len == 0) return @intFromBool(!setVar("REPLY", text));
        const none = a.alloc(bool, text.len) catch return 1;
        @memset(none, false);
        var w = ReadWords{ .text = text, .escaped = none, .ifs = Ifs.get() };
        for (names[0 .. names.len - 1]) |nm| _ = setReadVar(a, nm, w.next() orelse "");
        return @intFromBool(!setReadVar(a, names[names.len - 1], w.rest()));
    }
    if (prompt) |pr| if (tty) u.err(pr);
    // -s, and input that does not end with a line
    var modes: linux.termios = undefined;
    const special_mode = tty and (silent or nchars != null or delim != '\n') and u.ok(linux.tcgetattr(fd, &modes));
    if (special_mode) {
        var t = modes;
        if (silent) t.lflag.ECHO = false;
        if (nchars != null or delim != '\n') {
            t.lflag.ICANON = false;
            t.cc[@intFromEnum(linux.V.MIN)] = 1;
            t.cc[@intFromEnum(linux.V.TIME)] = 0;
        }
        _ = linux.tcsetattr(fd, .DRAIN, &t);
    }
    defer if (special_mode) {
        _ = linux.tcsetattr(fd, .DRAIN, &modes);
    };
    var vnames = u.Vec([]const u8).init(a);
    vnames.pushSlice(args[i..]);
    if (vnames.items.len == 0 and arr_name == null) vnames.push("REPLY");
    var line = u.Vec(u8).init(a);
    var eof = false;
    var timed_out = false;
    var escaped_mask = u.Vec(bool).init(a);
    var in = ByteInput.init(fd);
    var chars: usize = 0; // for -n and -N
    var more: u3 = 0; // how many bytes the current character still needs
    while (true) {
        if (nchars) |nc| if (chars >= nc and more == 0) break;
        if (timeout_ms) |tm| {
            var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const pr = linux.poll(&pfd, 1, tm);
            if (u.errno(pr) == .SUCCESS and pr == 0) {
                timed_out = true;
                break;
            }
        }
        const b = in.next() orelse {
            if (more > 0 and nchars != null) { // the input ends inside a character: it counts
                more = 0;
                continue;
            }
            eof = true;
            break;
        };
        if (more > 0 and (exact or b != delim)) {
            line.push(b);
            escaped_mask.push(false);
            // a byte that cannot follow ends the (invalid) character
            more = if (b & 0xC0 == 0x80) more - 1 else 0;
            continue;
        }
        if (!exact and b == delim) break;
        chars += 1;
        var lead = b;
        if (b == '\\' and !raw) {
            const nb = in.next() orelse {
                eof = true;
                break;
            };
            if (nb == '\n') {
                chars -= 1;
                continue;
            }
            line.push(nb);
            escaped_mask.push(true);
            lead = nb;
        } else {
            line.push(b);
            escaped_mask.push(false);
        }
        if (lead >= 0xC2 and utf8Vars()) more = switch (lead) {
            0xC2...0xDF => 1,
            0xE0...0xEF => 2,
            0xF0...0xF7 => 3, // as in glibc: only the whole sequence is checked
            0xF8...0xFB => 4,
            0xFC...0xFD => 5,
            else => 0,
        };
    }
    in.done();
    const status: u8 = if (timed_out) 142 else if (eof) 1 else 0;
    var words = ReadWords{ .text = line.items, .escaped = escaped_mask.items, .ifs = if (exact) .{ .set = "" } else Ifs.get() };
    if (arr_name) |an| {
        if (!validName(an)) return builtinErr("read", "`{s}': not a valid identifier", .{an}, 1);
        const v = getOrCreateVar(an) orelse return 1;
        if (v.readonly) return builtinErr("read", "{s}: readonly variable", .{an}, 1);
        const ar = newArr(false);
        var idx: i64 = 0;
        while (words.next()) |word| : (idx += 1) arrPut(ar, fmtU(a, idx), word);
        if (zsh_mode and words.open_end) arrPut(ar, fmtU(a, idx), "");
        setArr(v, ar);
        return status;
    }
    const last = vnames.items.len - 1;
    for (vnames.items[0..last]) |vn| if (!setReadVar(a, vn, words.next() orelse "")) return 2;
    return if (setReadVar(a, vnames.items[last], words.rest())) status else 1;
}

/// Splits a line for `read`; what followed a backslash separates nothing.
const ReadWords = struct {
    text: []const u8,
    escaped: []const bool,
    ifs: Ifs,
    pos: usize = 0,
    open_end: bool = false, // a separator that is no blank came last

    inline fn sepLen(self: *const ReadWords, at: usize) usize {
        return if (self.escaped[at]) 0 else self.ifs.sepLen(self.text, at);
    }
    fn blankAt(self: *const ReadWords, at: usize) bool {
        return isBlank(self.text[at]) and self.sepLen(at) > 0;
    }
    fn skipBlanks(self: *ReadWords) void {
        while (self.pos < self.text.len and self.blankAt(self.pos)) self.pos += 1;
    }
    /// The next word; the separator after it is skipped, with the blanks around it.
    fn next(self: *ReadWords) ?[]const u8 {
        self.skipBlanks();
        const start = self.pos;
        if (start == self.text.len) return null;
        while (self.pos < self.text.len and self.sepLen(self.pos) == 0) self.pos += if (self.ifs.wide) charLen(self.text, self.pos, true) else 1;
        const word = self.text[start..self.pos];
        self.skipBlanks();
        self.open_end = false;
        if (self.pos < self.text.len) {
            const n = self.sepLen(self.pos);
            self.pos += n;
            self.open_end = n > 0;
        }
        self.skipBlanks();
        return word;
    }
    /// All that is left: one word, or the text as it is up to the blanks at its end.
    fn rest(self: *ReadWords) []const u8 {
        self.skipBlanks();
        const start = self.pos;
        const word = self.next() orelse return "";
        if (self.pos == self.text.len and !zsh_mode) return word;
        var end = self.text.len;
        while (end > start and self.blankAt(end - 1)) end -= 1;
        return self.text[start..end];
    }
};

// ----- declare / typeset / local -----
fn declQuote(a: std.mem.Allocator, sv: []const u8) []const u8 {
    if (hasControl(sv)) return quoteAnsi(a, sv);
    var o = u.Vec(u8).init(a);
    o.push('"');
    for (sv) |ch| {
        if (ch == '"' or ch == '\\' or ch == '$' or ch == '`') o.push('\\');
        o.push(ch);
    }
    o.push('"');
    return o.items;
}

fn declFlagString(a: std.mem.Allocator, v: Var) []const u8 {
    var o = u.Vec(u8).init(a);
    if (v.arr) |ar| o.push(if (ar.assoc) 'A' else 'a');
    if (v.integer) o.push('i');
    if (v.nameref) o.push('n');
    if (v.readonly) o.push('r');
    if (v.exported) o.push('x');
    if (v.lower) o.push('l');
    if (v.upper) o.push('u');
    if (o.items.len == 0) return "--";
    return u.allocPrint(a, "-{s}", .{o.items}) catch "--";
}

fn declPrintVar(a: std.mem.Allocator, name: []const u8, v: Var) void {
    u.outf("{s}\n", .{declText(a, name, v)});
}
fn declText(a: std.mem.Allocator, name: []const u8, v: Var) []const u8 {
    if (v.arr) |ar| {
        var o = u.Vec(u8).init(a);
        for (ar.keys.items, 0..) |k, i| {
            if (i > 0) o.push(' ');
            var plain = true;
            for (k) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) {
                plain = false;
            };
            if (plain) o.pushSlice(u.allocPrint(a, "[{s}]={s}", .{ k, declQuote(a, ar.vals.items[i]) }) catch "") else o.pushSlice(u.allocPrint(a, "[{s}]={s}", .{ declQuote(a, k), declQuote(a, ar.vals.items[i]) }) catch "");
        }
        return u.allocPrint(a, "declare {s} {s}=({s}{s})", .{ declFlagString(a, v), name, o.items, if (ar.assoc and o.items.len > 0) " " else "" }) catch "";
    }
    return u.allocPrint(a, "declare {s} {s}={s}", .{ declFlagString(a, v), name, declQuote(a, v.val) }) catch "";
}

fn functionText(a: std.mem.Allocator, name: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    Print.function(&o, name, funcs.get(name) orelse return "");
    return o.items;
}
fn printFunctions(a: std.mem.Allocator) void {
    var names = u.Vec([]const u8).init(a);
    var it = funcs.keyIterator();
    while (it.next()) |k| names.push(k.*);
    u.sort([]const u8, names.items, {}, u.lessText);
    for (names.items) |k| u.out(functionText(a, k));
}

const DFlags = struct { nameref: i8 = 0, arr: i8 = 0, assoc: i8 = 0, int: i8 = 0, ro: i8 = 0, exp: i8 = 0, low: i8 = 0, up: i8 = 0, print: bool = false, func: bool = false, funcnames: bool = false, global: bool = false };

pub fn sortedVarNames(a: std.mem.Allocator) []const []const u8 {
    var names = u.Vec([]const u8).init(a);
    var it = vars.iterator();
    while (it.next()) |en| names.push(en.key_ptr.*);
    u.sort([]const u8, names.items, {}, u.lessText);
    return names.items;
}

fn builtinDeclare(a: std.mem.Allocator, args: []const []const u8, is_local: bool) u8 {
    const cmd = if (is_local) "local" else "declare";
    if (is_local and func_depth == 0) {
        serr("local: can only be used in a function", .{});
        return 1;
    }
    var fl = DFlags{};
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        const on: i8 = if (args[i][0] == '-') 1 else -1;
        for (args[i][1..]) |ch| {
            switch (ch) {
                'a' => fl.arr = on,
                'A' => fl.assoc = on,
                'i' => fl.int = on,
                'r' => fl.ro = on,
                'x' => fl.exp = on,
                'l' => fl.low = on,
                'u' => fl.up = on,
                'p' => fl.print = true,
                'f' => fl.func = true,
                'F' => fl.funcnames = true,
                'g' => fl.global = true,
                'n' => fl.nameref = on,
                't' => {},
                else => {
                    serr("{s}: -{c}: invalid option", .{ cmd, ch });
                    return 2;
                },
            }
        }
    }
    const names = args[i..];
    if (fl.func or fl.funcnames) {
        var fnames = u.Vec([]const u8).init(a);
        if (names.len == 0) {
            var it = funcs.iterator();
            while (it.next()) |en| fnames.push(en.key_ptr.*);
            u.sort([]const u8, fnames.items, {}, u.lessText);
            if (!fl.funcnames) printFunctions(a) else for (fnames.items) |x| {
                const exported = func_exported.contains(x);
                if (fl.exp == 1 and !exported) continue;
                u.outf("declare -f{s} {s}\n", .{ if (exported) "x" else "", x });
            }
            return 0;
        }
        var st: u8 = 0;
        for (names) |nm| {
            if (funcs.contains(nm)) {
                if (fl.exp != 0) {
                    _ = exportFunction(a, nm, fl.exp == 1);
                } else if (fl.funcnames) u.outf("{s}\n", .{nm}) else if (fl.ro == 0) u.out(functionText(a, nm));
            } else st = 1;
        }
        return st;
    }
    if (names.len == 0) {
        if (fl.print or fl.arr == 1 or fl.assoc == 1 or fl.exp == 1 or fl.ro == 1 or fl.int == 1) {
            for (sortedVarNames(a)) |k| {
                const v = vars.get(k).?;
                if (fl.arr == 1 and (v.arr == null or v.arr.?.assoc)) continue;
                if (fl.assoc == 1 and (v.arr == null or !v.arr.?.assoc)) continue;
                if (fl.exp == 1 and !v.exported) continue;
                if (fl.ro == 1 and !v.readonly) continue;
                if (fl.int == 1 and !v.integer) continue;
                declPrintVar(a, k, v);
            }
            return 0;
        }
        if (is_local) return 0;
        return builtinSet(a, &.{});
    }
    var st: u8 = 0;
    for (names) |x| {
        var nm = x;
        var value: ?[]const u8 = null;
        var append = false;
        var elem: ?[]const u8 = null; // NAME[SUBSCRIPT]
        if (if (declValue(x)) |at| at - 1 else std.mem.indexOfScalar(u8, x, '=')) |eq| {
            nm = x[0..eq];
            value = x[eq + 1 ..];
            if (nm.len > 0 and nm[nm.len - 1] == '+') {
                append = true;
                nm = nm[0 .. nm.len - 1];
            }
        }
        if (splitSubscript(nm)) |ss| if (ss.rest.len == 0 and !fl.print) {
            nm = ss.name;
            elem = ss.sub;
        };
        if (!validName(nm)) {
            serr("{s}: `{s}': not a valid identifier", .{ cmd, x });
            st = 1;
            continue;
        }
        if (fl.print) {
            const v = vars.get(nm) orelse {
                serr("{s}: {s}: not found", .{ cmd, nm });
                st = 1;
                continue;
            };
            declPrintVar(a, nm, v);
            continue;
        }
        const local = is_local or (func_depth > 0 and !fl.global);
        if (local) {
            locals.push(.{ .name = own(nm), .old = copyVar(vars.get(nm)) });
            if (value == null or elem != null) dropVar(nm);
        }
        if (fl.nameref != 0) {
            const nr = getOrCreateVar(nm) orelse {
                st = 1;
                continue;
            };
            nr.nameref = fl.nameref > 0;
            if (value) |val| {
                const target = own(val);
                freeVar(nr.*);
                nr.arr = null;
                nr.val = target;
            }
            continue;
        }
        const any_flag = elem != null or fl.arr != 0 or fl.assoc != 0 or fl.int != 0 or fl.ro != 0 or fl.exp != 0 or fl.low != 0 or fl.up != 0;
        if (value == null and !any_flag) continue;
        const existed = vars.contains(nm);
        const v0 = getOrCreateVar(nm) orelse {
            st = 1;
            continue;
        };
        if (v0.readonly and (value != null or any_flag)) {
            serr("{s}: {s}: readonly variable", .{ cmd, nm });
            st = 1;
            continue;
        }
        if (fl.assoc == 1 and (v0.arr == null or !v0.arr.?.assoc)) {
            const ar = newArr(true);
            if (existed and v0.arr == null and v0.val.len > 0) arrPut(ar, "0", v0.val);
            setArr(v0, ar);
        }
        if ((fl.arr == 1 or elem != null) and v0.arr == null) {
            const ar = newArr(false);
            if (existed and v0.val.len > 0) arrPut(ar, "0", v0.val);
            setArr(v0, ar);
        }
        if (fl.int != 0) v0.integer = fl.int > 0;
        if (fl.low != 0) {
            v0.lower = fl.low > 0;
            if (v0.lower) v0.upper = false;
        }
        if (fl.up != 0) {
            v0.upper = fl.up > 0;
            if (v0.upper) v0.lower = false;
        }
        if (fl.exp != 0) {
            v0.exported = fl.exp > 0;
            if (v0.exported) u.setEnv(nm, v0.val) else u.setVar(nm, v0.val);
        }
        if (value) |val| {
            const okay = if (elem) |sub| setElem(a, nm, sub, val, append) else setVar(nm, if (append) appended(a, nm, val) else val);
            if (!okay) st = 1;
        } else if (v0.integer or v0.upper or v0.lower) {
            if (v0.arr == null) _ = setVar(nm, v0.val);
        }
        if (vars.getPtr(nm)) |vp| {
            if (fl.ro != 0) vp.readonly = fl.ro > 0;
            if (vp.exported) u.setEnv(nm, vp.val);
        }
    }
    return st;
}

const Pend = struct { name: []const u8, body: []const u8, append: bool };

fn arrayLitWord(w: []const u8) ?Pend {
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return null;
    if (eq + 2 >= w.len + 0 and w.len < eq + 3) return null;
    if (w[eq + 1] != '(' or w[w.len - 1] != ')') return null;
    var nm = w[0..eq];
    var app = false;
    if (nm.len > 0 and nm[nm.len - 1] == '+') {
        app = true;
        nm = nm[0 .. nm.len - 1];
    }
    if (!validName(nm)) return null;
    return .{ .name = nm, .body = w[eq + 2 .. w.len - 1], .append = app };
}

fn isDeclCmd(w: []const u8) bool {
    const names = [_][]const u8{ "declare", "typeset", "local", "readonly", "export" };
    if (zsh_mode and (std.mem.eql(u8, w, "integer") or std.mem.eql(u8, w, "float"))) return true;
    for (names) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn applyPending(a: std.mem.Allocator, pend: []const Pend) u8 {
    var st: u8 = 0;
    for (pend) |pe| {
        var ro = false;
        if (vars.getPtr(pe.name)) |vp| {
            ro = vp.readonly;
            vp.readonly = false;
        }
        if (!assignArray(a, pe.name, pe.body, pe.append)) st = 1;
        if (vars.getPtr(pe.name)) |vp| vp.readonly = ro;
    }
    return st;
}

// ----- mapfile / readarray -----
fn builtinMapfile(a: std.mem.Allocator, args: []const []const u8) u8 {
    var delim: u8 = '\n';
    var strip = false;
    var count: usize = 0;
    var origin: ?i64 = null;
    var callback: ?[]const u8 = null;
    var quantum: usize = 5000;
    var skip: usize = 0;
    var fd: i32 = 0;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        var k: usize = 1;
        while (k < args[i].len) : (k += 1) {
            const ch = args[i][k];
            switch (ch) {
                't' => strip = true,
                'd', 'n', 'O', 's', 'u', 'C', 'c' => {
                    var optarg: []const u8 = "";
                    if (k + 1 < args[i].len) {
                        optarg = args[i][k + 1 ..];
                    } else if (i + 1 < args.len) {
                        i += 1;
                        optarg = args[i];
                    } else return builtinErr("mapfile", "-{c}: option requires an argument", .{ch}, 2);
                    k = args[i].len;
                    switch (ch) {
                        'd' => delim = if (optarg.len == 0) 0 else optarg[0],
                        'n' => count = std.fmt.parseInt(usize, optarg, 10) catch return builtinErr("mapfile", "{s}: invalid line count", .{optarg}, 2),
                        'C' => callback = optarg,
                        'c' => quantum = @max(1, std.fmt.parseInt(usize, optarg, 10) catch return builtinErr("mapfile", "{s}: invalid callback quantum", .{optarg}, 2)),
                        'O' => origin = std.fmt.parseInt(i64, optarg, 10) catch return builtinErr("mapfile", "{s}: invalid array origin", .{optarg}, 2),
                        's' => skip = std.fmt.parseInt(usize, optarg, 10) catch return builtinErr("mapfile", "{s}: invalid line count", .{optarg}, 2),
                        'u' => fd = std.fmt.parseInt(i32, optarg, 10) catch return builtinErr("mapfile", "{s}: invalid file descriptor specification", .{optarg}, 2),
                        else => {},
                    }
                },
                else => return builtinErr("mapfile", "-{c}: invalid option", .{ch}, 2),
            }
        }
    }
    const name = if (i < args.len) args[i] else "MAPFILE";
    if (!validName(name)) return builtinErr("mapfile", "`{s}': not a valid identifier", .{name}, 1);
    const v = getOrCreateVar(name) orelse return 1;
    if (v.readonly) return builtinErr("mapfile", "{s}: readonly variable", .{name}, 1);
    var ar: *Arr = undefined;
    if (origin != null and v.arr != null and !v.arr.?.assoc) ar = v.arr.? else {
        ar = newArr(false);
        setArr(v, ar);
    }
    var idx: i64 = origin orelse 0;
    var line = u.Vec(u8).init(a);
    var nread: usize = 0;
    var skipped: usize = 0;
    var in = ByteInput.init(fd);
    defer in.done();
    var eof = false;
    while (!eof) {
        line.items.len = 0;
        var got_delim = false;
        while (true) {
            const b = in.next() orelse {
                eof = true;
                break;
            };
            if (b == delim) {
                got_delim = true;
                break;
            }
            line.push(b);
        }
        if (eof and line.items.len == 0) break;
        if (skipped < skip) {
            skipped += 1;
            continue;
        }
        if (got_delim and !strip) line.push(delim);
        if (callback) |cb| if ((nread + 1) % quantum == 0) {
            _ = evalString(u.allocPrint(a, "{s} {d} {s}", .{ cb, idx, quoteSingle(a, line.items) }) catch "");
        };
        arrPut(ar, fmtU(a, idx), line.items);
        idx += 1;
        nread += 1;
        if (count > 0 and nread >= count) break;
    }
    arrSync(v);
    return 0;
}

// ----- shopt -----
pub const shopt_names = [_][]const u8{ "assoc_expand_once", "autocd", "cdable_vars", "cdspell", "checkhash", "checkjobs", "checkwinsize", "cmdhist", "compat31", "compat32", "compat40", "compat41", "compat42", "compat43", "compat44", "complete_fullquote", "direxpand", "dirspell", "dotglob", "execfail", "expand_aliases", "extdebug", "extglob", "extquote", "failglob", "force_fignore", "globasciiranges", "globskipdots", "globstar", "gnu_errfmt", "histappend", "histreedit", "histverify", "hostcomplete", "huponexit", "inherit_errexit", "interactive_comments", "lastpipe", "lithist", "localvar_inherit", "localvar_unset", "login_shell", "mailwarn", "no_empty_cmd_completion", "nocaseglob", "nocasematch", "noexpand_translation", "nullglob", "patsub_replacement", "progcomp", "progcomp_alias", "promptvars", "restricted_shell", "shift_verbose", "sourcepath", "varredir_close", "xpg_echo" };
pub var shopt_on: [shopt_names.len]bool = blk: {
    @setEvalBranchQuota(100000);
    var arr: [shopt_names.len]bool = @splat(false);
    const defaults = [_][]const u8{ "checkwinsize", "cmdhist", "complete_fullquote", "extquote", "force_fignore", "globasciiranges", "globskipdots", "hostcomplete", "interactive_comments", "patsub_replacement", "progcomp", "promptvars", "sourcepath" };
    for (shopt_names, 0..) |nm, idx| for (defaults) |d| if (std.mem.eql(u8, nm, d)) {
        arr[idx] = true;
    };
    break :blk arr;
};
var sh_nullglob = false;
var sh_lastpipe = false;
var lastpipe_ran = false;
var lastpipe_status: u8 = 0;
pub var sh_dotglob = false;
var sh_globstar = false;
var sh_failglob = false;
var sh_nocaseglob = false;
var sh_xpg_echo = false;

pub fn shoptIndex(name: []const u8) ?usize {
    for (shopt_names, 0..) |nm, idx| if (std.mem.eql(u8, nm, name)) return idx;
    return null;
}

fn shoptSync(idx: usize) void {
    const nm = shopt_names[idx];
    if (std.mem.eql(u8, nm, "nullglob")) sh_nullglob = shopt_on[idx];
    if (std.mem.eql(u8, nm, "extglob")) sh_extglob = shopt_on[idx];
    if (std.mem.eql(u8, nm, "lastpipe")) sh_lastpipe = shopt_on[idx];
    if (std.mem.eql(u8, nm, "dotglob")) sh_dotglob = shopt_on[idx];
    if (std.mem.eql(u8, nm, "nocasematch")) nocasematch = shopt_on[idx];
    if (std.mem.eql(u8, nm, "globstar")) sh_globstar = shopt_on[idx];
    if (std.mem.eql(u8, nm, "failglob")) sh_failglob = shopt_on[idx];
    if (std.mem.eql(u8, nm, "nocaseglob")) sh_nocaseglob = shopt_on[idx];
    if (std.mem.eql(u8, nm, "xpg_echo")) sh_xpg_echo = shopt_on[idx];
}

fn builtinShopt(a: std.mem.Allocator, args: []const []const u8) u8 {
    var mode: u8 = 0; // 's', 'u'
    var quiet = false;
    var print = false;
    var oopt = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and (args[i][0] == '-' or args[i][0] == '+')) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |ch| switch (ch) {
            's' => mode = 's',
            'u' => mode = 'u',
            'q' => quiet = true,
            'p' => print = true,
            'o' => oopt = true,
            else => return builtinErr("shopt", "-{c}: invalid option", .{ch}, 2),
        };
    }
    const names = args[i..];
    if (oopt) {
        var st: u8 = 0;
        if (mode == 0) {
            if (names.len == 0) return builtinSet(a, &.{if (print) "+o" else "-o"});
            for (names) |nm| {
                const on = optEnabled(nm);
                if (!on) st = 1;
                if (print) u.outf("set {s}o {s}\n", .{ if (on) "-" else "+", nm }) else if (!quiet) u.outf("{s: <15}\t{s}\n", .{ nm, if (on) "on" else "off" });
            }
            return st;
        }
        for (names) |nm| {
            const sa = [_][]const u8{ if (mode == 's') "-o" else "+o", nm };
            if (builtinSet(a, &sa) != 0) st = 1;
        }
        return st;
    }
    if (names.len == 0) {
        for (shopt_names, 0..) |nm, idx| {
            if (mode == 's' and !shopt_on[idx]) continue;
            if (mode == 'u' and shopt_on[idx]) continue;
            if (print) u.outf("shopt {s} {s}\n", .{ if (shopt_on[idx]) "-s" else "-u", nm }) else u.outf("{s: <20}\t{s}\n", .{ nm, if (shopt_on[idx]) "on" else "off" });
        }
        return 0;
    }
    var st: u8 = 0;
    for (names) |nm| {
        const idx = shoptIndex(nm) orelse {
            serr("shopt: {s}: invalid shell option name", .{nm});
            st = 1;
            continue;
        };
        if (mode == 's' or mode == 'u') {
            shopt_on[idx] = mode == 's';
            shoptSync(idx);
            continue;
        }
        if (!shopt_on[idx]) st = 1;
        if (quiet) continue;
        if (print) u.outf("shopt {s} {s}\n", .{ if (shopt_on[idx]) "-s" else "-u", nm }) else u.outf("{s: <20}\t{s}\n", .{ nm, if (shopt_on[idx]) "on" else "off" });
    }
    return st;
}

// ----- directory stack -----
pub var dstack = u.Vec([]const u8).init(A);

pub fn curDir(a: std.mem.Allocator) []const u8 {
    if (getVar("PWD")) |p| return p;
    var buf: [4096]u8 = undefined;
    const r = linux.getcwd(&buf, buf.len);
    if (u.ok(r)) return a.dupe(u8, std.mem.sliceTo(&buf, 0)) catch "/";
    return "/";
}

pub fn tildeAbbrev(a: std.mem.Allocator, path: []const u8, long: bool) []const u8 {
    if (long) return path;
    const home = getVar("HOME") orelse return path;
    if (home.len == 0 or std.mem.eql(u8, home, "/")) return path;
    if (std.mem.eql(u8, path, home)) return "~";
    if (std.mem.startsWith(u8, path, home) and path.len > home.len and path[home.len] == '/') return u.allocPrint(a, "~{s}", .{path[home.len..]}) catch path;
    return path;
}

fn printDirs(a: std.mem.Allocator, long: bool, per_line: bool, verbose: bool) void {
    var idx: usize = 0;
    var first = true;
    var all = u.Vec([]const u8).init(a);
    all.push(curDir(a));
    all.pushSlice(dstack.items);
    for (all.items) |d| {
        const shown = tildeAbbrev(a, d, long);
        if (verbose) {
            u.outf("{d: >2}  {s}\n", .{ idx, shown });
        } else if (per_line) {
            u.outf("{s}\n", .{shown});
        } else {
            u.outf("{s}{s}", .{ if (first) "" else " ", shown });
        }
        first = false;
        idx += 1;
    }
    if (!verbose and !per_line) u.out("\n");
}

fn builtinDirs(a: std.mem.Allocator, args: []const []const u8) u8 {
    var long = false;
    var per_line = false;
    var verbose = false;
    for (args) |x| {
        if (x.len > 1 and x[0] == '-') {
            for (x[1..]) |ch| switch (ch) {
                'c' => {
                    dstack = u.Vec([]const u8).init(A);
                    return 0;
                },
                'l' => long = true,
                'p' => per_line = true,
                'v' => verbose = true,
                else => return builtinErr("dirs", "{s}: invalid option", .{x}, 2),
            };
        }
    }
    printDirs(a, long, per_line, verbose);
    return 0;
}

fn rotateTo(a: std.mem.Allocator, n: usize) u8 {
    var all = u.Vec([]const u8).init(a);
    all.push(curDir(a));
    all.pushSlice(dstack.items);
    if (n >= all.items.len) return builtinErr("pushd", "directory stack index out of range", .{}, 1);
    var rot = u.Vec([]const u8).init(a);
    rot.pushSlice(all.items[n..]);
    rot.pushSlice(all.items[0..n]);
    const st = builtinCd(a, &.{rot.items[0]});
    if (st != 0) return st;
    dstack = u.Vec([]const u8).init(A);
    for (rot.items[1..]) |d| dstack.push(A.dupe(u8, d) catch d);
    return 0;
}

fn builtinPushd(a: std.mem.Allocator, args: []const []const u8) u8 {
    var noswitch = false;
    var target: ?[]const u8 = null;
    for (args) |x| {
        if (std.mem.eql(u8, x, "-n")) noswitch = true else target = x;
    }
    if (target == null) {
        if (dstack.items.len == 0) return builtinErr("pushd", "no other directory", .{}, 1);
        const st = rotateTo(a, 1);
        if (st != 0) return st;
        printDirs(a, false, false, false);
        return 0;
    }
    const t = target.?;
    if (t.len > 1 and (t[0] == '+' or t[0] == '-') and std.ascii.isDigit(t[1])) {
        const n = std.fmt.parseInt(usize, t[1..], 10) catch return builtinErr("pushd", "{s}: invalid number", .{t}, 2);
        const total = dstack.items.len + 1;
        const idx = if (t[0] == '+') n else if (n < total) total - 1 - n else return builtinErr("pushd", "{s}: directory stack index out of range", .{t}, 1);
        const st = rotateTo(a, idx);
        if (st != 0) return st;
        printDirs(a, false, false, false);
        return 0;
    }
    const old = A.dupe(u8, curDir(a)) catch return 1;
    if (noswitch) {
        var nd = u.Vec([]const u8).init(A);
        nd.push(A.dupe(u8, t) catch t);
        nd.pushSlice(dstack.items);
        dstack = nd;
    } else {
        const st = builtinCd(a, &.{t});
        if (st != 0) return st;
        var nd = u.Vec([]const u8).init(A);
        nd.push(old);
        nd.pushSlice(dstack.items);
        dstack = nd;
    }
    printDirs(a, false, false, false);
    return 0;
}

fn builtinPopd(a: std.mem.Allocator, args: []const []const u8) u8 {
    var noswitch = false;
    var idx: usize = 0;
    var from_right = false;
    for (args) |x| {
        if (std.mem.eql(u8, x, "-n")) {
            noswitch = true;
        } else if (x.len > 1 and (x[0] == '+' or x[0] == '-') and std.ascii.isDigit(x[1])) {
            idx = std.fmt.parseInt(usize, x[1..], 10) catch return builtinErr("popd", "{s}: invalid number", .{x}, 2);
            from_right = x[0] == '-';
        } else return builtinErr("popd", "{s}: invalid argument", .{x}, 2);
    }
    if (dstack.items.len == 0) return builtinErr("popd", "directory stack empty", .{}, 1);
    const total = dstack.items.len + 1;
    if (idx >= total) return builtinErr("popd", "{s}: directory stack index out of range", .{if (args.len > 0) args[args.len - 1] else "0"}, 1);
    if (from_right) idx = total - 1 - idx;
    if (idx == 0 and !noswitch) {
        const dest = dstack.items[0];
        const st = builtinCd(a, &.{dest});
        if (st != 0) return st;
    }
    var nd = u.Vec([]const u8).init(A);
    const rm = if (idx == 0) 0 else idx - 1;
    for (dstack.items, 0..) |d, k| if (k != rm) nd.push(d);
    dstack = nd;
    printDirs(a, false, false, false);
    return 0;
}

// ----- type -----
pub const reserved_words = [_][]const u8{ "if", "then", "else", "elif", "fi", "case", "esac", "for", "select", "while", "until", "do", "done", "in", "function", "time", "{", "}", "!", "[[", "]]", "coproc" };

fn isKeyword(w: []const u8) bool {
    for (reserved_words) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn builtinType(a: std.mem.Allocator, args: []const []const u8) u8 {
    var t_mode = false;
    var p_mode = false;
    var big_p = false;
    var all = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |ch| switch (ch) {
            't' => t_mode = true,
            'p' => p_mode = true,
            'P' => big_p = true,
            'a' => all = true,
            'f' => {},
            else => return builtinErr("type", "-{c}: invalid option", .{ch}, 2),
        };
    }
    var st: u8 = 0;
    for (args[i..]) |x| {
        if (!t_mode and !p_mode and !big_p and !all) {
            if (isKeyword(x)) {
                u.outf("{s} is a shell keyword\n", .{x});
                continue;
            }
            if (!describeCmd(a, x, true)) st = 1;
            continue;
        }
        var found = false;
        const path = getVar("PATH") orelse "/bin:/usr/bin";
        if (!big_p) {
            if (aliasesOn() and aliases.get(x) != null) {
                found = true;
                if (t_mode) u.out("alias\n") else if (!p_mode) u.outf("{s} is aliased to `{s}'\n", .{ x, aliases.get(x).? });
                if (!all) continue;
            }
            if (isKeyword(x)) {
                found = true;
                if (t_mode) u.out("keyword\n") else if (!p_mode) u.outf("{s} is a shell keyword\n", .{x});
                if (!all) continue;
            }
            if (funcs.contains(x)) {
                found = true;
                if (t_mode) u.out("function\n") else if (!p_mode) u.outf("{s} is a function\n{s}", .{ x, functionText(a, x) });
                if (!all) continue;
            }
            if (isShellBuiltin(x)) {
                found = true;
                if (t_mode) u.out("builtin\n") else if (!p_mode) u.outf("{s} is a shell builtin\n", .{x});
                if (!all) continue;
            }
        }
        if (findCmd(a, x, path)) |fp| {
            if (std.mem.indexOfScalar(u8, x, '/') == null or u.stat(fp, true) != null) {
                found = true;
                if (t_mode) u.out("file\n") else if (p_mode or big_p) u.outf("{s}\n", .{fp}) else u.outf("{s} is {s}\n", .{ x, fp });
            }
        }
        if (!found) {
            st = 1;
            if (!t_mode and !p_mode and !big_p) serr("type: {s}: not found", .{x});
        }
    }
    return st;
}

fn describeCmd(a: std.mem.Allocator, name: []const u8, verbose: bool) bool {
    if (aliases.get(name)) |v| {
        if (verbose) u.outf("{s} is aliased to `{s}'\n", .{ name, v }) else u.outf("alias {s}={s}\n", .{ name, quoteSingle(a, v) });
        return true;
    }
    if (isKeyword(name)) {
        if (verbose) u.outf("{s} is a shell keyword\n", .{name}) else u.outf("{s}\n", .{name});
        return true;
    }
    if (funcs.get(name) != null) {
        if (verbose) u.outf("{s} is a function\n{s}", .{ name, functionText(a, name) }) else u.outf("{s}\n", .{name});
        return true;
    }
    if (isShellBuiltin(name)) {
        if (verbose) u.outf("{s} is a shell builtin\n", .{name}) else u.outf("{s}\n", .{name});
        return true;
    }
    if (hashed.get(name)) |h| if (verbose) {
        u.outf("{s} is hashed ({s})\n", .{ name, h.path });
        return true;
    };
    if (findCmd(a, name, getVar("PATH") orelse "/bin:/usr/bin")) |p| {
        if (std.mem.indexOfScalar(u8, name, '/') != null and u.stat(p, true) == null) {
            if (verbose) serr("type: {s}: not found", .{name});
            return false;
        }
        if (verbose) u.outf("{s} is {s}\n", .{ name, p }) else u.outf("{s}\n", .{p});
        return true;
    }
    if (appletFn(name) != null) {
        if (verbose) u.outf("{s} is a shell builtin\n", .{name}) else u.outf("{s}\n", .{name});
        return true;
    }
    if (verbose) serr("type: {s}: not found", .{name});
    return false;
}

fn builtinCommand(a: std.mem.Allocator, args: []const []const u8) u8 {
    var mode: u8 = 0; // 'v' or 'V'
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |ch| {
            if (ch == 'v' or ch == 'V') mode = ch;
            if (ch == 'p') {
                // the standard utilities
                const old = own(getVar("PATH") orelse "");
                defer A.free(old);
                _ = setVar("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
                defer _ = setVar("PATH", old);
                var rest = u.Vec([]const u8).init(a);
                if (args[i].len == 2) rest.pushSlice(args[i + 1 ..]) else {
                    rest.push(if (std.mem.indexOfScalar(u8, args[i], 'V') != null) "-V" else "-v");
                    rest.pushSlice(args[i + 1 ..]);
                }
                return builtinCommand(a, rest.items);
            }
        }
    }
    if (i >= args.len) return 0;
    if (mode != 0) {
        var st: u8 = 0;
        for (args[i..]) |x| if (!describeCmd(a, x, mode == 'V')) {
            st = 1;
        };
        return st;
    }
    const argv = args[i..];
    const name = argv[0];
    if (isBuiltin(name)) return runBuiltin(a, argv);
    if (std.mem.eql(u8, name, "printf") and argv.len >= 3 and std.mem.eql(u8, argv[1], "-v")) return printfToVar(a, argv);
    if (isInproc(name)) return runInproc(a, argv);
    if (bash_mode) countCommand(a, name);
    const pid_raw = forkShell();
    if (u.errno(pid_raw) != .SUCCESS) return 1;
    if (pid_raw == 0) {
        jcChild(0, true);
        childInit();
        childRestoreSignals();
        linux.exit_group(execExternal(a, argv, &.{}));
    }
    const pid: i32 = @intCast(pid_raw);
    jcParent(pid, 0, true);
    return waitJob(&.{pid}, pid, null, std.mem.join(A, " ", argv) catch name, false);
}

fn builtinWait(args0: []const []const u8) u8 {
    var args = args0;
    var any = false;
    var pid_var: ?[]const u8 = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        for (args[0][1..]) |ch| switch (ch) {
            'n' => any = true,
            'f' => {},
            'p' => {
                if (args.len < 2) return builtinErr("wait", "-p: option requires an argument", .{}, 2);
                args = args[1..];
                pid_var = args[0];
                _ = unsetVar(args[0]);
                break;
            },
            '-' => {},
            else => return builtinErr("wait", "-{c}: invalid option", .{ch}, 2),
        };
        args = args[1..];
    }
    if (any) {
        const wanted = struct {
            fn in(list: []const []const u8, j: Job) bool {
                if (list.len == 0) return true;
                for (list) |x| if (x.len > 0 and x[0] == '%') {
                    if (jobBySpec(x)) |k| if (jobs.items[k].pid == j.pid) return true;
                } else if (parseInt(x) orelse 0 == j.pid) return true;
                return false;
            }
        }.in;
        while (true) {
            var left = false;
            for (jobs.items, 0..) |*j, k| if (wanted(args, j.*)) {
                left = true;
                if (!jobDone(j)) continue;
                var buf: [16]u8 = undefined;
                if (pid_var) |v| _ = setVar(v, u.bufPrint(&buf, "{d}", .{j.pid}) catch "");
                return takeJob(k);
            };
            if (!left) return 127;
            var status: u32 = 0;
            const rc = linux.wait4(-1, &status, 0, null);
            if (!u.ok(rc)) {
                if (u.errno(rc) == .INTR) {
                    checkTraps();
                    continue;
                }
                return 127;
            }
            const pid: i32 = @intCast(rc);
            for (jobs.items) |*j| if (j.pid == pid or std.mem.indexOfScalar(i32, j.pids, pid) != null) {
                jobMember(j, pid, status);
                break;
            };
        }
    }
    if (args.len == 0) {
        var st: u8 = 0;
        while (jobs.items.len > 0) {
            const pid = jobs.items[0].pid;
            st = waitFor(pid);
        }
        return 0;
    }
    var st: u8 = 0;
    for (args) |x| {
        if (x.len > 0 and x[0] == '%') {
            const k = jobBySpec(x) orelse {
                serr("wait: {s}: no such job", .{x});
                st = 127;
                continue;
            };
            const jp = jobs.items[k].pid;
            st = waitFor(jp);
            continue;
        }
        const pid = parseInt(x) orelse return builtinErr("wait", "{s}: invalid pid", .{x}, 2);
        var known = false;
        for (jobs.items) |j| if (j.pid == pid) {
            known = true;
        };
        if (!known) for (loose.items, 0..) |x2, k| if (x2 == pid) {
            loose.items[k] = loose.items[loose.items.len - 1];
            loose.pop();
            notePast(x2, waitFor(x2));
            break;
        };
        if (!known) {
            st = for (past) |old| {
                if (old.pid == pid) break old.status;
            } else 127;
            continue;
        }
        st = waitFor(@intCast(pid));
        var buf: [16]u8 = undefined;
        if (pid_var) |v| _ = setVar(v, u.bufPrint(&buf, "{d}", .{pid}) catch "");
    }
    return st;
}

fn builtinUmask(args: []const []const u8) u8 {
    var symbolic = false;
    var reusable = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        'S' => symbolic = true,
        'p' => reusable = true,
        else => return builtinErr("umask", "-{c}: invalid option", .{ch}, 2),
    };
    const cur = u.umask(0);
    _ = u.umask(cur);
    if (i >= args.len) {
        if (reusable) u.out(if (symbolic) "umask -S " else "umask ");
        if (symbolic) {
            const perms = 0o777 & ~cur;
            var o: [32]u8 = undefined;
            const s = u.bufPrint(&o, "u={s}{s}{s},g={s}{s}{s},o={s}{s}{s}\n", .{
                if (perms & 0o400 != 0) "r" else "", if (perms & 0o200 != 0) "w" else "", if (perms & 0o100 != 0) "x" else "",
                if (perms & 0o040 != 0) "r" else "", if (perms & 0o020 != 0) "w" else "", if (perms & 0o010 != 0) "x" else "",
                if (perms & 0o004 != 0) "r" else "", if (perms & 0o002 != 0) "w" else "", if (perms & 0o001 != 0) "x" else "",
            }) catch return 1;
            u.out(s);
        } else u.outf("{o:0>4}\n", .{cur});
        return 0;
    }
    if (std.fmt.parseInt(u32, args[i], 8)) |m| {
        _ = u.umask(m & 0o777);
        return 0;
    } else |_| {}
    const perms = 0o777 & ~cur;
    const np = @import("mode.zig").apply(args[i], perms, false, 0) orelse return builtinErr("umask", "Illegal mode: {s}", .{args[i]}, 1);
    _ = u.umask(0o777 & ~np);
    return 0;
}

var last_optind: i64 = 1;

fn builtinGetopts(a: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len < 2) return builtinErr("getopts", "usage: getopts optstring name [arg ...]", .{}, 2);
    const optstring = args[0];
    const vname = args[1];
    const list: []const []const u8 = if (args.len > 2) args[2..] else pos_args.items;
    var optind: i64 = parseInt(getVar("OPTIND") orelse "1") orelse 1;
    if (optind != last_optind) optind_pos = 0;
    const silent = optstring.len > 0 and optstring[0] == ':';
    const fin = struct {
        fn done(vn: []const u8, ind: i64) u8 {
            _ = setVar(vn, "?");
            _ = setVar("OPTIND", u.allocPrint(A, "{d}", .{ind}) catch "1");
            last_optind = ind;
            return 1;
        }
    }.done;
    if (optind < 1 or optind > list.len) return fin(vname, optind);
    const arg = list[@intCast(optind - 1)];
    if (optind_pos == 0) {
        if (std.mem.eql(u8, arg, "--")) return fin(vname, optind + 1);
        if (arg.len < 2 or arg[0] != '-') return fin(vname, optind);
        optind_pos = 1;
    }
    const ch = arg[optind_pos];
    const at = std.mem.indexOfScalar(u8, optstring, ch);
    const valid = at != null and ch != ':';
    var advance = true;
    optind_pos += 1;
    const finish_arg = optind_pos >= arg.len;
    if (!valid) {
        if (silent) _ = setVar("OPTARG", &[_]u8{ch}) else {
            _ = unsetVar("OPTARG");
            if (!bash_mode) serr("Illegal option -{c}", .{ch}) else if (parseInt(getVar("OPTERR") orelse "1") orelse 1 != 0) u.errf("{s}: illegal option -- {c}\n", .{ arg0, ch });
        }
        _ = setVar(vname, "?");
    } else if (at.? + 1 < optstring.len and optstring[at.? + 1] == ':') {
        if (!finish_arg) {
            _ = setVar("OPTARG", arg[optind_pos..]);
            optind += 1;
            optind_pos = 0;
            advance = false;
        } else if (optind < list.len) {
            _ = setVar("OPTARG", list[@intCast(optind)]);
            optind += 2;
            optind_pos = 0;
            advance = false;
        } else {
            optind += 1;
            optind_pos = 0;
            advance = false;
            if (silent) {
                _ = setVar("OPTARG", &[_]u8{ch});
                _ = setVar(vname, ":");
            } else {
                _ = unsetVar("OPTARG");
                if (!bash_mode) serr("Missing argument for -{c}", .{ch}) else if (parseInt(getVar("OPTERR") orelse "1") orelse 1 != 0) u.errf("{s}: option requires an argument -- {c}\n", .{ arg0, ch });
                _ = setVar(vname, "?");
            }
            _ = setVar("OPTIND", fmtU(a, optind));
            last_optind = optind;
            return 0;
        }
        _ = setVar(vname, &[_]u8{ch});
    } else {
        _ = unsetVar("OPTARG");
        _ = setVar(vname, &[_]u8{ch});
    }
    if (advance and finish_arg) {
        optind += 1;
        optind_pos = 0;
    }
    _ = setVar("OPTIND", fmtU(a, optind));
    last_optind = optind;
    return 0;
}

fn builtinUlimit(args: []const []const u8) u8 {
    var resource: c_int = c.RLIMIT_FSIZE;
    var scale: u64 = 1024;
    var hard = false;
    var all = false;
    var value: ?[]const u8 = null;
    for (args) |x| {
        if (x.len > 1 and x[0] == '-') {
            for (x[1..]) |ch| switch (ch) {
                'c' => resource = c.RLIMIT_CORE,
                'd' => resource = c.RLIMIT_DATA,
                'f' => resource = c.RLIMIT_FSIZE,
                'l' => resource = c.RLIMIT_MEMLOCK,
                'm' => resource = c.RLIMIT_RSS,
                'n' => {
                    resource = c.RLIMIT_NOFILE;
                    scale = 1;
                },
                's' => resource = c.RLIMIT_STACK,
                't' => {
                    resource = c.RLIMIT_CPU;
                    scale = 1;
                },
                'u' => {
                    resource = c.RLIMIT_NPROC;
                    scale = 1;
                },
                'v' => resource = c.RLIMIT_AS,
                'e', 'i', 'q', 'r', 'x', 'R' => {
                    resource = switch (ch) {
                        'e' => c.RLIMIT_NICE,
                        'i' => c.RLIMIT_SIGPENDING,
                        'q' => c.RLIMIT_MSGQUEUE,
                        'r' => c.RLIMIT_RTPRIO,
                        'x' => c.RLIMIT_LOCKS,
                        else => c.RLIMIT_RTTIME,
                    };
                    scale = 1;
                },
                'H' => hard = true,
                'S' => hard = false,
                'a' => all = true,
                else => return builtinErr("ulimit", "Illegal option {s}", .{x}, 2),
            };
            if (x.len > 1 and std.mem.indexOfAny(u8, x[1..], "nstu") != null) {}
        } else value = x;
    }
    if (all) {
        const Item = struct { n: []const u8, how: []const u8, r: c_int, s: u64 = 1 };
        const items = [_]Item{
            .{ .n = "real-time non-blocking time", .how = "(microseconds, -R)", .r = c.RLIMIT_RTTIME },
            .{ .n = "core file size", .how = "(blocks, -c)", .r = c.RLIMIT_CORE, .s = 1024 },
            .{ .n = "data seg size", .how = "(kbytes, -d)", .r = c.RLIMIT_DATA, .s = 1024 },
            .{ .n = "scheduling priority", .how = "(-e)", .r = c.RLIMIT_NICE },
            .{ .n = "file size", .how = "(blocks, -f)", .r = c.RLIMIT_FSIZE, .s = 1024 },
            .{ .n = "pending signals", .how = "(-i)", .r = c.RLIMIT_SIGPENDING },
            .{ .n = "max locked memory", .how = "(kbytes, -l)", .r = c.RLIMIT_MEMLOCK, .s = 1024 },
            .{ .n = "max memory size", .how = "(kbytes, -m)", .r = c.RLIMIT_RSS, .s = 1024 },
            .{ .n = "open files", .how = "(-n)", .r = c.RLIMIT_NOFILE },
            .{ .n = "pipe size", .how = "(512 bytes, -p)", .r = -1 },
            .{ .n = "POSIX message queues", .how = "(bytes, -q)", .r = c.RLIMIT_MSGQUEUE },
            .{ .n = "real-time priority", .how = "(-r)", .r = c.RLIMIT_RTPRIO },
            .{ .n = "stack size", .how = "(kbytes, -s)", .r = c.RLIMIT_STACK, .s = 1024 },
            .{ .n = "cpu time", .how = "(seconds, -t)", .r = c.RLIMIT_CPU },
            .{ .n = "max user processes", .how = "(-u)", .r = c.RLIMIT_NPROC },
            .{ .n = "virtual memory", .how = "(kbytes, -v)", .r = c.RLIMIT_AS, .s = 1024 },
            .{ .n = "file locks", .how = "(-x)", .r = c.RLIMIT_LOCKS },
        };
        for (items) |it| {
            u.outf("{s: <28}{s: >18} ", .{ it.n, it.how });
            if (it.r < 0) {
                u.out("8\n");
                continue;
            }
            var rl: c.struct_rlimit = undefined;
            _ = c.getrlimit(@intCast(it.r), &rl);
            const v = if (hard) rl.rlim_max else rl.rlim_cur;
            if (v == c.RLIM_INFINITY) u.out("unlimited\n") else u.outf("{d}\n", .{v / it.s});
        }
        return 0;
    }
    var rl: c.struct_rlimit = undefined;
    if (c.getrlimit(@intCast(resource), &rl) != 0) return 1;
    if (value) |v| {
        const nv: c.rlim_t = if (std.mem.eql(u8, v, "unlimited")) c.RLIM_INFINITY else if (std.mem.eql(u8, v, "hard")) rl.rlim_max else if (std.mem.eql(u8, v, "soft")) rl.rlim_cur else (std.fmt.parseInt(c.rlim_t, v, 10) catch return builtinErr("ulimit", "bad number: {s}", .{v}, 2)) * scale;
        if (hard) rl.rlim_max = nv else rl.rlim_cur = nv;
        if (!hard) {} else if (rl.rlim_cur > rl.rlim_max) rl.rlim_cur = rl.rlim_max;
        if (c.setrlimit(@intCast(resource), &rl) != 0) return builtinErr("ulimit", "cannot modify limit: Operation not permitted", .{}, 1);
        return 0;
    }
    const cur = if (hard) rl.rlim_max else rl.rlim_cur;
    if (cur == c.RLIM_INFINITY) u.out("unlimited\n") else u.outf("{d}\n", .{cur / scale});
    return 0;
}

// ===================== script execution =====================
/// What has been typed of a command that goes on, for %_ in PS2.
pub var pending_text: []const u8 = "";
const Feeder = struct {
    aborted: bool = false, // Ctrl-C on a continuation line

    /// append the next input line to buf; false at EOF
    fn fill(self: *Feeder, buf: *u.Vec(u8), first: bool) bool {
        if (interactive) {
            if (first) jcNotify(A);
            if (bash_mode or zsh_mode) {
                if (first) {
                    if (zsh_mode) {
                        C.hook("precmd", &.{});
                        C.endPartialLine();
                    } else B.promptCommand();
                }
                if (flow != .none) return false;
                if (B.editing()) switch (B.readCommand(first)) {
                    .line => |text| {
                        buf.pushSlice(text);
                        buf.push('\n');
                        return true;
                    },
                    .interrupt => {
                        self.aborted = true;
                        return false;
                    },
                    .eof => return false,
                };
                const text = getVar(if (first) "PS1" else "PS2") orelse "";
                u.err(if (zsh_mode) C.unmarked(A, C.promptMarked(A, text)) else B.promptText(A, text));
            } else u.err(if (first) (getVar("PS1") orelse (if (c.geteuid() == 0) "# " else "$ ")) else (getVar("PS2") orelse "> "));
        }
        const from = buf.items.len;
        var got = false;
        var in = ByteInput.init(0);
        defer in.done();
        while (true) {
            const b = in.next() orelse break;
            got = true;
            buf.push(b);
            if (b == '\n') break;
        }
        if (got and (buf.items.len == 0 or buf.items[buf.items.len - 1] != '\n')) buf.push('\n');
        if (got and opt_history) B.addHistory(std.mem.trimEnd(u8, buf.items[from..], "\n"), first);
        return got;
    }
};

/// $zsh_eval_context: what runs now, from the outside to the inside.
pub var contexts = u.Vec([]const u8).init(u.alloc);
pub fn evalAs(context: []const u8, text: []const u8) u8 {
    const n = contexts.items.len;
    contexts.push(context);
    defer contexts.items.len = @min(n, contexts.items.len);
    return evalString(text);
}
pub fn evalString(text: []const u8) u8 {
    return runText(text, null, @max(cur_line, 1));
}
/// eval of zsh: its messages count the lines of the text.
fn evalText(text: []const u8) u8 {
    const line = cur_line;
    defer cur_line = line;
    const now = lineNow();
    const n = frames.items.len;
    const plain = n == 0 or u.same(frames.items[n - 1].name, "source") or u.same(frames.items[n - 1].name, "main");
    frames.push(.{
        .name = "(eval)",
        .line = now,
        .file_line = fileLine(now),
        .source = if (n == 0) script_name else if (plain) C.frameName(frames.items[n - 1]) else frames.items[n - 1].source,
        .eval = true,
    });
    defer frames.items.len = n;
    return contained(runText(text, null, 1), last_status);
}

/// A syntax error, with the line that it is in as bash shows it.
fn syntaxError(p: *P.Parser, text: []const u8, incomplete: bool) void {
    if (zsh_mode) {
        const outer = cur_line;
        defer cur_line = outer;
        cur_line = p.line;
        if (interactive and cur_source.len == 0) cur_line = 0;
        if (incomplete and P.unclosed != 0 and P.unclosed != ')' and P.unclosed != '}') return serr("unmatched {c}", .{P.unclosed});
        if (incomplete and P.unclosed == '}') return serr("closing brace expected", .{});
        if (incomplete and text.len > 0 and text[text.len - 1] != '\n') {
            // -c and eval: the last word
            var arena = takeArena();
            defer giveArena(&arena);
            const w = Z.lexWords(arena.allocator(), text);
            if (w.len > 0) return serr("parse error near `{s}'", .{w[w.len - 1]});
        }
        const t = P.err_token;
        const end = incomplete or t.len == 0 or std.mem.eql(u8, t, "newline");
        return serr("parse error near `{s}'", .{if (end) "\\n" else t});
    }
    if (!bash_mode) {
        if (incomplete) serr("{d}: Syntax error: end of file unexpected", .{p.line}) else serr("{d}: {s}", .{ p.line, P.err_msg });
        return;
    }
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    const outer = cur_line;
    defer cur_line = outer;
    // an unexpected end of line is on the line before
    cur_line = if (!incomplete and std.mem.eql(u8, P.err_token, "newline")) p.line - 1 else p.line;
    const how: []const u8 = if (interactive) "" else if (run_depth > 1 and source_depth == 0) "eval: " else if (cmd_string_mode and cur_source.len == 0) "-c: " else "";
    const name = if (cur_source.len > 0) cur_source else if (cmd_mode or interactive) shellName() else arg0;
    const where = if (interactive) u.allocPrint(a, "{s}: ", .{name}) catch "" else u.allocPrint(a, "{s}: {s}line {d}: ", .{ name, how, cur_line }) catch "";
    if (incomplete) {
        if (P.unclosed != 0) u.errf("{s}unexpected EOF while looking for matching `{c}'\n", .{ where, P.unclosed }) else u.errf("{s}syntax error: unexpected end of file\n", .{where});
        return;
    }
    u.errf("{s}syntax error near unexpected token `{s}'\n", .{ where, if (P.err_token.len == 0) "end of file" else P.err_token });
    var at = @min(p.pos, text.len);
    if (at > 0 and (at == text.len or std.mem.eql(u8, P.err_token, "newline"))) at -= 1;
    const from = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |k| k + 1 else 0;
    const to = std.mem.indexOfScalarPos(u8, text, from, '\n') orelse text.len;
    if (!interactive) u.errf("{s}`{s}'\n", .{ where, text[from..to] });
}

fn runText(text0: []const u8, feeder: ?*Feeder, first_line: u32) u8 {
    var buf = u.Vec(u8).init(A);
    buf.pushSlice(text0);
    // function bodies stay in use: their tree and source text are kept
    var keep_text = feeder != null;
    defer if (!keep_text) buf.deinit();
    run_depth += 1;
    defer run_depth -= 1;
    var start: usize = 0;
    var st: u8 = last_status;
    var base_line: u32 = first_line;
    const bad: u8 = if (zsh_mode) 1 else 2; // the status of syntax errors
    while (true) {
        if (flow == .exit_ or flow == .return_ or flow == .discard) break;
        P.unclosed = 0;
        P.any_func_name = bash_mode and !posix or zsh_mode;
        P.zsh = zsh_mode;
        var p = P.Parser.init(buf.items[start..]);
        p.aliases = if (aliasesOn()) aliasLookup else null;
        if (zsh_mode) {
            if (C.galiases.count() > 0 and aliasesOn()) p.any_alias = C.globalAlias;
            p.comments = !interactive or feeder == null or Z.opt(.interactivecomments);
        }
        p.line = base_line;
        var arena = takeArena();
        const functions = P.functions;
        defer {
            if (cur_cmd) |n| {
                // the EXIT trap may still ask for it
                if (trap_exit != null and run_depth == 1) cur_cmd_text = nodeText(A, n);
                cur_cmd = null;
            }
            if (P.functions == functions) giveArena(&arena) else keep_text = true;
        }
        const parsed = blk: {
            const outer = P.A;
            P.A = arena.allocator();
            defer P.A = outer;
            break :blk p.parseComplete();
        } catch |e| {
            if (e == error.Incomplete) {
                if (feeder) |f| {
                    pending_text = buf.items[start..];
                    const more = f.fill(&buf, false);
                    pending_text = "";
                    if (more) continue;
                    if (f.aborted) {
                        f.aborted = false;
                        last_status = 130;
                        buf.items.len = 0;
                        start = 0;
                        continue;
                    }
                }
                syntaxError(&p, buf.items[start..], true);
                st = bad;
                last_status = bad;
                if (interactive and feeder != null and B.editing()) {
                    buf.items.len = 0;
                    start = 0;
                    continue;
                }
                if (interactive) break;
                if (!posix and run_depth > 1) return bad;
                flow = .exit_;
                flow_n = bad;
                return bad;
            }
            syntaxError(&p, buf.items[start..], false);
            st = bad;
            last_status = bad;
            if (!interactive or zsh_mode and run_depth > 1) {
                if (!posix and run_depth > 1) return bad;
                flow = .exit_;
                flow_n = bad;
                return bad;
            }
            // interactive: drop the rest of the line and go on
            const eol = std.mem.indexOfScalarPos(u8, buf.items, start, '\n') orelse buf.items.len;
            start = @min(eol + 1, buf.items.len);
            continue;
        };
        if (parsed == null) {
            if (feeder) |f| {
                // nothing but empty lines so far: the next one starts a command
                if (f.fill(&buf, true)) continue;
                if (f.aborted) {
                    f.aborted = false;
                    last_status = 130;
                    continue;
                }
            }
            break;
        }
        if (feeder != null and p.ended_by_eof) {
            // the command ended only because the buffer did; more input may continue it
            pending_text = buf.items[start..];
            const more = feeder.?.fill(&buf, false);
            pending_text = "";
            if (more) continue;
        }
        const consumed: usize = @intCast(@as(isize, @intCast(p.pos)) - p.delta);
        if (opt_v) u.err(buf.items[start .. start + @min(consumed, buf.items.len - start)]);
        start += consumed;
        base_line = p.line;
        if (interactive and bash_mode and feeder != null) if (getVar("PS0")) |ps| u.err(B.promptText(A, ps));
        if (interactive and zsh_mode and feeder != null) {
            const typed = std.mem.trim(u8, buf.items[start - @min(consumed, start) .. @min(start, buf.items.len)], "\n");
            C.hook("preexec", &.{ typed, typed, typed });
        }
        if (!opt_n or interactive) st = execNode(parsed.?);
        if (flow == .discard and zsh_mode and run_depth == 1 and (!interactive or in_subshell)) {
            flow = .exit_;
            if (last_status == 0) last_status = 1;
            flow_n = last_status;
            st = last_status;
        }
        if (flow == .discard and (run_depth == 1 or posix)) {
            flow = .none;
            if (last_status == 0 or posix) last_status = 1;
            st = last_status;
            if (bash_mode and opt_e and !interactive) {
                flow = .exit_;
                flow_n = st;
            }
            if (interactive and (bash_mode or zsh_mode) and feeder != null) {
                // the rest of what was typed goes with it
                if (st == 130) u.err("\n");
                start = buf.items.len;
            }
        }
        checkTraps();
        reapBg();
        if (opt_t and flow == .none and run_depth == 1 and !interactive) break;
        if (flow != .none) {
            if (flow == .discard and run_depth == 1) flow = .none else break;
        }
        if (feeder != null and start >= buf.items.len) {
            // everything consumed: the next command needs a fresh prompt
            buf.items.len = 0;
            start = 0;
        }
    }
    return st;
}

fn runExitTrap() void {
    if (trap_exit) |cmd| {
        trap_exit = null;
        const saved = last_status;
        const sf = flow;
        const sfn = flow_n;
        flow = .none;
        _ = evalAs("trap", cmd);
        if (!bash_mode or flow != .exit_) {
            flow = sf;
            flow_n = sfn;
        }
        last_status = saved;
    }
}

fn initShell() void {
    pos_args = u.Vec([]const u8).init(A);
    shell_pid = @intCast(c.getpid());
    start_time = u.nowSecs();
    seconds.start = Seconds.now();
    _ = linux.getrandom(std.mem.asBytes(&rand_state), 4, 0);
    rand_state &= 0x7fffffff;
    test_applet.shell_test = testHook;
    @import("printf.zig").bash_mode = true;
    for (u.raw_env) |kv| {
        const p = kv orelse continue;
        const s = std.mem.sliceTo(p, 0);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (!validName(s[0..eq])) continue;
        vars.put(A, A.dupe(u8, s[0..eq]) catch continue, .{ .val = A.dupe(u8, s[eq + 1 ..]) catch continue, .exported = true }) catch {};
    }
    // PWD must name the current directory
    var buf: [u.PATH_MAX]u8 = undefined;
    const g = linux.getcwd(&buf, buf.len);
    if (u.ok(g)) {
        const cwd = std.mem.sliceTo(&buf, 0);
        var ok = false;
        if (getVar("PWD")) |w| {
            if (w.len > 0 and w[0] == '/') {
                const s1 = u.stat(w, true);
                const s2 = u.stat(".", true);
                if (s1 != null and s2 != null and s1.?.ino == s2.?.ino and s1.?.dev == s2.?.dev) ok = true;
            }
        }
        if (!ok) {
            _ = setVar("PWD", cwd);
            if (vars.getPtr("PWD")) |p| {
                p.exported = true;
                u.setEnv("PWD", p.val);
            }
        }
    }
    _ = setVar("OPTIND", "1");
    if (!vars.contains("PATH")) _ = setVar("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
}

var cmd_string_mode = false;
var from_stdin = false;
pub var login_shell = false;

pub fn runApplet(args: []const []const u8) u8 {
    initShell();
    return runArgs(args);
}

/// The version of bash whose features the shell has.
pub const bash_version = "5.2.37(1)-cmdbox";

pub fn setArrayVar(name: []const u8, list: []const []const u8) void {
    const v = getOrCreateVar(name) orelse return;
    const ar = newArr(false);
    var buf: [16]u8 = undefined;
    for (list, 0..) |x, i| arrPut(ar, u.bufPrint(&buf, "{d}", .{i}) catch "", x);
    setArr(v, ar);
}
fn setDefault(name: []const u8, value: []const u8) void {
    if (!vars.contains(name)) _ = setVar(name, value);
}

/// The way to call this shell again, for $BASH.
fn bashPath() []const u8 {
    const me = std.mem.sliceTo(u.raw_argv[0], 0);
    if (std.mem.eql(u8, u.basename(me), "bash")) {
        if (std.mem.indexOfScalar(u8, me, '/') != null) return me;
        if (findCmd(A, "bash", getVar("PATH") orelse "")) |p| return p;
    }
    return u.selfExe();
}

/// The parameters that zsh starts with.
fn zshDefaults() void {
    const arch = @tagName(@import("builtin").cpu.arch);
    const machine = if (std.mem.eql(u8, arch, "x86")) "i686" else arch;
    var host: [65]u8 = @splat(0);
    _ = c.gethostname(&host, 64);
    const h = std.mem.sliceTo(&host, 0);
    for ([_][2][]const u8{
        .{ "IFS", " \t\n\x00" },     .{ "ZSH_VERSION", Z.version },      .{ "ZSH_PATCHLEVEL", "cmdbox" },   .{ "NULLCMD", "cat" },
        .{ "READNULLCMD", "more" },  .{ "WORDCHARS", "*?_-.[]~=/&;!#$%^(){}<>" }, .{ "HOST", h },     .{ "CPUTYPE", machine },
        .{ "MACHTYPE", machine },    .{ "OSTYPE", "linux-gnu" },         .{ "VENDOR", "pc" },              .{ "HISTSIZE", "30" },
        .{ "SAVEHIST", "0" },        .{ "KEYTIMEOUT", "40" },            .{ "LISTMAX", "100" },            .{ "MAILCHECK", "60" },
        .{ "PS2", "%_> " },          .{ "PS3", "?# " },                  .{ "PS4", "+%N:%i> " },           .{ "TMPPREFIX", "/tmp/zsh" },
        .{ "TIMEFMT", "%J  %U user %S system %P cpu %*E total" },       .{ "ZSH_ARGZERO", arg0 },         .{ "OPTIND", "1" },
        .{ "PS1", "%m%# " },         .{ "SPROMPT", "zsh: correct '%R' to '%r' [nyae]? " },
    }) |x| {
        // PS1 and the like may come from outside
        if (vars.contains(x[0]) and (x[0][0] == 'P' or std.mem.eql(u8, x[0], "HISTSIZE") or std.mem.eql(u8, x[0], "TMPPREFIX") or std.mem.eql(u8, x[0], "READNULLCMD") or std.mem.eql(u8, x[0], "NULLCMD"))) continue;
        const out = if (vars.get(x[0])) |v| v.exported and std.mem.eql(u8, x[0], "HOST") else false;
        dropVar(x[0]);
        if (out) _ = markExport(x[0], x[1]) else _ = setVar(x[0], x[1]);
    }
    if (std.mem.startsWith(u8, getVar("PS1") orelse "", "\\")) _ = setVar("PS1", "%m%# "); // from a bash
    if (c.getpwuid(c.getuid())) |pw| {
        if (!vars.contains("LOGNAME")) _ = markExport("LOGNAME", std.mem.span(pw.*.pw_name));
        if (!vars.contains("HOME")) _ = markExport("HOME", std.mem.span(pw.*.pw_dir));
    }
    for ([_][]const u8{ "OPTIND", "SHLVL", "HISTSIZE", "SAVEHIST", "KEYTIMEOUT", "LISTMAX", "MAILCHECK" }) |x| if (vars.getPtr(x)) |v| {
        v.integer = true;
    };
    var buf: [24]u8 = undefined;
    const level = parseInt(getVar("SHLVL") orelse "0") orelse 0;
    _ = markExport("SHLVL", u.bufPrint(&buf, "{d}", .{@max(level, 0) + 1}) catch "1");
    var arena = takeArena();
    defer giveArena(&arena);
    const a = arena.allocator();
    if (!vars.contains("FPATH")) _ = setVar("FPATH", "/usr/local/share/zsh/site-functions:/usr/share/zsh/site-functions:/usr/share/zsh/5.9/functions");
    for ([_][2][]const u8{ .{ "PATH", "path" }, .{ "FPATH", "fpath" }, .{ "CDPATH", "cdpath" }, .{ "MANPATH", "manpath" }, .{ "MODULE_PATH", "module_path" }, .{ "FIGNORE", "fignore" }, .{ "MAILPATH", "mailpath" }, .{ "PSVAR", "psvar" } }) |x| Z.tie(a, x[0], x[1], ":");
    aliases.put(A, own("run-help"), own("man")) catch {};
    aliases.put(A, own("which-command"), own("whence")) catch {};
}

/// A startup file: /etc/NAME, then .NAME of the user.
fn zshStartup(name: []const u8) void {
    if (flow != .none) return;
    if (Z.opt(.globalrcs) or std.mem.eql(u8, name, "zshenv")) {
        const path = std.mem.concat(A, u8, &.{ "/etc/", name }) catch return;
        const got = sourceIfThere(path);
        // without a file that does it: what all login shells read
        if (!got and std.mem.eql(u8, name, "zprofile")) {
            const on = Z.on;
            const as = Z.emulation;
            Z.emulate("sh", false);
            _ = sourceIfThere("/etc/profile");
            Z.on = on;
            Z.emulation = as;
            Z.syncOptions();
        }
    }
    if (flow != .none or !Z.opt(.rcs)) return;
    _ = sourceIfThere(std.mem.concat(A, u8, &.{ getVar("ZDOTDIR") orelse homeOf("") orelse return, "/.", name }) catch return);
}

pub fn runZsh(args: []const []const u8) u8 {
    zsh_mode = true;
    posix = false;
    P.zsh = true;
    @import("printf.zig").shell_escapes = true;
    arg0 = "zsh";
    const me = std.mem.sliceTo(u.raw_argv[0], 0);
    if (me.len > 0 and !std.mem.startsWith(u8, u.basename(me), "cmdbox")) arg0 = me;
    login_shell = me[0] == '-';
    initShell();
    zshDefaults();
    Z.syncOptions();

    var cmd: ?[]const u8 = null;
    var wants_cmd = false;
    var read_stdin = false;
    var set_i: ?bool = null;
    var i: usize = 0;
    options: while (i < args.len and args[i].len > 0 and (args[i][0] == '-' or args[i][0] == '+')) {
        const w = args[i];
        const on = w[0] == '-';
        i += 1;
        if (w.len == 1 or std.mem.eql(u8, w, "--")) break;
        if (std.mem.startsWith(u8, w, "--")) {
            const o = w[2..];
            if (std.mem.eql(u8, o, "version")) {
                u.outf("zsh {s} (cmdbox)\n", .{Z.version});
                return 0;
            }
            if (std.mem.eql(u8, o, "help")) {
                u.out("Usage: zsh [OPTION]... [ARG]...\n  -c        take the first argument as a command\n  -i        interactive\n  -l        login shell\n  -s        commands from standard input\n  -f        no startup files\n  -o NAME   set an option (see `setopt' and `set -o')\n  --emulate MODE, --version, --help\n");
                return 0;
            }
            if (std.mem.eql(u8, o, "emulate") and i < args.len) {
                Z.emulate(args[i], true);
                i += 1;
                continue;
            }
            const f = Z.findOption(o) orelse {
                u.errf("zsh: no such option: {s}\n", .{o});
                return 1;
            };
            Z.setOpt(f.opt, f.value);
            continue;
        }
        for (w[1..], 1..) |ch, k| switch (ch) {
            'c' => wants_cmd = true,
            's' => read_stdin = true,
            'i' => set_i = on,
            'l' => login_shell = on,
            'b' => break :options,
            'o' => {
                var name = w[k + 1 ..];
                if (name.len == 0) {
                    if (i >= args.len) return C.run(A, &.{ "set", if (on) "-o" else "+o" }) orelse 0;
                    name = args[i];
                    i += 1;
                }
                const f = Z.findOption(name) orelse {
                    u.errf("zsh: no such option: {s}\n", .{name});
                    return 1;
                };
                if (f.opt == .login) login_shell = f.value == on else if (f.opt == .interactive) set_i = f.value == on else Z.setOpt(f.opt, f.value == on);
                break;
            },
            else => {
                const l = Z.optionLetter(ch) orelse {
                    u.errf("zsh: bad option: -{c}\n", .{ch});
                    return 1;
                };
                Z.setOpt(l.opt, l.value == on);
            },
        };
    }
    if (wants_cmd) {
        if (i >= args.len) {
            u.err("zsh: string expected after -c\n");
            return 1;
        }
        cmd = args[i];
        i += 1;
        if (i < args.len) {
            arg0 = args[i];
            script_name = arg0;
            i += 1;
        }
    }
    var text: []const u8 = cmd orelse "";
    const from_file = cmd == null and !read_stdin and i < args.len;
    if (from_file) {
        const path = args[i];
        i += 1;
        text = readWhole(path) orelse {
            const there = u.stat(path, true) != null;
            u.errf("zsh: can't open input file: {s}\n", .{path});
            return if (there) 126 else 127;
        };
        if (u.isDir(path)) {
            u.errf("zsh: can't open input file: {s}\n", .{path});
            return 126;
        }
        arg0 = path;
        script_name = path;
    }
    _ = setVar("ZSH_ARGZERO", arg0);
    setArgs(ownArgs(args[i..]));
    from_stdin = cmd == null and !from_file;
    interactive = set_i orelse (from_stdin and u.isTty(0) and u.isTty(2));
    cmd_mode = cmd != null;
    if (cmd) |t| _ = setVar("ZSH_EXECUTION_STRING", t);
    Z.on[@intFromEnum(Z.Opt.interactive)] = interactive;
    Z.on[@intFromEnum(Z.Opt.login)] = login_shell;
    Z.on[@intFromEnum(Z.Opt.shinstdin)] = from_stdin;
    Z.on[@intFromEnum(Z.Opt.zle)] = interactive and B.editing();
    opt_history = interactive;
    setupSignals();
    Z.on[@intFromEnum(Z.Opt.monitor)] = jc;
    Z.syncOptions();

    const shown = script_name;
    script_name = "zsh";
    zshStartup("zshenv");
    if (login_shell) zshStartup("zprofile");
    if (interactive) zshStartup("zshrc");
    if (login_shell) zshStartup("zlogin");
    script_name = shown;
    last_status = 0;
    var st: u8 = 0;
    contexts.push(if (cmd_mode) "cmdarg" else "toplevel");
    if (flow == .none) {
        if (from_stdin) {
            if (interactive) B.loadHistory();
            var f = Feeder{};
            st = if (interactive) runText("", &f, 1) else runScriptStdin(&f);
        } else st = runText(text, null, 1);
    }
    if (flow == .exit_) st = @intCast(flow_n & 0xff);
    flow = .none;
    last_status = st;
    runExitTrap();
    if (zsh_mode) @import("sh_zmods.zig").atExit();
    if (flow == .exit_) st = @intCast(flow_n & 0xff);
    flow = .none;
    if (login_shell) {
        if (Z.opt(.rcs)) _ = sourceIfThere(std.mem.concat(A, u8, &.{ getVar("ZDOTDIR") orelse homeOf("") orelse "", "/.zlogout" }) catch "");
        if (Z.opt(.rcs) and Z.opt(.globalrcs)) _ = sourceIfThere("/etc/zlogout");
    }
    flow = .none;
    C.hook("zshexit", &.{});
    if (interactive and from_stdin) B.saveHistory();
    return st;
}

pub fn runBash(args0: []const []const u8) u8 {
    bash_mode = true;
    @import("printf.zig").shell_escapes = true;
    posix = false;
    arg0 = "bash";
    const me = std.mem.sliceTo(u.raw_argv[0], 0);
    if (me.len > 0 and !std.mem.startsWith(u8, u.basename(me), "cmdbox")) arg0 = me;
    login_shell = me[0] == '-';
    initShell();

    const arch = @tagName(@import("builtin").cpu.arch);
    const machine = if (std.mem.eql(u8, arch, "x86")) "i686" else arch;
    const triple = std.mem.concat(A, u8, &.{ machine, "-pc-linux-gnu" }) catch "";
    var host: [65]u8 = @splat(0);
    _ = c.gethostname(&host, 64);
    _ = setVar("BASH", bashPath());
    _ = setVar("BASH_VERSION", bash_version);
    setArrayVar("BASH_VERSINFO", &.{ "5", "2", "37", "1", "release", triple });
    if (vars.getPtr("BASH_VERSINFO")) |v| v.readonly = true;
    _ = setVar("IFS", " \t\n");
    setDefault("HOSTNAME", std.mem.sliceTo(&host, 0));
    _ = setVar("HOSTTYPE", machine);
    _ = setVar("MACHTYPE", triple);
    _ = setVar("OPTERR", "1");
    setDefault("PS4", "+ ");
    if (vars.getPtr("IFS")) |v| v.exported = false;
    var buf: [24]u8 = undefined;
    const level = parseInt(getVar("SHLVL") orelse "0") orelse 0;
    _ = markExport("SHLVL", u.bufPrint(&buf, "{d}", .{@max(level, 0) + 1}) catch "1");
    importFunctions();

    // long options come first
    var args = args0;
    var norc = false;
    var noprofile = false;
    var rcfile: []const u8 = "";
    while (args.len > 0 and args[0].len > 2 and std.mem.startsWith(u8, args[0], "--")) : (args = args[1..]) {
        const o = args[0][2..];
        const eq = std.mem.eql;
        if (eq(u8, o, "version")) {
            u.outf("cmdbox bash, version {s} ({s})\nA shell compatible with GNU bash, part of cmdbox. License: MPL-2.0\n", .{ bash_version, triple });
            return 0;
        } else if (eq(u8, o, "help")) {
            u.out(B.usage);
            return 0;
        } else if (eq(u8, o, "login")) {
            login_shell = true;
        } else if (eq(u8, o, "norc")) {
            norc = true;
        } else if (eq(u8, o, "noprofile")) {
            noprofile = true;
        } else if (eq(u8, o, "noediting")) {
            B.no_editing = true;
        } else if (eq(u8, o, "posix")) {
            posix = true;
        } else if (eq(u8, o, "verbose")) {
            opt_v = true;
        } else if (eq(u8, o, "rcfile") or eq(u8, o, "init-file")) {
            if (args.len < 2) {
                u.errf("bash: --{s}: option requires an argument\n", .{o});
                return 2;
            }
            args = args[1..];
            rcfile = args[0];
        } else {
            u.errf("bash: {s}: invalid option\n{s}", .{ args[0], B.usage });
            return 2;
        }
    }
    startup = .{ .norc = norc, .noprofile = noprofile, .rcfile = rcfile };
    return runArgs(args);
}
var startup: struct { norc: bool = false, noprofile: bool = false, rcfile: []const u8 = "" } = .{};

/// Functions of an outer bash (`export -f`) come as BASH_FUNC_name%%=() { ... }.
fn importFunctions() void {
    for (u.raw_env) |kv| {
        const s = std.mem.sliceTo(kv orelse continue, 0);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (!std.mem.startsWith(u8, s, "BASH_FUNC_") or !std.mem.endsWith(u8, s[0..eq], "%%")) continue;
        const name = s["BASH_FUNC_".len .. eq - 2];
        const body = s[eq + 1 ..];
        if (!std.mem.startsWith(u8, body, "() {")) continue;
        // only a definition, nothing that would run
        const text = std.mem.concat(A, u8, &.{ name, " ", body, "\n" }) catch continue;
        P.any_func_name = true;
        var p = P.Parser.init(text);
        const list = (p.parseComplete() catch continue) orelse continue;
        if (list.children.len != 1 or list.children[0].kind != .funcdef or list.ops[0] == '&') continue;
        if (std.mem.trim(u8, text[@min(p.pos, text.len)..], " \t\n").len > 0) continue;
        _ = execNode(list.children[0]);
        if (funcs.getKey(name)) |k| {
            func_exported.put(A, k, {}) catch {};
            func_source.put(A, k, "environment") catch {};
        }
    }
}

fn sourceIfThere(path: []const u8) bool {
    if (path.len == 0 or !u.ok(linux.access(u.zstr(path), 4)) or u.isDir(path)) return false;
    const text = readWhole(path) orelse return false;
    _ = sourceText(text, own(path));
    if (flow == .return_) flow = .none;
    return true;
}
fn homeFile(name: []const u8) []const u8 {
    return std.mem.concat(A, u8, &.{ homeOf("") orelse return "", "/", name }) catch "";
}
/// The value of BASH_ENV or ENV is expanded and names a file.
fn sourceNamed(variable: []const u8) void {
    const v = getVar(variable) orelse return;
    if (v.len > 0) _ = sourceIfThere(expandOne(A, v, true) catch return);
}

/// The files that are read before the first command.
fn readStartupFiles() void {
    if (!bash_mode) return;
    const saved = last_status;
    defer last_status = saved;
    if (login_shell and !startup.noprofile) {
        _ = sourceIfThere("/etc/profile");
        for ([_][]const u8{ ".bash_profile", ".bash_login", ".profile" }) |name| if (!posix or name.len == 8) {
            if (flow != .none or sourceIfThere(homeFile(name))) break;
        };
    } else if (interactive and !login_shell and !posix and !startup.norc) {
        _ = sourceIfThere(if (startup.rcfile.len > 0) startup.rcfile else homeFile(".bashrc"));
    }
    if (posix and interactive) sourceNamed("ENV");
    if (!interactive and !posix) sourceNamed("BASH_ENV");
}

fn interactiveDefaults() void {
    if (!interactive or !bash_mode) return;
    _ = shoptSet("expand_aliases", true);
    setDefault("PS1", "\\s-\\v\\$ ");
    setDefault("PS2", "> ");
    opt_history = true;
    opt_H = true;
    if (!B.no_editing) opt_emacs = true;
    setDefault("HISTFILE", homeFile(if (posix) ".sh_history" else ".bash_history"));
    setDefault("HISTSIZE", "500");
}

fn runArgs(args: []const []const u8) u8 {
    var cmd_string: ?[]const u8 = null;
    var read_stdin = false;
    var force_interactive = false;
    var i: usize = 0;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "-") and bash_mode) {
            i += 1;
            break;
        }
        if (a.len < 2 or (a[0] != '-' and a[0] != '+')) break;
        const on = a[0] == '-';
        i += 1;
        for (a[1..]) |ch| {
            switch (ch) {
                'c' => cmd_string = "",
                's' => read_stdin = true,
                'i' => force_interactive = true,
                'l' => login_shell = on,
                'o' => {
                    if (i >= args.len) {
                        listSetOpts(!on);
                        return 0;
                    }
                    if (!setNamedOpt(args[i], on)) {
                        serr("{s}: invalid option name", .{args[i]});
                        return 2;
                    }
                    i += 1;
                },
                'O' => if (bash_mode) {
                    if (i >= args.len) {
                        _ = builtinShopt(A, &.{if (on) "-s" else "-u"});
                        return 0;
                    }
                    if (!shoptSet(args[i], on)) {
                        serr("{s}: invalid shell option name", .{args[i]});
                        return 2;
                    }
                    i += 1;
                },
                else => if (!setOpt(ch, on)) {
                    if (bash_mode) {
                        u.errf("bash: {c}{c}: invalid option\n{s}", .{ a[0], ch, B.usage });
                    } else serr("Illegal option {c}{c}", .{ a[0], ch });
                    return 2;
                },
            }
        }
    }
    if (login_shell) _ = shoptSet("login_shell", true);
    var st: u8 = 0;
    if (cmd_string != null) {
        if (i >= args.len) {
            serr("-c: option requires an argument", .{});
            return 2;
        }
        const text = args[i];
        cmd_mode = true;
        cmd_string_mode = true;
        i += 1;
        if (i < args.len) {
            arg0 = args[i];
            i += 1;
        }
        setArgs(ownArgs(args[i..]));
        if (bash_mode) _ = setVar("BASH_EXECUTION_STRING", text);
        interactive = force_interactive;
        interactiveDefaults();
        setupSignals();
        readStartupFiles();
        if (flow == .none) st = runText(text, null, 1);
    } else if (i < args.len and !read_stdin) {
        var path = args[i];
        if (bash_mode and u.stat(path, true) == null and std.mem.indexOfScalar(u8, path, '/') == null) {
            if (findCmdAny(A, path, getVar("PATH") orelse "")) |p| path = p;
        }
        arg0 = path;
        setArgs(ownArgs(args[i + 1 ..]));
        if (bash_mode and u.isDir(path)) {
            u.errf("bash: {s}: Is a directory\n", .{path});
            return 126;
        }
        const text = readWhole(path) orelse {
            const there = u.stat(path, true) != null;
            u.errf("{s}: {s}: {s}\n", .{ if (bash_mode) "bash" else "sh", path, if (there) "Permission denied" else "No such file or directory" });
            return if (there) 126 else 127;
        };
        if (bash_mode and looksBinary(path)) {
            u.errf("bash: {s}: cannot execute binary file\n", .{path});
            return 126;
        }
        interactive = force_interactive;
        interactiveDefaults();
        setupSignals();
        readStartupFiles();
        frames.push(.{ .name = "main", .source = path, .line = 0 });
        cur_source = path;
        if (flow == .none) st = runText(text, null, 1);
    } else {
        setArgs(ownArgs(args[i..]));
        from_stdin = true;
        interactive = force_interactive or (u.isTty(0) and u.isTty(2));
        interactiveDefaults();
        setupSignals();
        readStartupFiles();
        if (interactive and bash_mode) B.loadHistory();
        var f = Feeder{};
        if (flow != .none) {} else if (interactive) {
            st = runText("", &f, 1);
            if (bash_mode and flow == .none) u.err(if (login_shell) "logout\n" else "exit\n");
        } else st = runScriptStdin(&f);
        if (interactive and bash_mode) B.saveHistory();
    }
    if (flow == .exit_) st = @intCast(flow_n & 0xff);
    flow = .none;
    last_status = st;
    runExitTrap();
    if (zsh_mode) @import("sh_zmods.zig").atExit();
    if (flow == .exit_) st = @intCast(flow_n & 0xff);
    if (login_shell and interactive and !startup.noprofile) {
        flow = .none;
        _ = sourceIfThere(homeFile(".bash_logout"));
    }
    return st;
}

fn runScriptStdin(f: *Feeder) u8 {
    // read lazily line by line so that commands sharing stdin see the rest of the input
    const saved_interactive = interactive;
    interactive = false;
    defer interactive = saved_interactive;
    return runText("", f, 1);
}

fn setupSignals() void {
    if (interactive) {
        setSignal(2, if (bash_mode or zsh_mode) .catch_ else .ign);
        setSignal(3, .ign);
        setSignal(15, .ign);
        jcInit();
        opt_m = jc;
    }
}
