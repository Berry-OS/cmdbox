// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_bash.zig - the interactive side of bash: prompts, history, completion, help
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const S = @import("sh.zig");
const E = @import("sh_edit.zig");
const C = @import("sh_zcmd.zig");
const L = @import("sh_zle.zig");
const Z = @import("sh_zsh.zig");
const c = @cImport({
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("pwd.h");
    @cInclude("grp.h");
});
const Allocator = std.mem.Allocator;
const same = u.same;

pub const usage =
    \\Usage:  bash [long option] [option] [file [argument ...]]
    \\        bash [long option] [option] -c command [name [argument ...]]
    \\Long options:
    \\  --help  --init-file FILE  --login  --noediting  --noprofile  --norc
    \\  --posix  --rcfile FILE  --verbose  --version
    \\Options:
    \\  -c -i -l -s  and those of `set' (-o NAME) and `shopt' (-O NAME)
    \\
;

// ===================== prompts =====================
fn clock(a: Allocator, format: []const u8) []const u8 {
    return clockAt(a, format, u.nowSecs());
}
fn clockAt(a: Allocator, format: []const u8, when: i64) []const u8 {
    var t: c.time_t = @intCast(when);
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    var buf: [256]u8 = undefined;
    const n = c.strftime(&buf, buf.len, u.zstr(format).ptr, &tm);
    return a.dupe(u8, buf[0..n]) catch "";
}

/// \w and \W, as short as PROMPT_DIRTRIM asks.
fn promptDir(a: Allocator, last_only: bool) []const u8 {
    const cwd = S.curDir(a);
    const short = S.tildeAbbrev(a, cwd, false);
    if (last_only) return if (same(short, "~") or same(cwd, "/")) short else u.basename(cwd);
    const keep = S.parseInt(S.getVar("PROMPT_DIRTRIM") orelse "0") orelse 0;
    if (keep <= 0) return short;
    var i = short.len;
    var n: i64 = 0;
    while (i > 0) {
        i -= 1;
        if (short[i] == '/') {
            n += 1;
            if (n == keep) break;
        }
    }
    const lead: []const u8 = if (short[0] == '~') "~/..." else "...";
    if (n < keep or i <= 1) return short;
    return std.mem.concat(a, u8, &.{ lead, short[i..] }) catch short;
}

/// The backslash escapes of a prompt, then the usual expansions; \[ and \] become \x01 and \x02.
fn promptMarked(a: Allocator, text: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            o.push(text[i]);
            continue;
        }
        i += 1;
        const part: []const u8 = switch (text[i]) {
            'a' => "\x07",
            'e' => "\x1b",
            'n' => "\n",
            'r' => "\r",
            '[' => "\x01",
            ']' => "\x02",
            'd' => clock(a, "%a %b %d"),
            't' => clock(a, "%H:%M:%S"),
            'T' => clock(a, "%I:%M:%S"),
            '@' => clock(a, "%I:%M %p"),
            'A' => clock(a, "%H:%M"),
            'D' => blk: {
                if (i + 1 >= text.len or text[i + 1] != '{') break :blk "\\D";
                const end = std.mem.indexOfScalarPos(u8, text, i, '}') orelse break :blk "\\D";
                const f = text[i + 2 .. end];
                i = end;
                break :blk clock(a, if (f.len == 0) "%X" else f);
            },
            'h', 'H' => blk: {
                var buf: [65]u8 = @splat(0);
                _ = c.gethostname(&buf, 64);
                const host = std.mem.sliceTo(&buf, 0);
                break :blk a.dupe(u8, if (text[i] == 'H') host else host[0 .. std.mem.indexOfScalar(u8, host, '.') orelse host.len]) catch "";
            },
            'j' => u.allocPrint(a, "{d}", .{S.jobs.items.len}) catch "",
            'l' => if (c.ttyname(0)) |t| a.dupe(u8, u.basename(std.mem.span(t))) catch "tty" else "tty",
            's' => blk: {
                const name = u.basename(S.arg0);
                break :blk if (name.len > 1 and name[0] == '-') name[1..] else name;
            },
            'u' => if (c.getpwuid(c.geteuid())) |pw| a.dupe(u8, std.mem.span(pw.*.pw_name)) catch "" else "I have no name!",
            'v' => S.bash_version[0..3],
            'V' => S.bash_version[0..6],
            'w' => promptDir(a, false),
            'W' => promptDir(a, true),
            '!', '#' => u.allocPrint(a, "{d}", .{hist_first + hist.items.len}) catch "",
            '$' => if (c.geteuid() == 0) "#" else "$",
            '\\' => "\\",
            '0'...'7' => blk: {
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 3 and i < text.len and text[i] >= '0' and text[i] <= '7') : (n += 1) {
                    v = v * 8 + (text[i] - '0');
                    i += 1;
                }
                i -= 1;
                break :blk a.dupe(u8, &.{@as(u8, @truncate(v))}) catch "";
            },
            else => text[i - 1 .. i + 1],
        };
        // what comes from an escape is not expanded again
        for (part) |ch| {
            if (ch == '$' or ch == '`' or ch == '\\') o.push('\\');
            o.push(ch);
        }
    }
    if (!S.shoptGet("promptvars")) return o.items;
    const saved = S.last_status;
    defer S.last_status = saved;
    return S.quotedText(a, o.items);
}

/// The text of a prompt as it is printed, also for ${name@P}.
pub fn promptText(a: Allocator, text: []const u8) []const u8 {
    var o = u.Vec(u8).init(a);
    for (promptMarked(a, text)) |ch| if (ch != 1 and ch != 2) o.push(ch);
    return o.items;
}

/// $PROMPT_COMMAND: one command, or an array of them.
pub fn promptCommand() void {
    if (!S.vars.contains("PROMPT_COMMAND")) return;
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    const saved = S.last_status;
    for (S.arrayValues(arena.allocator(), "PROMPT_COMMAND")) |cmd| {
        const text = arena.allocator().dupe(u8, cmd) catch continue;
        _ = S.evalString(text);
        S.last_status = saved;
    }
}

// ===================== reading commands =====================
pub var no_editing = false;

/// Is there a terminal that a line can be edited on?
pub fn editing() bool {
    if (no_editing or !u.isTty(0) or !S.zsh_mode and !u.isTty(2)) return false;
    const t = S.getVar("TERM") orelse "dumb";
    return t.len > 0 and !same(t, "dumb");
}

const Command = union(enum) { line: []const u8, interrupt, eof };
var line_arena = u.Arena.init(u.alloc);
var eof_count: i64 = 0;

pub fn historyText(i: usize) []const u8 {
    return hist.items[i].text;
}
/// Was the last command not put into the history?
pub fn lastSkipped() bool {
    return skipped;
}
pub fn historyLen() usize {
    return hist.items.len;
}

/// One line for the shell; it stays valid until the next call.
pub fn readCommand(first: bool) Command {
    _ = line_arena.reset(.{ .retain_with_limit = 65536 });
    const a = line_arena.allocator();
    if (first) commandDone();
    while (true) {
        if (S.zsh_mode or S.shoptGet("checkwinsize")) if (@import("term.zig").size()) |sz| {
            _ = S.setVar("COLUMNS", u.allocPrint(a, "{d}", .{sz.col}) catch "80");
            _ = S.setVar("LINES", u.allocPrint(a, "{d}", .{sz.row}) catch "24");
        };
        const text0 = S.getVar(if (first) "PS1" else "PS2") orelse "";
        const prompt = if (S.zsh_mode) C.promptMarked(a, text0) else promptMarked(a, text0);
        const right = if (S.zsh_mode and first) C.promptMarked(a, S.getVar("RPROMPT") orelse "") else "";
        const initial = if (S.zsh_mode and first) C.pushed_line else "";
        C.pushed_line = "";
        const got: E.Result = if (S.zsh_mode) switch (L.read(.{ .prompt = prompt, .right = right, .initial = initial, .first = first, .before = S.pending_text })) {
            .line => |x| .{ .line = x },
            .interrupt => .interrupt,
            .eof => .eof,
        } else E.read(a, prompt, initial, .{ .complete = completeLine, .historyCount = historyLen, .history = historyText });
        switch (got) {
            .interrupt => {
                if (!first) return .interrupt;
                S.last_status = 130;
                continue;
            },
            .eof => {
                const tries = if (S.zsh_mode) @as(i64, if (Z.opt(.ignoreeof)) 10 else 0) else if (S.getVar("IGNOREEOF")) |v| S.parseInt(v) orelse 10 else 0;
                if (first and eof_count < tries) {
                    eof_count += 1;
                    u.errf("\nUse \"{s}\" to leave the shell.\n", .{if (S.login_shell) "logout" else "exit"});
                    continue;
                }
                u.err("\n");
                return .eof;
            },
            .line => |text| {
                eof_count = 0;
                var line = text;
                if (S.opt_H) switch (expandHistory(a, text)) {
                    .same => {},
                    .failed => continue,
                    .shown => |t| {
                        // :p only prints and remembers
                        u.errf("{s}\n", .{t});
                        addHistory(t, first);
                        continue;
                    },
                    .changed => |t| {
                        u.errf("{s}\n", .{t});
                        line = t;
                    },
                };
                if (S.opt_history) addHistory(line, first);
                return .{ .line = line };
            },
        }
    }
}

/// read -e
pub fn readEdited(a: Allocator, prompt: []const u8, initial: []const u8) ?[]const u8 {
    return switch (E.read(a, prompt, initial, .{ .complete = completeLine, .historyCount = historyLen, .history = historyText })) {
        .line => |t| t,
        else => null,
    };
}

// ===================== history =====================
const Entry = struct { text: []const u8, time: i64, took: i64 = 0 };
var hist = u.Vec(Entry).init(u.alloc);
var hist_first: usize = 1; // the number of the oldest one
var hist_new: usize = 0; // how many are not in the file yet
var hist_read: usize = 0; // lines of the file that have been read
var skipped = false; // the last command was not kept

