// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// watch - run a command again and again and show its output
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const term = @import("term.zig");
const proc = @import("proc.zig");
const datetime = @import("datetime.zig");
const linux = std.os.linux;

const usage =
    \\Usage: watch [options] command
    \\Run a command every two seconds and show its output on the whole screen.
    \\
    \\  -n, --interval=SECS          time between two runs
    \\  -d, --differences[=permanent]  highlight what changed
    \\  -t, --no-title               no header
    \\  -b, --beep                   beep if the command fails
    \\  -e, --errexit                stop if the command fails
    \\  -g, --chgexit                stop when the output changes
    \\  -q, --equexit=N              stop when the output stays the same N times
    \\  -c, --color                  keep the colors of the output
    \\  -C, --no-color               remove them (default)
    \\  -p, --precise                the time the command takes is part of the interval
    \\  -w, --no-wrap                cut long lines
    \\  -x, --exec                   run the command directly, not with sh -c
    \\
    \\Keys: q quits, the space bar runs the command at once.
    \\
;
var saved: linux.termios = undefined;
var stop = false;
fn onSignal(_: linux.SIG) callconv(.c) void {
    stop = true;
}
fn resized(_: linux.SIG) callconv(.c) void {}
const Cell = struct { text: []const u8, style: []const u8 };