fn forget(i: usize) void {
    u.alloc.free(hist.items[i].text);
    std.mem.copyForwards(Entry, hist.items[i..], hist.items[i + 1 ..]);
    hist.items.len -= 1;
}
fn limit(name: []const u8) ?usize {
    const v = S.parseInt(S.getVar(name) orelse return null) orelse return null;
    return if (v < 0) null else @intCast(v);
}
fn append(text: []const u8, time: i64) void {
    hist.push(.{ .text = u.alloc.dupe(u8, text) catch return, .time = time });
    const max = limit("HISTSIZE") orelse return;
    while (hist.items.len > max) {
        forget(0);
        hist_first += 1;
    }
}
fn controls(word: []const u8) bool {
    var it = std.mem.splitScalar(u8, S.getVar("HISTCONTROL") orelse "", ':');
    while (it.next()) |x| if (same(x, word) or same(x, "ignoreboth") and !same(word, "erasedups")) return true;
    return false;
}

/// Is the line inside of something that goes on, so that no ";" may follow it?
fn joins(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, " \t");
    if (t.len == 0 or std.mem.indexOf(u8, text, "<<") != null) return "\n";
    var quotes: usize = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) switch (t[i]) {
        '\\' => i += 1,
        '\'', '"' => {
            const q = t[i];
            quotes += 1;
            while (i + 1 < t.len and t[i + 1] != q) i += 1;
            if (i + 1 >= t.len) return "\n"; // an open quote
            i += 1;
        },
        '#' => if (i == 0 or t[i - 1] == ' ') return "\n",
        else => {},
    };
    if (std.mem.indexOfScalar(u8, "|&;({", t[t.len - 1]) != null) return " ";
    const last = t[(if (std.mem.lastIndexOfAny(u8, t, " \t\n;")) |k| k + 1 else 0)..];
    for ([_][]const u8{ "do", "then", "else", "in", "if", "while", "until", "elif", "!" }) |w| if (same(w, last)) return " ";
    return if (t[t.len - 1] == ')' and std.mem.indexOf(u8, t, "case ") != null) " " else "; ";
}

/// Remember a line; `first` is false for the lines after the first one of a command.
pub fn addHistory(line: []const u8, first: bool) void {
    if (!first) {
        if (skipped or hist.items.len == 0 or line.len == 0) return;
        const e = &hist.items[hist.items.len - 1];
        const cut = std.mem.endsWith(u8, e.text, "\\");
        const joint = if (cut and !S.zsh_mode) "" else if (S.zsh_mode or S.shoptGet("lithist")) "\n" else joins(e.text);
        const text = std.mem.concat(u.alloc, u8, &.{ e.text[0 .. e.text.len - @intFromBool(cut and !S.zsh_mode)], joint, line }) catch return;
        u.alloc.free(e.text);
        e.text = text;
        return;
    }
    skipped = true;
    if (std.mem.trim(u8, line, " \t\n").len == 0) return;
    if (S.zsh_mode) return zshHistory(line);
    if (line[0] == ' ' and controls("ignorespace")) return;
    const n = hist.items.len;
    if (n > 0 and same(hist.items[n - 1].text, line) and controls("ignoredups")) return;
    var it = std.mem.splitScalar(u8, S.getVar("HISTIGNORE") orelse "", ':');
    while (it.next()) |pat| if (pat.len > 0 and (S.fnm(pat, line) or same(pat, "&") and n > 0 and same(hist.items[n - 1].text, line))) return;
    skipped = false;
    if (controls("erasedups")) {
        var i = hist.items.len;
        while (i > 0) {
            i -= 1;
            if (same(hist.items[i].text, line)) forget(i);
        }
    }
    append(line, u.nowSecs());
    hist_new += 1;
}

fn historyFile() ?[]const u8 {
    const f = S.getVar("HISTFILE") orelse return null;
    return if (f.len > 0) f else null;
}
fn stamp(line: []const u8) ?i64 {
    if (line.len < 2 or line[0] != '#') return null;
    return std.fmt.parseInt(i64, line[1..], 10) catch null;
}
fn readFile(path: []const u8, from: usize) bool {
    const text = S.readWhole(path) orelse return false;
    defer u.alloc.free(text);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var n: usize = 0;
    var time: i64 = 0;
    while (it.next()) |line| {
        n += 1;
        if (n <= from) continue;
        if (stamp(line)) |t| {
            time = t;
            continue;
        }
        if (line.len > 0) append(line, time);
        time = 0;
    }
    hist_read = n;
    return true;
}
fn writeFile(path: []const u8, from: usize, add: bool) bool {
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    const times = S.getVar("HISTTIMEFORMAT") != null;
    for (hist.items[from..]) |e| {
        if (times and e.time > 0) {
            o.push('#');
            u.putUint(&o, @intCast(e.time), 10, 0, '0');
            o.push('\n');
        }
        o.pushSlice(e.text);
        o.push('\n');
    }
    const f = u.File.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = add, .TRUNC = !add }, 0o600) orelse return false;
    defer f.close();
    return f.write(o.items);
}
/// Keeps the last `max` commands of the file.
fn shorten(path: []const u8, max: usize) void {
    const text = S.readWhole(path) orelse return;
    defer u.alloc.free(text);
    var from = std.mem.trimEnd(u8, text, "\n").len;
    const end = from;
    var n: usize = 0;
    while (from > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..from], '\n')) |k| k + 1 else 0;
        const is_stamp = stamp(text[start..from]) != null;
        if (n == max and !is_stamp) break;
        if (!is_stamp) n += 1;
        from = start -| 1;
        if (start == 0) return; // it is short enough
    }
    if (from == 0 and max > 0) return;
    const f = u.File.open(path, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600) orelse return;
    defer f.close();
    if (max > 0 and from < end) {
        _ = f.write(text[from + 1 .. end]);
        _ = f.write("\n");
    }
}
/// The options of zsh decide what is kept.
fn zshHistory(line0: []const u8) void {
    if (Z.opt(.incappendhistory) or Z.opt(.incappendhistorytime) or Z.opt(.sharehistory)) saveHistory();
    var line = line0;
    if (line[0] == ' ' and Z.opt(.histignorespace)) return;
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    if (Z.opt(.histreduceblanks) and std.mem.indexOfAny(u8, line, "'\"\\`\n") == null) {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        while (it.next()) |w| {
            if (o.items.len > 0) o.push(' ');
            o.pushSlice(w);
        }
        line = o.items;
    }
    const first = line[0..(std.mem.indexOfScalar(u8, line, ' ') orelse line.len)];
    if (Z.opt(.histnostore) and (same(first, "history") or same(first, "fc"))) return;
    const n = hist.items.len;
    if (n > 0 and same(hist.items[n - 1].text, line) and (Z.opt(.histignoredups) or Z.opt(.histignorealldups))) return;
    skipped = false;
    if (Z.opt(.histignorealldups)) {
        var i = n;
        while (i > 0) {
            i -= 1;
            if (same(hist.items[i].text, line)) forget(i);
        }
    }
    append(line, u.nowSecs());
    hist_new += 1;
    hist_running = true;
}
/// Before the next prompt: how long the last command took.
pub fn commandDone() void {
    if (hist_running and hist.items.len > 0) {
        const e = &hist.items[hist.items.len - 1];
        e.took = u.nowSecs() - e.time;
    }
    hist_running = false;
}
pub fn historyNext() usize {
    return hist_first - @intFromBool(!S.interactive) + hist.items.len;
}
pub fn historyEntry(n: i64) ?[]const u8 {
    const k = n - @as(i64, @intCast(hist_first));
    return if (k >= 0 and k < hist.items.len) hist.items[@intCast(k)].text else null;
}
pub fn historyNumbers(a: Allocator) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    var i = hist.items.len;
    while (i > 0) {
        i -= 1;
        o.push(number(a, hist_first + i));
    }
    return o.items;
}
/// Some bytes are written as 0x83 and the byte with bit 5 changed.
fn hidden(ch: u8) bool {
    return ch == 0 or ch >= 0x83 and ch <= 0xa2;
}
fn readZshFile(path: []const u8, from: usize) void {
    const all = S.readWhole(path) orelse return;
    defer u.alloc.free(all);
    const text = all[@min(from, all.len)..];
    defer hist_read = all.len;
    var line = u.Vec(u8).init(u.alloc);
    defer line.deinit();
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == 0x83 and i + 1 < text.len) {
            i += 1;
            line.push(text[i] ^ 32);
            continue;
        }
        if (text[i] != '\n') {
            line.push(text[i]);
            continue;
        }
        const t = line.items;
        if (t.len > 0 and t[t.len - 1] == '\\') {
            t[t.len - 1] = '\n';
            continue;
        }
        var cmd: []const u8 = t;
        var time: i64 = 0;
        var took: i64 = 0;
        if (std.mem.startsWith(u8, t, ": ")) if (std.mem.indexOfScalar(u8, t, ';')) |k| if (std.mem.indexOfScalar(u8, t[0..k], ':') != null) {
            const s = std.mem.trimStart(u8, t[2..k], " ");
            if (std.fmt.parseInt(i64, s[0..(std.mem.indexOfScalar(u8, s, ':') orelse s.len)], 10)) |v| {
                time = v;
                took = S.parseInt(s[std.mem.indexOfScalar(u8, s, ':').? + 1 ..]) orelse 0;
                cmd = t[k + 1 ..];
            } else |_| {}
        };
        if (cmd.len > 0) {
            append(cmd, time);
            if (hist.items.len > 0) hist.items[hist.items.len - 1].took = took;
        }
        line.items.len = 0;
    }
}
fn writeZshFile(path: []const u8, first: usize, add: bool) void {
    const max = limit("SAVEHIST") orelse return;
    if (max == 0) return;
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    const long = Z.opt(.extendedhistory) or Z.opt(.sharehistory) or Z.opt(.incappendhistorytime);
    for (hist.items[first..]) |e| {
        if (long) {
            o.pushSlice(": ");
            u.putUint(&o, @intCast(@max(e.time, 0)), 10, 0, '0');
            o.push(':');
            u.putUint(&o, @intCast(@max(e.took, 0)), 10, 0, '0');
            o.push(';');
        }
        for (e.text) |ch| {
            if (ch == '\n') o.push('\\');
            if (hidden(ch)) {
                o.push(0x83);
                o.push(ch ^ 32);
            } else o.push(ch);
        }
        o.push('\n');
    }
    const old = if (add) S.readWhole(path) orelse "" else "";
    const f = u.File.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = add, .TRUNC = !add }, 0o600) orelse return;
    defer f.close();
    _ = f.write(o.items);
    if (hist_read >= old.len) hist_read = old.len + o.items.len;
    // well above the limit: keep only the newest
    const all = std.mem.concat(u.alloc, u8, &.{ old, o.items }) catch return;
    defer u.alloc.free(all);
    var count: usize = 0;
    var from = all.len;
    while (from > 0) : (from -= 1) if (all[from - 1] == '\n' and (from < 2 or all[from - 2] != '\\')) {
        if (count == max) break;
        count += 1;
    };
    if (from == 0 or std.mem.count(u8, all[0..from], "\n") < max / 5 + 1) return;
    const g = u.File.open(path, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600) orelse return;
    defer g.close();
    _ = g.write(all[from..]);
    hist_read = all.len - from;
}

pub fn loadHistory() void {
    if (S.zsh_mode) {
        if (historyFile()) |f| readZshFile(f, 0);
        hist_new = 0;
        return;
    }
    if (historyFile()) |f| _ = readFile(f, 0);
    hist_new = 0;
}
pub fn saveHistory() void {
    const f = historyFile() orelse return;
    if (hist_new == 0) return;
    if (S.zsh_mode) {
        writeZshFile(f, hist.items.len - @min(hist_new, hist.items.len), true);
        hist_new = 0;
        return;
    }
    // only what is new: the file may hold more than the memory, and other shells write it too
    const n = hist.items.len;
    if (writeFile(f, n - @min(hist_new, n), true)) if (limit("HISTFILESIZE")) |max| shorten(f, max);
    hist_new = 0;
}

pub fn builtinHistory(a: Allocator, args: []const []const u8) u8 {
    var i: usize = 0;
    var mode: u8 = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (same(args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..], 1..) |ch, k| switch (ch) {
            'c' => {
                while (hist.items.len > 0) forget(hist.items.len - 1);
                hist_first = 1;
                hist_new = 0;
                if (mode == 0) mode = 'c';
            },
            'd' => {
                const arg = if (k + 1 < args[i].len) args[i][k + 1 ..] else blk: {
                    i += 1;
                    break :blk if (i < args.len) args[i] else return S.builtinErr("history", "-d: option requires an argument", .{}, 2);
                };
                const dash = if (arg.len > 1) std.mem.indexOfScalarPos(u8, arg, 1, '-') else null;
                const lo = position(arg[0 .. dash orelse arg.len]);
                const hi = if (dash) |d| position(arg[d + 1 ..]) else lo;
                if (lo == null or hi == null or hi.? < lo.?) return S.builtinErr("history", "{s}: history position out of range", .{arg}, 1);
                for (lo.?..hi.? + 1) |_| forget(lo.?);
                return 0;
            },
            'a', 'n', 'r', 'w', 'p', 's' => mode = ch,
            else => return S.builtinErr("history", "-{c}: invalid option", .{ch}, 2),
        };
    }
    const rest = args[i..];
    switch (mode) {
        0 => {
            var from: usize = 0;
            if (rest.len > 0) {
                const n = S.parseInt(rest[0]) orelse return S.builtinErr("history", "{s}: numeric argument required", .{rest[0]}, 1);
                from = hist.items.len - @min(hist.items.len, @as(usize, @intCast(@max(n, 0))));
            }
            const fmt = S.getVar("HISTTIMEFORMAT") orelse "";
            for (hist.items[from..], from..) |e, k| u.outf("{d: >5}  {s}{s}\n", .{ hist_first + k, if (fmt.len > 0) clockAt(a, fmt, e.time) else "", e.text });
            return 0;
        },
        'c' => return 0,
        's' => {
            // this command itself is replaced by the text
            if (S.interactive and !skipped and hist.items.len > 0) {
                forget(hist.items.len - 1);
                hist_new -|= 1;
            }
            append(std.mem.join(a, " ", rest) catch "", u.nowSecs());
            hist_new += 1;
            return 0;
        },
        'p' => {
            for (rest) |x| switch (expandHistory(a, x)) {
                .same => u.outf("{s}\n", .{x}),
                .changed, .shown => |t| u.outf("{s}\n", .{t}),
                .failed => return 1,
            };
            return 0;
        },
        else => {
            const path = if (rest.len > 0) rest[0] else historyFile() orelse return 1;
            const n = hist.items.len;
            const okay = switch (mode) {
                'r' => readFile(path, 0),
                'n' => readFile(path, hist_read),
                'a' => writeFile(path, n - @min(hist_new, n), true),
                else => writeFile(path, 0, false),
            };
            if (mode == 'a' or mode == 'w') hist_new = 0;
            return if (okay) 0 else S.builtinErr("history", "{s}: cannot use the history file", .{path}, 1);
        },
    }
}
fn position(text: []const u8) ?usize {
    const v = S.parseInt(text) orelse return null;
    const n: i64 = @intCast(hist.items.len);
    const k = if (v < 0) n + v else v - @as(i64, @intCast(hist_first));
    return if (k >= 0 and k < n) @intCast(k) else null;
}
/// The entry that `spec` names: a number, or the start of the command.
fn findEntry(spec: []const u8) ?usize {
    if (S.parseInt(spec) != null) return position(spec);
    var i = hist.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.startsWith(u8, hist.items[i].text, spec)) return i;
    }
    return null;
}

// ----- fc of zsh
/// Histories that `fc -p` has put aside.
const Aside = struct { hist: u.Vec(Entry), first: usize, new: usize, read: usize, skipped: bool, file: ?[]const u8, size: ?[]const u8, save: ?[]const u8, level: ?usize };
var aside = u.Vec(Aside).init(u.alloc);
var hist_running = false; // the command of the last entry runs

fn pushHistory(file: []const u8, size: []const u8, save: []const u8, level: ?usize) void {
    const keep = struct {
        fn f(name: []const u8) ?[]const u8 {
            return if (S.getVar(name)) |v| S.own(v) else null;
        }
    }.f;
    aside.push(.{ .hist = hist, .first = hist_first, .new = hist_new, .read = hist_read, .skipped = skipped, .file = keep("HISTFILE"), .size = keep("HISTSIZE"), .save = keep("SAVEHIST"), .level = level });
    hist = u.Vec(Entry).init(u.alloc);
    hist_first = 1;
    hist_new = 0;
    hist_read = 0;
    skipped = true;
    hist_running = false;
    if (file.len > 0) _ = S.setVar("HISTFILE", file) else _ = S.unsetVar("HISTFILE");
    _ = S.setVar("HISTSIZE", size);
    _ = S.setVar("SAVEHIST", save);
}
fn popHistory() bool {
    if (aside.items.len == 0) return false;
    saveHistory();
    for (hist.items) |e| u.alloc.free(e.text);
    hist.deinit();
    const o = aside.items[aside.items.len - 1];
    aside.items.len -= 1;
    hist = o.hist;
    hist_first = o.first;
    hist_new = o.new;
    hist_read = o.read;
    skipped = o.skipped;
    for ([_][]const u8{ "HISTFILE", "HISTSIZE", "SAVEHIST" }, [_]?[]const u8{ o.file, o.size, o.save }) |name, value| {
        if (value) |v| {
            _ = S.setVar(name, v);
            u.alloc.free(v);
        } else _ = S.unsetVar(name);
    }
    return true;
}
/// The end of a function: `fc -a -p` was for it only.
pub fn leaveFunction(depth: usize) void {
    while (aside.items.len > 0) {
        const level = aside.items[aside.items.len - 1].level orelse return;
        if (level < depth or !popHistory()) return;
    }
}