pub fn run(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "beep", .key = 'b' },
        .{ .name = "color", .key = 'c' },
        .{ .name = "no-color", .key = 'C' },
        .{ .name = "differences", .key = 'd', .arg = .opt },
        .{ .name = "errexit", .key = 'e' },
        .{ .name = "chgexit", .key = 'g' },
        .{ .name = "equexit", .key = 'q', .arg = .req },
        .{ .name = "interval", .key = 'n', .arg = .req },
        .{ .name = "precise", .key = 'p' },
        .{ .name = "no-rerun", .key = 'r' },
        .{ .name = "no-title", .key = 't' },
        .{ .name = "no-wrap", .key = 'w' },
        .{ .name = "exec", .key = 'x' },
        .{ .name = "help", .key = 'h' },
        .{ .name = "version", .key = 'v' },
    };
    var p = g.Parser.init("watch", args, &opts);
    p.stop_at_operand = true;
    var every: f64 = 2;
    if (u.getEnv("WATCH_INTERVAL")) |v| every = std.fmt.parseFloat(f64, v) catch 2;
    var beep = false;
    var colors = false;
    var diff = false;
    var permanent = false;
    var errexit = false;
    var chgexit = false;
    var equal_limit: u64 = 0;
    var precise = false;
    var title = true;
    var wrap = true;
    var direct = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        'b' => beep = true,
        'c' => colors = true,
        'C' => colors = false,
        'd' => {
            diff = true;
            permanent = it.val != null;
        },
        'e' => errexit = true,
        'g' => chgexit = true,
        'q' => equal_limit = std.fmt.parseInt(u64, it.val.?, 10) catch return bad(it.val.?),
        'n' => every = std.fmt.parseFloat(f64, it.val.?) catch return bad(it.val.?),
        'p' => precise = true,
        'r' => {},
        't' => title = false,
        'w' => wrap = false,
        'x' => direct = true,
        'h' => {
            u.out(usage);
            return 0;
        },
        else => {
            u.out("watch (cmdbox)\n");
            return 0;
        },
    };
    every = std.math.clamp(every, 0.1, 2678400);
    const words = p.rest();
    if (words.len == 0) {
        u.err(usage);
        return 1;
    }
    var shown = u.Vec(u8).init(u.alloc);
    for (words, 0..) |w, i| {
        if (i > 0) shown.push(' ');
        shown.pushSlice(w);
    }
    const cmd: []const []const u8 = if (direct) words else u.alloc.dupe([]const u8, &.{ "sh", "-c", shown.items }) catch return 1;

    const keys = u.ok(linux.tcgetattr(0, &saved));
    if (keys) {
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.cc[@intFromEnum(linux.V.MIN)] = 0;
        raw.cc[@intFromEnum(linux.V.TIME)] = 0;
        _ = linux.tcsetattr(0, .NOW, &raw);
    }
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = onSignal };
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |sig| _ = linux.sigaction(sig, &act, null);
    act.handler = .{ .handler = resized };
    _ = linux.sigaction(.WINCH, &act, null);
    u.buffered = true;
    u.out("\x1b[?1049h\x1b[?25l");
    defer {
        u.out("\x1b[?25h\x1b[?1049l");
        u.flush();
        if (keys) _ = linux.tcsetattr(0, .NOW, &saved);
    }
    var old: ?[]Cell = null;
    var marked: []bool = &.{};
    var before: ?[]const u8 = null;
    var same_runs: u64 = 0;
    var next = u.nowMonoNanos();
    const step: i64 = @intFromFloat(every * 1e9);
    while (!stop) {
        const began = u.nowMonoNanos();
        var status: u8 = 0;
        const output = capture(cmd, &status) orelse return 1;
        if (stop) break;
        const took = u.nowMonoNanos() - began;
        const size = term.size() orelse term.Size{ .row = 24, .col = 80 };
        const width: usize = size.col;
        const top: usize = if (title and size.row > 2) 2 else 0;
        const height: usize = @max(1, size.row) - top;
        const cells = layout(output, width, height, wrap, colors);
        if (marked.len != cells.len) {
            marked = u.alloc.alloc(bool, cells.len) catch return 1;
            @memset(marked, false);
            old = null;
        }
        if (diff) for (cells, 0..) |cell, i| {
            const changed = if (old) |was| !std.mem.eql(u8, was[i].text, cell.text) else false;
            marked[i] = changed or permanent and marked[i];
        };
        u.out("\x1b[H");
        if (top > 0) header(shown.items, every, width, took);
        for (0..height) |y| {
            u.outf("\x1b[{d};1H", .{top + y + 1});
            var style: []const u8 = "";
            var inverse = false;
            var end = width;
            while (end > 0 and cells[y * width + end - 1].text.len == 1 and cells[y * width + end - 1].text[0] == ' ' and cells[y * width + end - 1].style.len == 0 and !marked[y * width + end - 1]) end -= 1;
            for (cells[y * width ..][0..end], marked[y * width ..][0..end]) |cell, mark| {
                if (!std.mem.eql(u8, style, cell.style) or inverse != mark) {
                    u.out("\x1b[0m");
                    u.out(cell.style);
                    if (mark) u.out("\x1b[7m");
                    style = cell.style;
                    inverse = mark;
                }
                u.out(cell.text);
            }
            if (style.len > 0 or inverse) u.out("\x1b[0m");
            u.out("\x1b[K");
        }
        if (status != 0 and beep) u.out("\x07");
        u.flush();
        if (status != 0 and errexit) {
            u.outf("\x1b[{d};1Hcommand exit with a non-zero status, press a key to exit", .{size.row});
            u.flush();
            if (keys) _ = key(-1);
            return if (status > 128) 1 else status;
        }
        const equal = before != null and std.mem.eql(u8, before.?, output);
        if (chgexit and before != null and !equal) return 0;
        same_runs = if (equal) same_runs + 1 else 0;
        if (equal_limit > 0 and same_runs >= equal_limit) return 0;
        before = output;
        old = cells;
        next = if (precise) next + step else u.nowMonoNanos() + step;
        while (!stop) {
            const left = next - u.nowMonoNanos();
            if (left <= 0) break;
            if (!keys) {
                var ts = linux.timespec{ .sec = @intCast(@divTrunc(left, 1_000_000_000)), .nsec = @intCast(@mod(left, 1_000_000_000)) };
                if (u.errno(linux.nanosleep(&ts, null)) == .INTR) break;
                continue;
            }
            const k = key(@intCast(@min(@divTrunc(left, 1_000_000) + 1, 1_000_000_000)));
            if (k == null) continue;
            if (k.? == 'q') return 0;
            if (k.? == ' ' or k.? == 0) break; // 0: the window changed
        }
    }
    return 0;
}
fn bad(v: []const u8) u8 {
    u.errf("watch: failed to parse argument: '{s}'\n", .{v});
    return 1;
}
fn key(ms: i32) ?u8 {
    var fds = [_]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&fds, 1, ms);
    if (u.errno(rc) == .INTR) return 0;
    if (!u.ok(rc) or rc == 0) return null;
    var b: [1]u8 = undefined;
    if (linux.read(0, &b, 1) != 1) {
        var ts = linux.timespec{ .sec = 0, .nsec = 100_000_000 };
        _ = linux.nanosleep(&ts, null);
        return null;
    }
    return b[0];
}
fn capture(cmd: []const []const u8, status: *u8) ?[]const u8 {
    var fds: [2]i32 = undefined;
    if (!u.ok(linux.pipe2(&fds, .{ .CLOEXEC = true }))) return null;
    u.flush();
    const pid = linux.fork();
    if (!u.ok(pid)) return null;
    if (pid == 0) {
        _ = linux.dup2(fds[1], 1);
        _ = linux.dup2(fds[1], 2);
        linux.exit_group(proc.exec("watch", cmd));
    }
    _ = linux.close(fds[1]);
    const data = @import("input.zig").readFd(fds[0]) orelse "";
    _ = linux.close(fds[0]);
    status.* = proc.wait(pid);
    return data;
}
fn header(cmd: []const u8, every: f64, width: usize, took: i64) void {
    var left = u.Vec(u8).init(u.alloc);
    defer left.deinit();
    left.pushSlice(u.allocPrint(u.alloc, "Every {d:.1}s: ", .{every}) catch "");
    left.pushSlice(cmd);
    var host: linux.utsname = undefined;
    _ = linux.uname(&host);
    var right = u.Vec(u8).init(u.alloc);
    defer right.deinit();
    right.pushSlice(std.mem.sliceTo(&host.nodename, 0));
    right.pushSlice(": ");
    const now = u.nowSecs();
    const tm = datetime.localtime(now);
    datetime.format("%a %b %e %H:%M:%S %Y", .{ .sec = now }, &tm, &right);
    const rw = term.width(right.items);
    const text = if (width > rw + 1) term.fit(left.items, width - rw - 1) else "";
    u.out(text);
    if (rw <= width) {
        for (term.width(text)..width - rw) |_| u.out(" ");
        u.out(right.items);
    }
    var buf: [40]u8 = undefined;
    const t = u.bufPrint(&buf, "in {d:.3}s", .{@as(f64, @floatFromInt(took)) / 1e9}) catch "";
    u.out("\x1b[2;1H\x1b[K");
    if (t.len <= width) {
        for (0..width - t.len) |_| u.out(" ");
        u.out(t);
    }
}
/// The output as a grid of characters.
fn layout(text: []const u8, width: usize, height: usize, wrap: bool, colors: bool) []Cell {
    const cells = u.alloc.alloc(Cell, width * height) catch @panic("oom");
    @memset(cells, .{ .text = " ", .style = "" });
    var x: usize = 0;
    var y: usize = 0;
    var i: usize = 0;
    var style = u.Vec(u8).init(u.alloc);
    var now: []const u8 = "";
    while (i < text.len and y < height) {
        const ch = text[i];
        if (ch == '\n') {
            y += 1;
            x = 0;
            i += 1;
            continue;
        }
        if (ch == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            var e = i + 2;
            while (e < text.len and (text[e] < 0x40 or text[e] > 0x7e)) e += 1;
            if (e < text.len and text[e] == 'm' and colors) {
                const body = text[i + 2 .. e];
                if (body.len == 0 or u.same(body, "0")) style.items.len = 0 else style.pushSlice(text[i .. e + 1]);
                now = u.alloc.dupe(u8, style.items) catch "";
            }
            i = @min(text.len, e + 1);
            continue;
        }
        if (ch == '\t') {
            x = (x + 8) & ~@as(usize, 7);
            i += 1;
            continue;
        }
        const info = term.char(text[i..]);
        const end = i + info.len;
        defer i = end;
        if (info.width == 0) continue;
        if (x + info.width > width) {
            if (!wrap) continue;
            y += 1;
            x = 0;
            if (y >= height) break;
        }
        cells[y * width + x] = .{ .text = text[i..end], .style = now };
        for (1..info.width) |k| cells[y * width + x + k] = .{ .text = "", .style = now };
        x += info.width;
    }
    return cells;
}