pub fn zshFc(a: Allocator, name: []const u8, args: []const []const u8) u8 {
    const no = struct {
        fn f(comptime fmt: []const u8, values: anytype) u8 {
            S.warnFrom("fc", fmt, values);
            return 1;
        }
    }.f;
    var on: std.StaticBitSet(128) = .initEmpty();
    var editor: ?[]const u8 = null;
    var stamp_format: ?[]const u8 = null;
    var i: usize = 0;
    const known = if (same(name, "r")) "IlLnr" else if (same(name, "history")) "adDEfiLmnpPrt" else "aAdDeEfiIlLmnpPrRstW";
    while (i < args.len and args[i].len > 1 and args[i][0] == '-' and !std.ascii.isDigit(args[i][1])) : (i += 1) {
        if (same(args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..], 2..) |ch, k| {
            if (std.mem.indexOfScalar(u8, known, ch) == null) {
                S.warnFrom(name, "bad option: -{c}", .{ch});
                return 1;
            }
            on.set(ch);
            if (ch != 'e' and ch != 't') continue;
            const word = if (k < args[i].len) args[i][k..] else blk: {
                i += 1;
                if (i < args.len) break :blk args[i];
                S.warnFrom(name, "argument expected: -{c}", .{ch});
                return 1;
            };
            if (ch == 'e') editor = word else stamp_format = word;
            break;
        }
    }
    var rest = args[i..];
    const listing = on.isSet('l') or same(name, "history");
    if (on.isSet('p')) {
        const level: ?usize = if (on.isSet('a')) S.func_depth else null;
        if (rest.len == 0) {
            pushHistory("", "30", "0", level);
            return 0;
        }
        for (rest[1..], 0..) |x, k| {
            if (k > 1) return no("too many arguments", .{});
            if (S.parseInt(x) == null) return no("{s} must be an integer", .{if (k == 0) "HISTSIZE" else "SAVEHIST"});
        }
        const size = if (rest.len > 1) rest[1] else a.dupe(u8, S.getVar("HISTSIZE") orelse "30") catch return 1;
        const save = if (rest.len > 2) rest[2] else if (rest.len > 1) rest[1] else a.dupe(u8, S.getVar("SAVEHIST") orelse "0") catch return 1;
        pushHistory(rest[0], size, save, level);
        if (rest[0].len > 0) readZshFile(rest[0], 0);
        hist_new = 0;
        return 0;
    }
    if (on.isSet('P')) {
        if (rest.len > 0) return no("too many arguments", .{});
        return @intFromBool(!popHistory());
    }
    var pattern: ?[]const u8 = null;
    if (on.isSet('m') and rest.len > 0) {
        pattern = rest[0];
        rest = rest[1..];
    }
    if (on.isSet('R') or on.isSet('W') or on.isSet('A')) {
        const path = if (rest.len > 0) rest[0] else historyFile() orelse return 0;
        const n = hist.items.len;
        if (on.isSet('R')) {
            const new = hist_new;
            // the command that runs stays the last one
            const own = if (S.interactive and !skipped and n > 0) hist.items[n - 1] else null;
            if (own != null) hist.items.len -= 1;
            readZshFile(path, if (on.isSet('I')) hist_read else 0);
            if (own) |e| hist.push(e);
            hist_new = new;
        } else {
            writeZshFile(path, if (on.isSet('I')) n - @min(hist_new, n) else 0, on.isSet('A') or on.isSet('I'));
            if (on.isSet('I')) hist_new = 0;
        }
        return 0;
    }
    // old=new ...
    var changes = u.Vec([2][]const u8).init(a);
    while (rest.len > 0) : (rest = rest[1..]) {
        const eq = std.mem.indexOfScalar(u8, rest[0], '=') orelse break;
        if (eq == 0) return no("invalid replacement pattern: {s}", .{rest[0]});
        changes.push(.{ rest[0][0..eq], rest[0][eq + 1 ..] });
    }
    if (rest.len > 2) return no("too many arguments", .{});
    const oldest: i64 = @intCast(hist_first);
    const next: i64 = oldest + @as(i64, @intCast(hist.items.len));
    // the number of this command
    const own = S.interactive and !skipped and hist.items.len > 0;
    const cur = if (S.interactive and !own) next else next - 1;
    const newest = if (S.interactive) cur - 1 else cur;
    var ends = [2]?i64{ null, null };
    for (rest, 0..) |x, k| {
        const digits = @intFromBool(x.len > 0 and x[0] == '-');
        if (x.len > digits and std.ascii.isDigit(x[digits])) {
            var e: usize = digits;
            while (e < x.len and std.ascii.isDigit(x[e])) e += 1;
            const v = S.parseInt(x[0..e]) orelse 0;
            ends[k] = if (v < 0) @max(cur + v, oldest - 1, 0) else v;
        } else {
            var at = newest;
            while (at >= oldest) : (at -= 1) if (std.mem.startsWith(u8, historyEntry(at).?, x)) break;
            if (at < oldest) return no("event not found: {s}", .{x});
            ends[k] = at;
        }
    }
    var last = ends[1] orelse if (listing and (ends[0] orelse -1) < cur) @max(newest, oldest) else ends[0] orelse -1;
    const first = ends[0] orelse blk: {
        const f = @max(if (listing) @max(cur - 16, oldest - 1) else newest, 1);
        last = @max(last, f);
        break :blk f;
    };
    if (listing) return zshList(a, &on, stamp_format, first, last, changes.items, pattern, null);
    if (last >= cur and own) {
        last = cur - 1;
        if (first > last) return no("current history line would recurse endlessly, aborted", .{});
    }
    on.set('n');
    var text = u.Vec(u8).init(a);
    if (zshList(a, &on, null, first, last, changes.items, pattern, &text) != 0) return 1;
    const ed = if (same(name, "r") or on.isSet('s')) "-" else editor orelse S.getVar("FCEDIT") orelse S.getVar("EDITOR") orelse "vi";
    return runEdited(a, ed, text.items, same(ed, "-"));
}
fn zshList(a: Allocator, on: *const std.StaticBitSet(128), format0: ?[]const u8, from: i64, to: i64, changes: []const [2][]const u8, pattern: ?[]const u8, into: ?*u.Vec(u8)) u8 {
    const back = on.isSet('r');
    const first = if (back) to else from;
    const last = if (back) from else to;
    if (into != null and first > last) {
        S.warnFrom("fc", "history events can't be executed backwards, aborted", .{});
        return 1;
    }
    const oldest: i64 = @intCast(hist_first);
    const newest = oldest + @as(i64, @intCast(hist.items.len)) - 1;
    const up = first < last;
    var at = if (up) @max(first, oldest) else @min(first, newest);
    if (newest < oldest or at < oldest or at > newest or (if (up) at > last else at < last)) {
        if (first == last) S.warnFrom("fc", "no such event: {d}", .{first}) else S.warnFrom("fc", "no events in that range", .{});
        return 1;
    }
    const format: ?[]const u8 = format0 orelse if (on.isSet('i')) "%Y-%m-%d %H:%M" else if (on.isSet('E')) "%f.%-m.%Y %H:%M" else if (on.isSet('f')) "%-m/%f/%Y %H:%M" else if (on.isSet('d')) "%H:%M" else null;
    var done = false;
    while (at >= oldest and at <= newest and (if (up) at <= last else at >= last)) : (at += if (up) 1 else -1) {
        const e = hist.items[@intCast(at - oldest)];
        var text = e.text;
        if (pattern) |p| if (!S.fnm(p, text)) continue;
        for (changes) |x| {
            if (std.mem.indexOf(u8, text, x[0]) == null) continue;
            done = true;
            text = std.mem.replaceOwned(u8, a, text, x[0], x[1]) catch text;
        }
        if (changes.len == 0) done = true;
        if (into) |o| {
            o.pushSlice(text);
            o.push('\n');
            continue;
        }
        if (!on.isSet('n')) u.outf("{d: >5}  ", .{@as(u64, @intCast(at))});
        if (format) |f| u.outf("{s}  ", .{@import("sh_zcmd.zig").strftime(a, f, e.time)});
        if (on.isSet('D')) u.outf("{d}:{d:0>2}  ", .{ @divTrunc(@max(e.took, 0), 60), @as(u64, @intCast(@mod(@max(e.took, 0), 60))) });
        u.outf("{s}\n", .{Z.nice(a, text, false)});
    }
    if (done) return 0;
    if (changes.len > 0) S.warnFrom("fc", "no substitutions performed", .{}) else if (pattern != null) S.warnFrom("fc", "no matching events found", .{});
    return 1;
}

pub fn builtinFc(a: Allocator, args: []const []const u8) u8 {
    var list = false;
    var plain = false;
    var reverse = false;
    var again = false;
    var editor: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-' and !std.ascii.isDigit(args[i][1])) : (i += 1) {
        for (args[i][1..]) |ch| switch (ch) {
            'l' => list = true,
            'n' => plain = true,
            'r' => reverse = true,
            's' => again = true,
            'e' => {
                i += 1;
                if (i >= args.len) return S.builtinErr("fc", "-e: option requires an argument", .{}, 2);
                editor = args[i];
                break;
            },
            else => return S.builtinErr("fc", "-{c}: invalid option", .{ch}, 2),
        };
    }
    var rest = args[i..];
    // the fc command itself does not count
    if (S.interactive and !skipped and hist.items.len > 0 and !list) {
        forget(hist.items.len - 1);
        hist_new -|= 1;
    }
    const n = hist.items.len - @intFromBool(S.interactive and !skipped and list and hist.items.len > 0);
    if (n == 0) return if (S.zsh_mode) S.builtinErr("fc", "no such event: 1", .{}, 1) else if (list) 0 else S.builtinErr("fc", "no command found", .{}, 1);
    if (again or editor != null and same(editor.?, "-")) {
        var change: ?[]const u8 = null;
        if (rest.len > 0 and std.mem.indexOfScalar(u8, rest[0], '=') != null) {
            change = rest[0];
            rest = rest[1..];
        }
        const at = if (rest.len > 0) findEntry(rest[0]) orelse return S.builtinErr("fc", "no command found", .{}, 1) else n - 1;
        var text = a.dupe(u8, hist.items[at].text) catch return 1;
        if (change) |ch| {
            const eq = std.mem.indexOfScalar(u8, ch, '=').?;
            text = std.mem.replaceOwned(u8, a, text, ch[0..eq], ch[eq + 1 ..]) catch text;
        }
        u.errf("{s}\n", .{text});
        addHistory(text, true);
        return S.evalString(text);
    }
    var lo = if (list) n -| 16 else n - 1;
    var hi = n - 1;
    if (rest.len > 0) {
        lo = findEntry(rest[0]) orelse return S.builtinErr("fc", "history specification out of range", .{}, 1);
        hi = if (list) n - 1 else lo;
    }
    if (rest.len > 1) hi = findEntry(rest[1]) orelse return S.builtinErr("fc", "history specification out of range", .{}, 1);
    if (lo > hi) {
        std.mem.swap(usize, &lo, &hi);
        reverse = !reverse;
    }
    if (list) {
        for (0..hi - lo + 1) |k| {
            const at = if (reverse) hi - k else lo + k;
            if (S.zsh_mode) (if (plain) u.outf("{s}\n", .{hist.items[at].text}) else u.outf("{d: >5}  {s}\n", .{ hist_first + at, hist.items[at].text })) else if (plain) u.outf("\t {s}\n", .{hist.items[at].text}) else u.outf("{d}\t {s}\n", .{ hist_first + at, hist.items[at].text });
        }
        return 0;
    }
    // edit and run
    var all = u.Vec(u8).init(a);
    for (hist.items[lo .. hi + 1]) |e| {
        all.pushSlice(e.text);
        all.push('\n');
    }
    return runEdited(a, editor orelse S.getVar("FCEDIT") orelse S.getVar("EDITOR") orelse "vi", all.items, false);
}
fn runEdited(a: Allocator, editor: []const u8, before: []const u8, as_is: bool) u8 {
    var text = before;
    if (!as_is) {
        var name: [40]u8 = undefined;
        const path = u.bufPrint(&name, "/tmp/{s}.{d}.{d}", .{ if (S.zsh_mode) "zsh" else "bash-fc", c.getpid(), u.nowMonoNanos() }) catch return 1;
        const f = u.File.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600) orelse return 1;
        _ = f.write(before);
        f.close();
        defer _ = linux.unlink(u.zstr(path));
        if (S.evalString(u.allocPrint(a, "{s} {s}", .{ editor, path }) catch return 1) != 0) return 1;
        text = S.readWhole(path) orelse return 1;
    }
    u.err(text);
    addHistory(std.mem.trimEnd(u8, text, "\n"), true);
    return S.evalString(text);
}

const Expanded = union(enum) { same, failed, changed: []const u8, shown: []const u8 };

fn eventMissing(what: []const u8) Expanded {
    u.errf("bash: {s}: event not found\n", .{what});
    return .failed;
}

/// !event:words:modifiers and ^old^new^
/// The line with its history references expanded, if there are any.
pub fn expandLine(a: Allocator, text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;
    return switch (expandHistory(a, text)) {
        .changed, .shown => |t| t,
        else => null,
    };
}
fn expandHistory(a: Allocator, text: []const u8) Expanded {
    if (std.mem.indexOfAny(u8, text, "!^") == null) return .same;
    if (text[0] == '^') {
        const t = if (text[text.len - 1] == '^' and text.len > 1) text[1 .. text.len - 1] else text[1..];
        const mid = std.mem.indexOfScalar(u8, t, '^') orelse return .same;
        if (hist.items.len == 0) return eventMissing(text);
        const last = hist.items[hist.items.len - 1].text;
        const k = std.mem.indexOf(u8, last, t[0..mid]) orelse {
            u.errf("bash: :s{s}: substitution failed\n", .{text});
            return .failed;
        };
        return .{ .changed = std.mem.concat(a, u8, &.{ last[0..k], t[mid + 1 ..], last[k + mid ..] }) catch return .failed };
    }
    var o = u.Vec(u8).init(a);
    var changed = false;
    var show = false;
    var dq = false;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '\\' and i + 1 < text.len) {
            o.pushSlice(text[i..][0..2]);
            i += 2;
            continue;
        }
        if (ch == '"') dq = !dq;
        if (ch == '\'' and !dq) {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '\'') orelse text.len - 1;
            o.pushSlice(text[i .. end + 1]);
            i = end + 1;
            continue;
        }
        const after: u8 = if (i + 1 < text.len) text[i + 1] else ' ';
        const before: u8 = if (i > 0) text[i - 1] else ' ';
        const special = before == '$' or before == '[' or before == '{' and i > 1 and text[i - 2] == '$';
        if (ch != '!' or std.mem.indexOfScalar(u8, " \t\n=(", after) != null or dq and after == '"' or special) {
            o.push(ch);
            i += 1;
            continue;
        }
        const start = i;
        i += 1;
        // which command
        var event: []const u8 = "";
        const n = hist.items.len;
        var at: ?usize = if (n > 0) n - 1 else null;
        if (after == '!') {
            i += 1;
        } else if (after == '#') {
            i += 1;
            event = a.dupe(u8, o.items) catch "";
        } else if (std.mem.indexOfScalar(u8, "$^*:", after) != null) {
            // the last command
        } else if (after == '?') {
            const end = std.mem.indexOfAnyPos(u8, text, i + 1, "?\n") orelse text.len;
            const part = text[i + 1 .. end];
            i = @min(end + 1, text.len);
            var k = n;
            at = while (k > 0) {
                k -= 1;
                if (std.mem.indexOf(u8, hist.items[k].text, part) != null) break k;
            } else null;
        } else {
            var end = i;
            while (end < text.len and std.mem.indexOfScalar(u8, " \t\n:;&()|<>\"$^*", text[end]) == null) end += 1;
            at = findEntry(text[i..end]);
            i = end;
        }
        if (after != '#') event = hist.items[at orelse return eventMissing(text[start..i])].text;
        // which words
        const words = splitWords(a, event);
        var j = i;
        if (j < text.len and text[j] == ':') j += 1;
        if (j < text.len and (std.ascii.isDigit(text[j]) or std.mem.indexOfScalar(u8, "^$*-", text[j]) != null and (j > i or text[j] != '-'))) {
            const last = words.len -| 1;
            var from: usize = 0;
            var to: usize = 0;
            if (text[j] == '*') {
                from = 1;
                to = last;
                j += 1;
            } else {
                from = wordNumber(text, &j, last) orelse 0;
                to = from;
                if (j < text.len and text[j] == '*') {
                    to = last;
                    j += 1;
                } else if (j < text.len and text[j] == '-') {
                    j += 1;
                    to = wordNumber(text, &j, last) orelse last -| 1;
                }
            }
            if (to >= words.len and !(from == 1 and words.len <= 1) or from > to + 1) {
                u.errf("bash: {s}: bad word specifier\n", .{text[i..j]});
                return .failed;
            }
            event = if (from > to or from >= words.len) "" else std.mem.join(a, " ", words[from .. to + 1]) catch "";
            i = j;
        }
        // changes
        while (i + 1 < text.len and text[i] == ':') {
            const m = text[i + 1];
            i += 2;
            const slash = std.mem.lastIndexOfScalar(u8, event, '/');
            const dot = std.mem.lastIndexOfScalar(u8, event, '.');
            switch (m) {
                'h' => if (slash) |s| {
                    event = event[0..@max(s, 1)];
                },
                't' => if (slash) |s| {
                    event = event[s + 1 ..];
                },
                'r' => if (dot) |d| {
                    event = event[0..d];
                },
                'e' => event = if (dot) |d| event[d..] else "",
                'p' => show = true,
                'q' => event = S.quoteAlways(a, event),
                's', 'g' => {
                    const all = m == 'g';
                    if (all and i < text.len and text[i] == 's') i += 1;
                    if (i >= text.len) return .failed;
                    const d = text[i];
                    const e1 = std.mem.indexOfScalarPos(u8, text, i + 1, d) orelse return .failed;
                    const e2 = std.mem.indexOfScalarPos(u8, text, e1 + 1, d) orelse text.len;
                    const old = text[i + 1 .. e1];
                    const new = text[e1 + 1 .. e2];
                    i = @min(e2 + 1, text.len);
                    const k = std.mem.indexOf(u8, event, old) orelse {
                        u.errf("bash: {s}: substitution failed\n", .{text[start..i]});
                        return .failed;
                    };
                    event = if (all and old.len > 0) std.mem.replaceOwned(u8, a, event, old, new) catch event else std.mem.concat(a, u8, &.{ event[0..k], new, event[k + old.len ..] }) catch event;
                },
                else => {
                    i -= 2;
                    break;
                },
            }
        }
        o.pushSlice(event);
        changed = true;
    }
    if (!changed) return .same;
    return if (show) .{ .shown = o.items } else .{ .changed = o.items };
}
fn wordNumber(text: []const u8, j: *usize, last: usize) ?usize {
    if (j.* >= text.len) return null;
    if (text[j.*] == '^' or text[j.*] == '$') {
        j.* += 1;
        return if (text[j.* - 1] == '^') 1 else last;
    }
    const from = j.*;
    while (j.* < text.len and std.ascii.isDigit(text[j.*])) j.* += 1;
    return std.fmt.parseInt(usize, text[from..j.*], 10) catch null;
}

// ===================== splitting a line =====================
/// The index after the word that starts at `from`, quotes included; an open one goes to the end.
fn wordEnd(t: []const u8, from: usize, breaks: []const u8) usize {
    var i = from;
    while (i < t.len) switch (t[i]) {
        ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => break,
        '\\' => i = @min(i + 2, t.len),
        '\'', '"' => {
            const q = t[i];
            i += 1;
            while (i < t.len and t[i] != q) i += if (t[i] == '\\' and q == '"') 2 else 1;
            i = @min(i + 1, t.len);
        },
        else => {
            if (std.mem.indexOfScalar(u8, breaks, t[i]) != null) break;
            i += 1;
        },
    };
    return i;
}
fn splitWords(a: Allocator, t: []const u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    var i: usize = 0;
    while (i < t.len) {
        if (std.ascii.isWhitespace(t[i])) {
            i += 1;
            continue;
        }
        var end = wordEnd(t, i, "");
        if (end == i) {
            // an operator
            while (end < t.len and std.mem.indexOfScalar(u8, ";&|<>()", t[end]) != null) end += 1;
        }
        o.push(t[i..end]);
        i = end;
    }
    return o.items;
}

/// The command around the cursor: its words up to there, the last one is being typed.
const Around = struct { words: [][]const u8, start: usize, redirected: bool };
fn around(a: Allocator, line: []const u8, breaks: []const u8) Around {
    var words = u.Vec([]const u8).init(a);
    var start = line.len;
    var redirected = false;
    var open = false; // is a word being typed?
    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (ch == ' ' or ch == '\t') {
            open = false;
            i += 1;
            continue;
        }
        if (ch == '<' or ch == '>') {
            redirected = true;
            open = false;
            i += 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, "\n;&|()", ch) != null or ch == '`') {
            words.items.len = 0;
            open = false;
            redirected = false;
            i += 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, breaks, ch) != null) {
            var end = i;
            while (end < line.len and std.mem.indexOfScalar(u8, breaks, line[end]) != null) end += 1;
            words.push(line[i..end]);
            i = end;
            open = false;
            continue;
        }
        const end = wordEnd(line, i, breaks);
        // $( starts a command of its own
        if (std.mem.lastIndexOf(u8, line[i..end], "$(")) |k| {
            words.items.len = 0;
            open = false;
            redirected = false;
            i += k + 2;
            continue;
        }
        start = i;
        open = true;
        const w = line[i..end];
        i = end;
        if (redirected and end < line.len) {
            redirected = false;
            continue;
        }
        // reserved words that a command follows
        if (words.items.len == 0 and end < line.len) {
            const goes_on = for ([_][]const u8{ "if", "then", "else", "elif", "while", "until", "do", "!", "{", "time", "sudo", "exec", "command", "builtin", "nohup", "env" }) |k| {
                if (same(k, w)) break true;
            } else std.mem.indexOfScalar(u8, w, '=') != null and breaks.len == 0;
            if (goes_on) continue;
        }
        words.push(w);
    }
    if (!open) {
        words.push("");
        start = line.len;
    }
    return .{ .words = words.items, .start = start, .redirected = redirected };
}
/// The text without its quotes; `quote` becomes the one that is still open.
fn unquote(a: Allocator, w: []const u8, quote: *u8) []const u8 {
    var o = u.Vec(u8).init(a);
    var q: u8 = 0;
    var i: usize = 0;
    while (i < w.len) : (i += 1) {
        const ch = w[i];
        if (q == '\'' and ch != '\'') {
            o.push(ch);
        } else if (ch == '\\' and i + 1 < w.len and (q == 0 or std.mem.indexOfScalar(u8, "\"\\$`", w[i + 1]) != null)) {
            i += 1;
            o.push(w[i]);
        } else if (ch == q and q != 0) {
            q = 0;
        } else if (q == 0 and (ch == '\'' or ch == '"')) {
            q = ch;
        } else o.push(ch);
    }
    quote.* = q;
    return o.items;
}
fn requote(a: Allocator, s: []const u8, quote: u8, tilde: bool) []const u8 {
    var o = u.Vec(u8).init(a);
    if (quote != 0) o.push(quote);
    for (s, 0..) |ch, i| {
        const special = switch (quote) {
            0 => std.mem.indexOfScalar(u8, " \t\n'\"\\|&;()<>!{}*[]?^$`#", ch) != null or ch == '~' and i == 0 and !tilde,
            '"' => std.mem.indexOfScalar(u8, "\"\\$`", ch) != null,
            else => false,
        };
        if (special) o.push('\\');
        o.push(ch);
    }
    return o.items;
}

// ===================== completion =====================
const Opts = struct { nospace: bool = false, filenames: bool = false, default: bool = false, bashdefault: bool = false, dirnames: bool = false, noquote: bool = false, nosort: bool = false, plusdirs: bool = false, fullquote: bool = false };
const Spec = struct {
    actions: []const u8 = "", // letters, see actionOf()
    words: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    func: ?[]const u8 = null,
    command: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    prefix: []const u8 = "",
    suffix: []const u8 = "",
    opts: Opts = .{},
};
var specs: std.StringHashMapUnmanaged(Spec) = .{};
var running: ?*Opts = null; // of the completion that calls a function, for compopt

const Action = struct { name: []const u8, ch: u8 };
const action_names = [_]Action{
    .{ .name = "alias", .ch = 'a' },    .{ .name = "arrayvar", .ch = 'y' }, .{ .name = "builtin", .ch = 'b' },
    .{ .name = "command", .ch = 'c' },  .{ .name = "directory", .ch = 'd' }, .{ .name = "enabled", .ch = 'b' },
    .{ .name = "export", .ch = 'e' },   .{ .name = "file", .ch = 'f' },      .{ .name = "function", .ch = 'F' },
    .{ .name = "group", .ch = 'g' },    .{ .name = "helptopic", .ch = 'b' }, .{ .name = "job", .ch = 'j' },
    .{ .name = "keyword", .ch = 'k' },  .{ .name = "setopt", .ch = 'S' },    .{ .name = "shopt", .ch = 'O' },
    .{ .name = "signal", .ch = 'G' },   .{ .name = "user", .ch = 'u' },      .{ .name = "variable", .ch = 'v' },
    .{ .name = "hostname", .ch = 'H' }, .{ .name = "service", .ch = 's' },   .{ .name = "binding", .ch = 'B' },
    .{ .name = "disabled", .ch = 'D' }, .{ .name = "running", .ch = 'j' },   .{ .name = "stopped", .ch = 'j' },
};

fn addNames(o: *u.Vec([]const u8), it: anytype, word: []const u8) void {
    var k = it;
    while (k.next()) |name| if (std.mem.startsWith(u8, name.*, word)) o.push(name.*);
}
fn addList(o: *u.Vec([]const u8), list: []const []const u8, word: []const u8) void {
    for (list) |x| if (std.mem.startsWith(u8, x, word)) o.push(x);
}
/// Names of files that start with `word`; the directory in it stays as it was written.
fn addFiles(a: Allocator, o: *u.Vec([]const u8), word: []const u8, dirs_only: bool, runnable: bool) void {
    const slash = if (std.mem.lastIndexOfScalar(u8, word, '/')) |k| k + 1 else 0;
    var dir: []const u8 = word[0..slash];
    if (dir.len > 0 and dir[0] == '~') {
        const e = std.mem.indexOfScalar(u8, dir, '/').?;
        if (S.homeOf(dir[1..e])) |h| dir = std.mem.concat(a, u8, &.{ h, dir[e..] }) catch dir;
    }
    var ents = u.Vec(u.DirEnt).init(a);
    if (!u.listDir(if (dir.len == 0) "." else dir, &ents)) return;
    const from = o.items.len;
    for (ents.items) |en| {
        const name = std.mem.sliceTo(en.name, 0);
        if (!std.mem.startsWith(u8, name, word[slash..]) or name[0] == '.' and slash == word.len) continue;
        const path = std.mem.concat(a, u8, &.{ dir, name }) catch continue;
        if (dirs_only and !u.isDir(path)) continue;
        if (runnable and !u.isDir(path) and !u.ok(linux.access(u.zstr(path), 1))) continue;
        o.push(std.mem.concat(a, u8, &.{ word[0..slash], name }) catch continue);
    }
    u.sort([]const u8, o.items[from..], {}, u.lessText);
}
fn addAction(a: Allocator, o: *u.Vec([]const u8), ch: u8, word: []const u8) void {
    const from = o.items.len;
    switch (ch) {
        'a' => addNames(o, S.aliases.keyIterator(), word),
        'F' => addNames(o, S.funcs.keyIterator(), word),
        'b' => addList(o, S.builtinNames(a), word),
        'k' => return addList(o, S.reserved_words[0..], word),
        'O' => return addList(o, S.shopt_names[0..], word),
        'S' => for (S.set_opts) |so| {
            if (std.mem.startsWith(u8, so.name, word)) o.push(so.name);
        },
        'G' => for (u.signals[1..]) |s| {
            const name = std.mem.concat(a, u8, &.{ "SIG", s }) catch continue;
            if (std.mem.startsWith(u8, name, word)) o.push(name);
        },
        'v', 'e', 'y' => {
            var it = S.vars.iterator();
            while (it.next()) |en| {
                if (!std.mem.startsWith(u8, en.key_ptr.*, word)) continue;
                if (ch == 'v' or ch == 'e' and en.value_ptr.exported or ch == 'y' and en.value_ptr.arr != null) o.push(en.key_ptr.*);
            }
        },
        'f' => return addFiles(a, o, word, false, false),
        'd' => return addFiles(a, o, word, true, false),
        'j' => for (S.jobs.items) |j| {
            if (std.mem.startsWith(u8, j.cmd, word)) o.push(j.cmd);
        },
        'u' => {
            c.setpwent();
            defer c.endpwent();
            while (c.getpwent()) |pw| {
                const name = std.mem.span(pw.*.pw_name);
                if (std.mem.startsWith(u8, name, word)) o.push(a.dupe(u8, name) catch continue);
            }
        },
        'g' => {
            c.setgrent();
            defer c.endgrent();
            while (c.getgrent()) |gr| {
                const name = std.mem.span(gr.*.gr_name);
                if (std.mem.startsWith(u8, name, word)) o.push(a.dupe(u8, name) catch continue);
            }
        },
        'c' => {
            if (std.mem.indexOfScalar(u8, word, '/') != null) return addFiles(a, o, word, false, true);
            for ("akFb") |x| addAction(a, o, x, word);
            var it = std.mem.splitScalar(u8, S.getVar("PATH") orelse "", ':');
            while (it.next()) |dir| {
                var ents = u.Vec(u.DirEnt).init(a);
                if (!u.listDir(if (dir.len == 0) "." else dir, &ents)) continue;
                for (ents.items) |en| {
                    const name = std.mem.sliceTo(en.name, 0);
                    if (!std.mem.startsWith(u8, name, word)) continue;
                    const path = u.zstr(std.mem.concat(a, u8, &.{ dir, "/", name }) catch continue);
                    defer u.alloc.free(path);
                    if (u.ok(linux.access(path, 1)) and !u.isDir(path)) o.push(name);
                }
            }
        },
        else => {},
    }
    u.sort([]const u8, o.items[from..], {}, u.lessText);
}

/// What a specification offers for `word`. `argv` is what its function or command gets.
fn generate(a: Allocator, spec: *Spec, word: []const u8, argv: ?[]const []const u8, status: *u8) []const []const u8 {
    var o = u.Vec([]const u8).init(a);
    const params: []const []const u8 = argv orelse (a.dupe([]const u8, &.{ "compgen", word, "" }) catch return &.{});
    for (spec.actions) |ch| addAction(a, &o, ch, word);
    if (spec.glob) |g| {
        const files = S.expandWords(a, &.{g}, false) catch &.{};
        addList(&o, files, word);
    }
    if (spec.words) |w| {
        var parts = u.Vec([]const u8).init(a);
        var it = std.mem.tokenizeAny(u8, w, S.getVar("IFS") orelse " \t\n");
        while (it.next()) |x| parts.push(x);
        addList(&o, S.expandWords(a, parts.items, false) catch &.{}, word);
    }
    if (spec.func) |f| if (S.funcs.get(f)) |body| {
        S.dropVar("COMPREPLY");
        var full = u.Vec([]const u8).init(a);
        full.push(f);
        full.pushSlice(params);
        const outer = running;
        running = &spec.opts;
        status.* = S.callFunction(body, full.items);
        running = outer;
        for (S.arrayValues(a, "COMPREPLY")) |x| o.push(a.dupe(u8, x) catch continue);
    };
    if (spec.command) |cmd| {
        var text = u.Vec(u8).init(a);
        text.pushSlice(cmd);
        for (params) |x| {
            text.push(' ');
            text.pushSlice(S.quoteAlways(a, x));
        }
        const out = S.cmdSubst(a, text.items) catch "";
        var it = std.mem.tokenizeScalar(u8, out, '\n');
        while (it.next()) |x| o.push(x);
    }
    if (spec.filter) |f| {
        const not = f.len > 0 and f[0] == '!';
        const pat = std.mem.replaceOwned(u8, a, f[@intFromBool(not)..], "&", word) catch f;
        var n: usize = 0;
        for (o.items) |x| if (S.fnm(pat, x) == not) {
            o.items[n] = x;
            n += 1;
        };
        o.items.len = n;
    }
    if (o.items.len == 0 and spec.opts.dirnames or spec.opts.plusdirs) addAction(a, &o, 'd', word);
    if (spec.prefix.len + spec.suffix.len > 0) for (o.items) |*x| {
        x.* = std.mem.concat(a, u8, &.{ spec.prefix, x.*, spec.suffix }) catch x.*;
    };
    return o.items;
}

fn setCompOpt(o: *Opts, name: []const u8, on: bool) bool {
    inline for (std.meta.fields(Opts)) |f| if (same(f.name, name)) {
        @field(o, f.name) = on;
        return true;
    };
    return false;
}

fn printSpec(a: Allocator, name: []const u8, s: Spec) void {
    var o = u.Vec(u8).init(a);
    o.pushSlice("complete");
    inline for (std.meta.fields(Opts)) |f| if (@field(s.opts, f.name)) o.pushSlice(" -o " ++ f.name);
    for (s.actions) |ch| {
        if (std.mem.indexOfScalar(u8, "abcdefgjksuv", ch) != null) {
            o.pushSlice(&.{ ' ', '-', ch });
        } else for (action_names) |x| if (x.ch == ch) {
            o.pushSlice(" -A ");
            o.pushSlice(x.name);
            break;
        };
    }
    const Part = struct { flag: []const u8, text: ?[]const u8 };
    for ([_]Part{
        .{ .flag = " -G ", .text = s.glob },    .{ .flag = " -W ", .text = s.words },
        .{ .flag = " -P ", .text = if (s.prefix.len > 0) s.prefix else null }, .{ .flag = " -S ", .text = if (s.suffix.len > 0) s.suffix else null },
        .{ .flag = " -X ", .text = s.filter },  .{ .flag = " -C ", .text = s.command },
    }) |p| if (p.text) |t| {
        o.pushSlice(p.flag);
        o.pushSlice(S.quoteAlways(a, t));
    };
    if (s.func) |f| {
        o.pushSlice(" -F ");
        o.pushSlice(f);
    }
    u.outf("{s} {s}\n", .{ o.items, name });
}

pub fn builtinComplete(a: Allocator, args: []const []const u8, gen: bool) u8 {
    const cmd: []const u8 = if (gen) "compgen" else "complete";
    var s = Spec{};
    var actions = u.Vec(u8).init(a);
    var print = false;
    var remove = false;
    var names = u.Vec([]const u8).init(a);
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (same(args[i], "--")) {
            i += 1;
            break;
        }
        var k: usize = 1;
        while (k < args[i].len) : (k += 1) {
            const ch = args[i][k];
            switch (ch) {
                'p' => print = true,
                'r' => remove = true,
                'D', 'E', 'I' => names.push(switch (ch) {
                    'D' => "-D",
                    'E' => "-E",
                    else => "-I",
                }),
                'a', 'b', 'c', 'd', 'e', 'f', 'g', 'j', 'k', 's', 'u', 'v' => actions.push(ch),
                'A', 'G', 'W', 'F', 'C', 'X', 'P', 'S', 'o', 'V' => {
                    const arg = if (k + 1 < args[i].len) args[i][k + 1 ..] else blk: {
                        i += 1;
                        if (i < args.len) break :blk args[i];
                        S.serr("{s}: -{c}: option requires an argument", .{ cmd, ch });
                        return 2;
                    };
                    k = args[i].len;
                    switch (ch) {
                        'A' => for (action_names) |x| {
                            if (same(x.name, arg)) {
                                actions.push(x.ch);
                                break;
                            }
                        } else {
                            S.serr("{s}: {s}: invalid action name", .{ cmd, arg });
                            return 2;
                        },
                        'G' => s.glob = arg,
                        'W' => s.words = arg,
                        'F' => s.func = arg,
                        'C' => s.command = arg,
                        'X' => s.filter = arg,
                        'P' => s.prefix = arg,
                        'S' => s.suffix = arg,
                        'o' => if (!setCompOpt(&s.opts, arg, true)) {
                            S.serr("{s}: {s}: invalid option name", .{ cmd, arg });
                            return 2;
                        },
                        else => {},
                    }
                },
                else => {
                    S.serr("{s}: -{c}: invalid option", .{ cmd, ch });
                    return 2;
                },
            }
        }
    }
    s.actions = actions.items;
    if (gen) {
        const word = if (i < args.len) args[i] else "";
        var st: u8 = 0;
        const list = generate(a, &s, word, null, &st);
        for (list) |x| u.outf("{s}\n", .{x});
        return @intFromBool(list.len == 0);
    }
    names.pushSlice(args[i..]);
    if (remove) {
        if (names.items.len == 0) specs = .{};
        var st: u8 = 0;
        for (names.items) |n| if (!specs.remove(n)) {
            st = 1;
        };
        return st;
    }
    if (print or args.len == 0) {
        if (names.items.len == 0) {
            var it = specs.iterator();
            while (it.next()) |en| printSpec(a, en.key_ptr.*, en.value_ptr.*);
            return 0;
        }
        var st: u8 = 0;
        for (names.items) |n| if (specs.get(n)) |x| printSpec(a, n, x) else {
            S.serr("complete: {s}: no completion specification", .{n});
            st = 1;
        };
        return st;
    }
    if (names.items.len == 0) {
        S.serr("complete: usage: complete [-pr] [-o option] [-A action] [-W wordlist] [-F function] [name ...]", .{});
        return 2;
    }
    // it outlives this command
    inline for (.{ "words", "glob", "func", "command", "filter" }) |f| if (@field(s, f)) |t| {
        @field(s, f) = S.own(t);
    };
    s.actions = S.own(s.actions);
    s.prefix = S.own(s.prefix);
    s.suffix = S.own(s.suffix);
    for (names.items) |n| {
        if (specs.getPtr(n)) |old| old.* = s else specs.put(u.alloc, S.own(n), s) catch return 1;
    }
    return 0;
}

pub fn builtinCompopt(args: []const []const u8) u8 {
    var i: usize = 0;
    var names = args.len;
    while (names > 0 and args[names - 1].len > 0 and args[names - 1][0] != '-' and args[names - 1][0] != '+' and (names < 2 or !same(args[names - 2], "-o") and !same(args[names - 2], "+o"))) names -= 1;
    if (names == args.len and running == null) return S.builtinErr("compopt", "not currently executing completion function", .{}, 1);
    while (i < names) : (i += 1) {
        if (args[i].len != 2 or args[i][1] != 'o' or i + 1 >= names) continue;
        const on = args[i][0] == '-';
        i += 1;
        if (names == args.len) {
            if (!setCompOpt(running.?, args[i], on)) return S.builtinErr("compopt", "{s}: invalid option name", .{args[i]}, 2);
        } else for (args[names..]) |n| if (specs.getPtr(n)) |s| {
            _ = setCompOpt(&s.opts, args[i], on);
        };
    }
    return 0;
}

fn number(a: Allocator, v: usize) []const u8 {
    return u.allocPrint(a, "{d}", .{v}) catch "0";
}

/// The candidates of the function or command that `complete` set for a command.
fn programmed(a: Allocator, line: []const u8, spec: *Spec, name: []const u8, status: *u8) struct { list: []const []const u8, start: usize } {
    var br: [2]u8 = undefined;
    var n: usize = 0;
    const set = S.getVar("COMP_WORDBREAKS") orelse "=:";
    for ("=:") |ch| if (std.mem.indexOfScalar(u8, set, ch) != null) {
        br[n] = ch;
        n += 1;
    };
    const w = around(a, line, br[0..n]);
    const v = S.getOrCreateVar("COMP_WORDS") orelse return .{ .list = &.{}, .start = w.start };
    const ar = S.newArr(false);
    for (w.words, 0..) |x, i| S.arrPut(ar, number(a, i), x);
    S.setArr(v, ar);
    _ = S.setVar("COMP_CWORD", number(a, w.words.len - 1));
    _ = S.setVar("COMP_LINE", line);
    _ = S.setVar("COMP_POINT", number(a, line.len));
    _ = S.setVar("COMP_TYPE", "9");
    _ = S.setVar("COMP_KEY", "9");
    const cur = w.words[w.words.len - 1];
    const prev = if (w.words.len > 1) w.words[w.words.len - 2] else "";
    const list = generate(a, spec, cur, &.{ name, cur, prev }, status);
    for ([_][]const u8{ "COMP_WORDS", "COMP_CWORD", "COMP_LINE", "COMP_POINT", "COMP_TYPE", "COMP_KEY" }) |x| S.dropVar(x);
    return .{ .list = list, .start = w.start };
}

pub fn completeLine(a: Allocator, full: []const u8, pos: usize) E.Completion {
    const line = full[0..pos];
    var w = around(a, line, "");
    const raw = w.words[w.words.len - 1];
    var quote: u8 = 0;
    const word = unquote(a, raw, &quote);
    var names = u.Vec([]const u8).init(a);
    var files = true;
    var opts = Opts{};
    var plain = false; // no quoting

    // $name and ${name
    if (quote != '\'') if (std.mem.lastIndexOfScalar(u8, raw, '$')) |d| {
        const brace = d + 1 < raw.len and raw[d + 1] == '{';
        const from = d + 1 + @as(usize, @intFromBool(brace));
        const part = raw[from..];
        const all_name = for (part) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_') break false;
        } else true;
        if (all_name) {
            addAction(a, &names, 'v', part);
            var items = u.Vec(E.Item).init(a);
            for (names.items) |x| items.push(.{ .insert = x, .show = x, .end = if (brace) "}" else if (quote == 0) " " else "" });
            return .{ .start = w.start + from, .items = items.items };
        }
    };
    if (word.len > 0 and word[0] == '~' and std.mem.indexOfScalar(u8, word, '/') == null) {
        var users = u.Vec([]const u8).init(a);
        addAction(a, &users, 'u', word[1..]);
        for (users.items) |x| names.push(std.mem.concat(a, u8, &.{ "~", x }) catch continue);
        plain = true;
        opts.nospace = true;
        files = false;
    } else if (w.redirected) {
        addAction(a, &names, 'f', word);
    } else if (w.words.len == 1) {
        addAction(a, &names, 'c', word);
        files = std.mem.indexOfScalar(u8, word, '/') != null;
        if (names.items.len == 0) {
            addAction(a, &names, 'd', word);
            files = true;
        }
    } else {
        var q: u8 = 0;
        const cmd = unquote(a, w.words[0], &q);
        var tries: usize = 0;
        while (tries < 2) : (tries += 1) {
            const key = if (specs.contains(cmd)) cmd else if (specs.contains(u.basename(cmd))) u.basename(cmd) else if (specs.contains("-D")) "-D" else break;
            var spec = specs.get(key).?;
            var status: u8 = 0;
            const got = programmed(a, line, &spec, cmd, &status);
            // 124: the function has set another specification
            if (status == 124) continue;
            names.pushSlice(got.list);
            w.start = got.start;
            opts = spec.opts;
            files = opts.filenames or spec.func == null and std.mem.indexOfAny(u8, spec.actions, "fd") != null or opts.plusdirs or opts.dirnames;
            plain = !files;
            if (names.items.len > 0 or !(opts.default or opts.bashdefault)) break;
            tries = 2;
        }
        if (names.items.len == 0 and (tries != 0 or !specs.contains(cmd))) {
            const kind: u8 = if (same(cmd, "cd") or same(cmd, "pushd") or same(cmd, "rmdir")) 'd' else if (same(cmd, "unset") or same(cmd, "export")) 'v' else if (same(cmd, "type") or same(cmd, "which")) 'c' else if (same(cmd, "shopt")) 'O' else if (same(cmd, "unalias")) 'a' else 'f';
            if (tries == 0 or opts.default or opts.bashdefault) {
                opts = .{};
                w = around(a, line, "");
                plain = false;
                addAction(a, &names, kind, word);
                files = kind == 'f' or kind == 'd';
                if (names.items.len == 0) {
                    // --file=NAME and NAME=VALUE
                    if (std.mem.lastIndexOfAny(u8, raw, "=:")) |k| if (quote == 0) {
                        w.start += k + 1;
                        addAction(a, &names, 'f', unquote(a, raw[k + 1 ..], &quote));
                    };
                    files = true;
                }
            }
        }
    }
    if (!opts.nosort) u.sort([]const u8, names.items, {}, u.lessText);
    var items = u.Vec(E.Item).init(a);
    for (names.items, 0..) |x, k| {
        if (k > 0 and same(x, names.items[k - 1])) continue;
        var path = x;
        if (x.len > 0 and x[0] == '~') if (std.mem.indexOfScalar(u8, x, '/')) |s| {
            if (S.homeOf(x[1..s])) |h| path = std.mem.concat(a, u8, &.{ h, x[s..] }) catch x;
        };
        const dir = files and u.isDir(path);
        const close: []const u8 = if (plain or quote == 0) "" else if (quote == '"') "\"" else "'";
        items.push(.{
            .insert = if (plain) x else requote(a, x, quote, true),
            .show = if (files) std.mem.concat(a, u8, &.{ u.basename(x), if (dir) "/" else "" }) catch x else x,
            .end = if (dir) "/" else if (opts.nospace) close else std.mem.concat(a, u8, &.{ close, " " }) catch " ",
        });
    }
    return .{ .start = w.start, .items = items.items };
}

// ===================== help =====================
const Topic = struct { []const u8, []const u8, []const u8 };
const topics = [_]Topic{
    .{ ".", "filename [arguments]", "Run the commands of a file in this shell." },
    .{ ":", "", "Do nothing, successfully." },
    .{ "[", "arg... ]", "The same as `test'." },
    .{ "alias", "[name[=value] ... ]", "Define or show aliases." },
    .{ "bg", "[job_spec ...]", "Continue jobs in the background." },
    .{ "bind", "[...]", "Accepted, but keys cannot be changed." },
    .{ "break", "[n]", "Leave a loop." },
    .{ "builtin", "[shell-builtin [arg ...]]", "Run a builtin, not a function of that name." },
    .{ "caller", "[expr]", "Show where the current function was called." },
    .{ "cd", "[-L|-P] [dir]", "Change the working directory." },
    .{ "command", "[-pVv] command [arg ...]", "Run a command, not a function, or show what it is." },
    .{ "compgen", "[-abcdefgjksuv] [-o option] [-A action] [-G pattern] [-W words] [-F function] [-C command] [-X filter] [-P prefix] [-S suffix] [word]", "Show possible completions." },
    .{ "complete", "[-abcdefgjksuv] [-pr] [-DEI] [-o option] [-A action] [-G pattern] [-W words] [-F function] [-C command] [-X filter] [-P prefix] [-S suffix] [name ...]", "Say how the arguments of a command are completed." },
    .{ "compopt", "[-o|+o option] [name ...]", "Change options of completions." },
    .{ "continue", "[n]", "Go on with the next step of a loop." },
    .{ "declare", "[-aAfFgilnrtux] [name[=value] ...] or declare -p [-aAfFilnrtux] [name ...]", "Set the values and attributes of variables." },
    .{ "dirs", "[-clpv] [+N] [-N]", "Show the stack of directories." },
    .{ "disown", "[-h] [-ar] [jobspec ... | pid ...]", "Forget jobs." },
    .{ "echo", "[-neE] [arg ...]", "Write arguments to the standard output." },
    .{ "enable", "[-a] [-nps] [name ...]", "Switch builtins on and off." },
    .{ "eval", "[arg ...]", "Run the arguments as a command." },
    .{ "exec", "[-cl] [-a name] [command [argument ...]] [redirection ...]", "Replace the shell with a command, or redirect it." },
    .{ "exit", "[n]", "Leave the shell." },
    .{ "export", "[-fn] [name[=value] ...] or export -p", "Pass variables on to commands." },
    .{ "false", "", "Fail." },
    .{ "fc", "[-e ename] [-lnr] [first] [last] or fc -s [pat=rep] [command]", "Show, edit or repeat commands of the history." },
    .{ "fg", "[job_spec]", "Bring a job to the foreground." },
    .{ "getopts", "optstring name [arg ...]", "Take options apart." },
    .{ "hash", "[-lr] [-p pathname] [-dt] [name ...]", "Remember or show where commands are." },
    .{ "help", "[-ds] [pattern ...]", "Show this list, or how to use a builtin." },
    .{ "history", "[-c] [-d offset] [n] or history -anrw [filename] or history -ps arg [arg...]", "Show or change the history." },
    .{ "jobs", "[-lnprs] [jobspec ...]", "Show the jobs." },
    .{ "kill", "[-s sigspec | -n signum | -sigspec] pid | jobspec ... or kill -l [sigspec]", "Send a signal." },
    .{ "let", "arg [arg ...]", "Calculate." },
    .{ "local", "[option] name[=value] ...", "Define variables of a function." },
    .{ "logout", "[n]", "Leave a login shell." },
    .{ "mapfile", "[-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C callback] [-c quantum] [array]", "Read lines into an array." },
    .{ "popd", "[-n] [+N | -N]", "Go back to a directory of the stack." },
    .{ "printf", "[-v var] format [arguments]", "Write formatted output." },
    .{ "pushd", "[-n] [+N | -N | dir]", "Change the directory and remember the old one." },
    .{ "pwd", "[-LP]", "Show the working directory." },
    .{ "read", "[-ers] [-a array] [-d delim] [-i text] [-n nchars] [-N nchars] [-p prompt] [-t timeout] [-u fd] [name ...]", "Read a line and split it into fields." },
    .{ "readarray", "[-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C callback] [-c quantum] [array]", "The same as `mapfile'." },
    .{ "readonly", "[-aAf] [name[=value] ...] or readonly -p", "Protect variables against changes." },
    .{ "return", "[n]", "Leave a function or a sourced file." },
    .{ "set", "[-abefhkmnptuvxBCEHPT] [-o option-name] [--] [-] [arg ...]", "Set options and positional parameters." },
    .{ "shift", "[n]", "Drop the first positional parameters." },
    .{ "shopt", "[-pqsu] [-o] [optname ...]", "Set options of bash." },
    .{ "source", "filename [arguments]", "Run the commands of a file in this shell." },
    .{ "suspend", "[-f]", "Stop the shell until it gets SIGCONT." },
    .{ "test", "[expr]", "Evaluate a condition." },
    .{ "times", "", "Show the processor time used." },
    .{ "trap", "[-lp] [[arg] signal_spec ...]", "Run commands when signals or other events come." },
    .{ "true", "", "Succeed." },
    .{ "type", "[-afptP] name [name ...]", "Show what a command name stands for." },
    .{ "typeset", "[-aAfFgilnrtux] name[=value] ...", "The same as `declare'." },
    .{ "ulimit", "[-SHacdefilmnpqrstuvxR] [limit]", "Show or set limits of resources." },
    .{ "umask", "[-p] [-S] [mode]", "Show or set the mask for file modes." },
    .{ "unalias", "[-a] name [name ...]", "Remove aliases." },
    .{ "unset", "[-f] [-v] [-n] [name ...]", "Remove variables or functions." },
    .{ "wait", "[-fn] [-p var] [id ...]", "Wait for jobs to end." },
};

pub fn builtinHelp(a: Allocator, args: []const []const u8) u8 {
    var mode: u8 = 0;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) for (args[i][1..]) |ch| switch (ch) {
        'd', 's', 'm' => mode = ch,
        else => return S.builtinErr("help", "-{c}: invalid option", .{ch}, 2),
    };
    if (i >= args.len) {
        u.outf("cmdbox bash, version {s}\nThese shell commands are defined internally. `help name' tells more about one.\n\n", .{S.bash_version});
        for (topics) |t| u.outf(" {s} {s}\n", .{ t[0], t[1] });
        return 0;
    }
    var st: u8 = 0;
    for (args[i..]) |pat| {
        var found = false;
        const start = std.mem.concat(a, u8, &.{ pat, "*" }) catch pat;
        for ([_][]const u8{ pat, start }) |p| {
            for (topics) |t| if (same(p, t[0]) or S.fnm(p, t[0])) {
                found = true;
                const gap: []const u8 = if (t[1].len > 0) " " else "";
                switch (mode) {
                    'd' => u.outf("{s} - {s}\n", .{ t[0], t[2] }),
                    's' => u.outf("{s}: {s}{s}{s}\n", .{ t[0], t[0], gap, t[1] }),
                    else => u.outf("{s}: {s}{s}{s}\n    {s}\n", .{ t[0], t[0], gap, t[1], t[2] }),
                }
            };
            if (found) break;
        }
        if (!found) {
            st = S.builtinErr("help", "no help topics match `{s}'", .{pat}, 1);
        }
    }
    return st;
}
