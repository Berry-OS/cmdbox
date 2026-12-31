// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// less / more - pager. Non-tty output behaves like cat (more prints file headers for several files).
// Interactive keys: space f ^F PgDn / b ^B PgUp / j Enter ^N Down / k ^K ^P Up / d ^D / u ^U /
//                   g < Home / G > End / /pat ?pat n N / = / q Q ZZ
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const input = @import("input.zig");
const bulk = @import("bulk.zig");

const TCGETS: u32 = 0x5401;
const TCSETS: u32 = 0x5402;
const TIOCGWINSZ: u32 = 0x5413;
const Winsize = extern struct { row: u16, col: u16, xpixel: u16, ypixel: u16 };

const Opts = struct {
    is_less: bool = true,
    numbers: bool = false, // -N
    chop: bool = false, // -S
    raw: bool = false, // -R
    quit_one: bool = false, // -F
    no_init: bool = false, // -X
    icase: bool = false, // -i / -I
    squeeze: bool = false, // -s
    start_line: usize = 0,
    start_pat: ?[]const u8 = null,
    page_lines: ?usize = null,
};

var saved: linux.termios = undefined;
var tty_fd: i32 = 0;

fn rawOn() bool {
    var t: linux.termios = undefined;
    if (!u.ok(linux.ioctl(tty_fd, TCGETS, @intFromPtr(&t)))) return false;
    saved = t;
    bulk.on_fatal = &rawOff;
    t.iflag.IXON = false;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.cc[@intFromEnum(linux.V.MIN)] = 1;
    t.cc[@intFromEnum(linux.V.TIME)] = 0;
    return u.ok(linux.ioctl(tty_fd, TCSETS, @intFromPtr(&t)));
}

fn rawOff() void {
    bulk.on_fatal = null;
    _ = linux.ioctl(tty_fd, TCSETS, @intFromPtr(&saved));
}

fn readKey() ?[]const u8 {
    var b: [8]u8 = undefined;
    while (true) {
        const rc = linux.read(tty_fd, &b, 1);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc) or rc == 0) return null;
        break;
    }
    if (b[0] != 0x1b) return u.alloc.dupe(u8, b[0..1]) catch null;
    // escape sequence: wait briefly for the rest
    var n: usize = 1;
    var pfd = [_]linux.pollfd{.{ .fd = tty_fd, .events = linux.POLL.IN, .revents = 0 }};
    while (n < b.len) {
        if (linux.poll(&pfd, 1, 30) <= 0) break;
        const rc = linux.read(tty_fd, b[n..].ptr, 1);
        if (!u.ok(rc) or rc == 0) break;
        n += 1;
        if (n >= 3 and ((b[n - 1] >= 'A' and b[n - 1] <= 'Z') or b[n - 1] == '~')) break;
    }
    return u.alloc.dupe(u8, b[0..n]) catch null;
}


fn charWidth(cp_len: usize) usize {
    _ = cp_len;
    return 1;
}

// Length of an SGR colour sequence (ESC [ params m) at s[i], 0 if there is none.
// Colours are always passed through (like less -R) so `dmesg --color=always | less` works.
fn sgrLen(s: []const u8, i: usize) usize {
    if (i + 2 >= s.len or s[i] != 0x1b or s[i + 1] != '[') return 0;
    var j = i + 2;
    while (j < s.len and ((s[j] >= '0' and s[j] <= '9') or s[j] == ';' or s[j] == ':')) j += 1;
    if (j < s.len and s[j] == 'm') return j + 1 - i;
    return 0;
}

// Render one logical line to display bytes (tabs expanded, control chars as ^X unless raw).
fn expand(line: []const u8, o: *const Opts, out: *u.Vec(u8)) void {
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (ch == '\t') {
            const n = 8 - col % 8;
            out.pushN(' ', n);
            col += n;
            i += 1;
        } else if (ch == 0x1b and (o.raw or sgrLen(line, i) > 0)) {
            // pass an ANSI sequence through untouched (zero width)
            var j = i + 1;
            if (j < line.len and line[j] == '[') {
                j += 1;
                while (j < line.len and !(line[j] >= 0x40 and line[j] <= 0x7e)) j += 1;
                if (j < line.len) j += 1;
            }
            out.pushSlice(line[i..j]);
            i = j;
        } else if (ch == '\r' and i + 1 == line.len) {
            i += 1;
        } else if (ch < 0x20 or ch == 0x7f) {
            out.push('^');
            out.push(if (ch == 0x7f) '?' else ch + 0x40);
            col += 2;
            i += 1;
        } else if (ch >= 0x80) {
            const l = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            const e = @min(i + l, line.len);
            out.pushSlice(line[i..e]);
            col += charWidth(l);
            i += e - i;
        } else {
            out.push(ch);
            col += 1;
            i += 1;
        }
    }
}

// number of display cells of an expanded segment starting at i (ANSI sequences count zero)
fn cellsUntil(s: []const u8, i: usize, max_cells: usize) usize {
    var cells: usize = 0;
    var j = i;
    while (j < s.len and cells < max_cells) {
        if (s[j] == 0x1b and j + 1 < s.len and s[j + 1] == '[') {
            j += 2;
            while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
            if (j < s.len) j += 1;
            continue;
        }
        const l = if (s[j] >= 0x80) (std.unicode.utf8ByteSequenceLength(s[j]) catch 1) else 1;
        j = @min(j + l, s.len);
        cells += 1;
    }
    // swallow trailing zero-width sequences
    while (j + 1 < s.len and s[j] == 0x1b and s[j + 1] == '[') {
        j += 2;
        while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
        if (j < s.len) j += 1;
    }
    return j;
}

/// The input as rows of the screen. Only where some of the lines begin is kept (see bulk.Lines);
/// a line is laid out when it is needed.
const Rows = struct {
    lines: bulk.Lines,
    o: *const Opts,
    width: usize,
    marks: u.Vec(usize) = .init(u.alloc), // the first row of the lines that `lines.marks` has
    count: usize = 0,
    line: usize = 0, // the line that is laid out, its first row and its rows
    row: usize = 0,
    text: u.Vec(u8) = .init(u.alloc),
    cuts: u.Vec(usize) = .init(u.alloc), // where in `text` they begin, and the end

    fn index(self: *Rows) void {
        self.lines.index();
        for (0..self.lines.count) |n| {
            if (n % self.lines.step == 0) self.marks.push(self.count);
            const s = self.source(n);
            // plain text that fits needs no closer look
            const simple = s.len > 0 and s.len <= self.width and for (s) |ch| {
                if (ch < 0x20 or ch >= 0x7f) break false;
            } else true;
            if (simple) self.count += 1 else {
                self.layOut(n);
                self.count += self.cuts.items.len - 1;
            }
        }
        if (self.lines.count > 0) self.layOut(0);
    }
    /// Valid until the next call.
    fn source(self: *Rows, n: usize) []const u8 {
        const s = self.lines.get(n);
        return s[0 .. s.len - @intFromBool(s.len > 0 and s[s.len - 1] == '\n')];
    }
    fn layOut(self: *Rows, n: usize) void {
        self.line = n;
        self.text.items.len = 0;
        self.cuts.items.len = 0;
        self.cuts.push(0);
        const s = self.source(n);
        if (self.o.squeeze and s.len == 0 and n > 0 and self.source(n - 1).len == 0) return;
        expand(s, self.o, &self.text);
        var pos: usize = 0;
        while (true) {
            pos = if (self.o.chop) self.text.items.len else cellsUntil(self.text.items, pos, self.width);
            self.cuts.push(pos);
            if (pos >= self.text.items.len) break;
        }
    }
    /// Go to the line that has row `i`; returns which of its rows that is.
    fn find(self: *Rows, i: usize) usize {
        var lo: usize = 0;
        var hi = self.marks.items.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (self.marks.items[mid] <= i) lo = mid else hi = mid;
        }
        if (i < self.row or lo > self.line / self.lines.step) {
            self.row = self.marks.items[lo];
            self.layOut(lo * self.lines.step);
        }
        while (i >= self.row + self.cuts.items.len - 1) {
            self.row += self.cuts.items.len - 1;
            self.layOut(self.line + 1);
        }
        return i - self.row;
    }
    fn get(self: *Rows, i: usize) []const u8 {
        const k = self.find(i);
        return self.text.items[self.cuts.items[k]..self.cuts.items[k + 1]];
    }
    /// The first row of a line.
    fn ofLine(self: *Rows, n: usize) usize {
        self.row = self.marks.items[n / self.lines.step];
        self.layOut(n - n % self.lines.step);
        while (self.line < n) {
            self.row += self.cuts.items.len - 1;
            self.layOut(self.line + 1);
        }
        return self.row;
    }
};

fn containsAt(hay: []const u8, pat: []const u8, icase: bool) bool {
    if (!icase) return std.mem.indexOf(u8, hay, pat) != null;
    return std.ascii.indexOfIgnoreCase(hay, pat) != null;
}

const Pager = struct {
    o: Opts,
    rows: Rows,
    screen: u.Vec(u8) = .init(u.alloc),
    top: usize = 0,
    height: usize = 24,
    width: usize = 80,
    name: []const u8,
    pat: []const u8 = "",
    pat_fwd: bool = true,
    msg: []const u8 = "",
    eof_seen: bool = false,

    fn bodyRows(self: *Pager) usize {
        return if (self.height > 1) self.height - 1 else 1;
    }

    fn maxTop(self: *Pager) usize {
        const b = self.bodyRows();
        return if (self.rows.count > b) self.rows.count - b else 0;
    }

    fn draw(self: *Pager) void {
        const out = &self.screen;
        out.items.len = 0;
        out.pushSlice("\x1b[H");
        const b = self.bodyRows();
        var r: usize = 0;
        while (r < b) : (r += 1) {
            const i = self.top + r;
            if (i < self.rows.count) {
                const text = self.rows.get(i); // chopped rows are cut by the terminal's no-wrap mode
                if (self.o.numbers) {
                    if (self.rows.row == i) u.putUint(out, self.rows.line + 1, 10, 7, ' ') else out.pushN(' ', 7);
                    out.push(' ');
                }
                out.pushSlice(text);
            } else if (self.o.is_less) out.push('~');
            out.pushSlice("\x1b[K\r\n");
        }
        // status line
        out.pushSlice("\x1b[7m");
        var st = u.Vec(u8).init(u.alloc);
        const at_end = self.top >= self.maxTop();
        if (self.msg.len > 0) st.pushSlice(self.msg) else if (self.o.is_less) {
            if (at_end) st.pushSlice(if (self.name.len > 0) u.allocPrint(u.alloc, "{s} (END)", .{self.name}) catch "(END)" else "(END)") else if (self.name.len > 0) st.pushSlice(u.allocPrint(u.alloc, "{s} lines {d}-{d}/{d} {d}%", .{ self.name, self.top + 1, @min(self.top + b, self.rows.count), self.rows.count, @min(100, (self.top + b) * 100 / @max(self.rows.count, 1)) }) catch "") else st.push(':');
        } else {
            const pct = @min(100, (self.top + b) * 100 / @max(self.rows.count, 1));
            st.pushSlice(u.allocPrint(u.alloc, "--More--({d}%)", .{pct}) catch "--More--");
        }
        const sl = @min(st.items.len, self.width);
        out.pushSlice(st.items[0..sl]);
        out.pushSlice("\x1b[0m\x1b[K");
        u.out(out.items);
        self.msg = "";
    }

    fn scrollTo(self: *Pager, t: usize) void {
        self.top = @min(t, self.maxTop());
    }

    fn prompt(self: *Pager, ch: u8) ?[]const u8 {
        _ = self;
        var line = u.Vec(u8).init(u.alloc);
        while (true) {
            u.out(u.allocPrint(u.alloc, "\r\x1b[K{c}{s}", .{ ch, line.items }) catch "");
            const k = readKey() orelse return null;
            if (k.len == 1) switch (k[0]) {
                '\r', '\n' => return line.items,
                0x1b, 0x03 => return null,
                0x7f, 0x08 => {
                    if (line.items.len == 0) return null;
                    line.items.len -= 1;
                },
                else => if (k[0] >= 0x20) line.push(k[0]),
            };
        }
    }

    fn has(self: *Pager, line: usize) bool {
        return containsAt(self.rows.source(line), self.pat, self.o.icase);
    }

    fn search(self: *Pager, fwd: bool) void {
        if (self.pat.len == 0) {
            self.msg = "No previous regular expression";
            return;
        }
        if (self.rows.count == 0) return;
        // from the next line, or back from the one whose first row is above the screen
        const inside = self.rows.find(self.top) > 0;
        var n = self.rows.line + @intFromBool(fwd or inside);
        while (if (fwd) n < self.rows.lines.count else n > 0) {
            if (!fwd) n -= 1;
            if (self.has(n)) return self.scrollTo(self.rows.ofLine(n));
            if (fwd) n += 1;
        }
        self.msg = "Pattern not found";
    }

    fn run(self: *Pager) void {
        self.draw();
        while (true) {
            const k = readKey() orelse return;
            const b = self.bodyRows();
            const s = k;
            if (s.len == 1) {
                switch (s[0]) {
                    'q', 'Q', 0x03 => return,
                    ' ', 'f', 0x06, 'z' => {
                        if (!self.o.is_less and self.top >= self.maxTop()) return;
                        self.scrollTo(self.top + b);
                    },
                    'b', 0x02, 'w' => self.scrollTo(self.top -| b),
                    '\r', '\n', 'j', 0x0e, 'e', 0x05 => {
                        if (!self.o.is_less and self.top >= self.maxTop()) return;
                        self.scrollTo(self.top + 1);
                    },
                    'k', 0x0b, 0x10, 'y', 0x19 => self.scrollTo(self.top -| 1),
                    'd', 0x04 => self.scrollTo(self.top + b / 2),
                    'u', 0x15 => self.scrollTo(self.top -| (b / 2)),
                    'g', '<' => self.top = 0,
                    'G', '>' => self.top = self.maxTop(),
                    'n' => self.search(self.pat_fwd),
                    'N' => self.search(!self.pat_fwd),
                    '/', '?' => {
                        if (self.prompt(s[0])) |p| {
                            if (p.len > 0) self.pat = p;
                            self.pat_fwd = s[0] == '/';
                            self.search(self.pat_fwd);
                        }
                    },
                    '=' => self.msg = u.allocPrint(u.alloc, "{s} lines {d}-{d}/{d}", .{ self.name, self.top + 1, @min(self.top + b, self.rows.count), self.rows.count }) catch "",
                    'Z' => {
                        const k2 = readKey() orelse return;
                        if (k2.len == 1 and k2[0] == 'Z') return;
                    },
                    'h', 'H' => self.msg = "SPACE/b page  j/k line  g/G ends  /? search  n/N repeat  q quit",
                    else => {},
                }
            } else if (std.mem.eql(u8, s, "\x1b[A") or std.mem.eql(u8, s, "\x1bOA")) {
                self.scrollTo(self.top -| 1);
            } else if (std.mem.eql(u8, s, "\x1b[B") or std.mem.eql(u8, s, "\x1bOB")) {
                self.scrollTo(self.top + 1);
            } else if (std.mem.eql(u8, s, "\x1b[6~")) {
                self.scrollTo(self.top + b);
            } else if (std.mem.eql(u8, s, "\x1b[5~")) {
                self.scrollTo(self.top -| b);
            } else if (std.mem.eql(u8, s, "\x1b[H") or std.mem.eql(u8, s, "\x1b[1~") or std.mem.eql(u8, s, "\x1bOH")) {
                self.top = 0;
            } else if (std.mem.eql(u8, s, "\x1b[F") or std.mem.eql(u8, s, "\x1b[4~") or std.mem.eql(u8, s, "\x1bOF")) {
                self.top = self.maxTop();
            }
            self.draw();
        }
    }
};

fn view(o: *const Opts, name: []const u8, text: bulk.Text) void {
    var ws: Winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    _ = linux.ioctl(1, TIOCGWINSZ, @intFromPtr(&ws));
    var p = Pager{ .o = o.*, .rows = undefined, .name = name };
    p.height = if (ws.row > 2) ws.row else 24;
    if (o.page_lines) |pl| p.height = pl + 1;
    p.width = if (ws.col > 4) ws.col else 80;
    const numbers: usize = if (o.numbers) 8 else 0;
    p.rows = .{ .lines = .{ .text = text, .most = bulk.budget() / 64 }, .o = o, .width = @max(1, p.width -| numbers) };
    p.rows.index();
    defer p.rows.lines.deinit();
    if (o.quit_one and p.rows.count <= p.bodyRows()) {
        for (0..p.rows.count) |i| {
            u.out(p.rows.get(i));
            u.out("\n");
        }
        return;
    }
    if (o.start_line > 1) p.scrollTo(o.start_line - 1);
    if (o.start_pat) |sp| {
        p.pat = sp;
        p.top = 0;
        // first match at or after the top
        for (0..p.rows.lines.count) |n| if (p.has(n)) {
            p.scrollTo(p.rows.ofLine(n));
            break;
        };
    }
    const alt = o.is_less and !o.no_init;
    if (alt) u.out("\x1b[?1049h");
    if (o.chop) u.out("\x1b[?7l");
    if (!alt) u.out("\x1b[2J");
    p.run();
    if (o.chop) u.out("\x1b[?7h");
    if (alt) u.out("\x1b[?1049l") else u.out("\r\x1b[K");
}

fn catAll(files: []const []const u8, o: *const Opts) u8 {
    var rc: u8 = 0;
    const header = !o.is_less;
    if (files.len == 0) {
        var buf: [65536]u8 = undefined;
        while (true) {
            const r = linux.read(0, &buf, buf.len);
            if (u.errno(r) == .INTR) continue;
            if (!u.ok(r) or r == 0) break;
            u.out(buf[0..r]);
        }
        return 0;
    }
    for (files) |f| {
        var in = openOne(f, o) orelse {
            rc = if (o.is_less) 1 else 0; // util-linux more does not fail on unreadable files
            continue;
        };
        if (header and !std.mem.eql(u8, f, "-")) u.outf("::::::::::::::\n{s}\n::::::::::::::\n", .{f});
        while (in.fill()) : (in.start = in.end) u.out(in.buf[in.start..in.end]);
        in.close();
    }
    return rc;
}

fn readOne(f: []const u8, o: *const Opts) ?bulk.Text {
    var in = openOne(f, o) orelse return null;
    var t = bulk.Text.open(in.fd, bulk.budget() / 4);
    if (t.fd == in.fd) t.owned = true else in.close();
    return t;
}

/// $LESSOPEN = "|command %s": show what the command prints for the file, unless that is nothing.
fn preprocess(f: []const u8) ?input.Reader {
    const env = u.getEnv("LESSOPEN") orelse return null;
    if (env.len < 2 or env[0] != '|') return null;
    const template = std.mem.trimStart(u8, env, "|-");
    const at = std.mem.indexOf(u8, template, "%s") orelse return null;
    var cmd = u.Vec(u8).init(u.alloc);
    cmd.pushSlice(template[0..at]);
    cmd.push('\'');
    for (f) |ch| if (ch == '\'') cmd.pushSlice("'\\''") else cmd.push(ch);
    cmd.push('\'');
    cmd.pushSlice(template[at + 2 ..]);
    const m = linux.memfd_create("less", linux.MFD.CLOEXEC);
    if (!u.ok(m)) return null;
    const fd: i32 = @intCast(m);
    defer _ = linux.close(fd);
    const pid = linux.fork();
    if (!u.ok(pid)) return null;
    if (pid == 0) {
        _ = linux.dup2(fd, 1);
        _ = linux.execve("/bin/sh", u.argvp(&.{ "sh", "-c", u.zstr(cmd.items) }), u.envp(&.{}));
        linux.exit_group(127);
    }
    var status: u32 = 0;
    while (u.errno(linux.waitpid(@intCast(pid), &status, 0)) == .INTR) {}
    if ((u.File{ .fd = fd }).size() == 0) return null;
    return input.Reader.open(u.allocPrint(u.alloc, "/proc/self/fd/{d}", .{fd}) catch return null, true, 0);
}

fn openOne(f: []const u8, o: *const Opts) ?input.Reader {
    const prog: []const u8 = if (o.is_less) "less" else "more";
    if (std.mem.eql(u8, f, "-")) return input.Reader.open("-", true, 0);
    const st = u.stat(f, true) orelse {
        if (o.is_less) u.errf("{s}: No such file or directory\n", .{f}) else u.errf("{s}: cannot open {s}: No such file or directory\n", .{ prog, f });
        return null;
    };
    if (st.mode & linux.S.IFMT == linux.S.IFDIR) {
        if (o.is_less) u.errf("{s} is a directory\n", .{f}) else u.errf("\n*** {s}: directory ***\n\n", .{f});
        return null;
    }
    if (o.is_less) if (preprocess(f)) |r| return r;
    return input.Reader.open(f, true, 0) orelse {
        if (o.is_less) u.errf("{s}: Permission denied\n", .{f}) else u.errf("{s}: cannot open {s}: Permission denied\n", .{ prog, f });
        return null;
    };
}

fn pagerMain(args_in: []const []const u8, is_less: bool) u8 {
    var o = Opts{ .is_less = is_less };
    // $LESS / $MORE hold default options, processed before the command line
    var merged = u.Vec([]const u8).init(u.alloc);
    if (u.getEnv(if (is_less) "LESS" else "MORE")) |env| {
        var tok = std.mem.tokenizeAny(u8, env, " \t");
        while (tok.next()) |t| if (t.len > 1 and (t[0] == '-' or t[0] == '+')) merged.push(t);
    }
    merged.pushSlice(args_in);
    const args: []const []const u8 = merged.items;
    var files = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (opts_done or a.len < 2 or (a[0] != '-' and a[0] != '+')) {
            files.push(a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            opts_done = true;
            continue;
        }
        if (a[0] == '+') {
            if (a.len > 1 and a[1] == '/') o.start_pat = a[2..] else o.start_line = std.fmt.parseInt(usize, a[1..], 10) catch 0;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const n = a[2..];
            if (std.mem.eql(u8, n, "help")) {
                if (!is_less) u.out(u.helpText("more")) else u.outf("Usage: {s} [options] file...\n", .{"less"});
                return 0;
            } else if (std.mem.eql(u8, n, "version")) {
                if (!is_less) u.out("more from util-linux 2.41.5\n") else u.outf("{s} (cmdbox)\n", .{"less"});
                return 0;
            } else if (!is_less and std.mem.startsWith(u8, n, "lines")) {
                // --lines N / --lines=N
                if (std.mem.indexOfScalar(u8, n, '=') == null and i + 1 < args.len) i += 1;
                continue;
            } else if (std.mem.eql(u8, n, "LINE-NUMBERS")) o.numbers = true else if (std.mem.eql(u8, n, "chop-long-lines")) o.chop = true else if (std.mem.eql(u8, n, "RAW-CONTROL-CHARS")) o.raw = true else if (std.mem.eql(u8, n, "quit-if-one-screen")) o.quit_one = true else if (std.mem.eql(u8, n, "no-init")) o.no_init = true else if (std.mem.eql(u8, n, "ignore-case") or std.mem.eql(u8, n, "IGNORE-CASE")) o.icase = true else if (std.mem.eql(u8, n, "squeeze-blank-lines")) o.squeeze = true;
            continue;
        }
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            switch (a[k]) {
                'N' => o.numbers = true,
                'S' => o.chop = true,
                'R', 'r' => o.raw = true,
                'F' => o.quit_one = true,
                'X' => o.no_init = true,
                'i', 'I' => o.icase = true,
                's' => o.squeeze = true,
                'V' => {
                    if (!is_less) u.out("more from util-linux 2.41.5\n") else u.outf("{s} (cmdbox)\n", .{"less"});
                    return 0;
                },
                'h' => {
                    if (!is_less) u.out(u.helpText("more")) else u.outf("Usage: {s} [options] file...\n", .{"less"});
                    return 0;
                },
                'n' => if (!is_less) {
                    // more -n <number>: lines per screenful
                    const val: []const u8 = if (k + 1 < a.len) a[k + 1 ..] else if (i + 1 < args.len) blk: {
                        i += 1;
                        break :blk args[i];
                    } else "";
                    o.page_lines = std.fmt.parseInt(usize, val, 10) catch null;
                    k = a.len;
                },
                'd', 'f', 'l', 'c', 'e', 'u' => {},
                'p', 'P', 't', 'T', 'o', 'O', 'y', 'z', 'x', 'j', 'b', 'h' + 128 => if (!is_less) {
                    // more: -p (clean-print) takes no argument
                } else {
                    // options taking an argument (rest of word or next arg)
                    var val: []const u8 = a[k + 1 ..];
                    if (val.len == 0 and i + 1 < args.len) {
                        i += 1;
                        val = args[i];
                    }
                    if (a[k] == 'p') {
                        if (is_less) o.start_pat = val else o.start_pat = val;
                    }
                    k = a.len;
                },
                '0'...'9' => {
                    if (!is_less) {
                        o.page_lines = std.fmt.parseInt(usize, a[k..], 10) catch null;
                        k = a.len;
                    }
                },
                else => {},
            }
        }
    }
    const out_tty = u.isTty(1);
    if (!out_tty) return catAll(files.items, &o);
    // interactive: key input from stdin, or /dev/tty when stdin is the data pipe
    var data_files = files;
    var from_stdin = false;
    if (files.items.len == 0) {
        if (u.isTty(0)) {
            u.errf("{s}: missing filename (\"{s} --help\" for help)\n", .{ if (is_less) "Missing filename (\"less --help\" for help)" else "Usage", if (is_less) "less" else "more" });
            return 1;
        }
        data_files.push("-");
        from_stdin = true;
    }
    tty_fd = 0;
    if (from_stdin or !u.isTty(0)) {
        const t = u.open("/dev/tty", .{ .ACCMODE = .RDWR }, 0);
        if (!u.ok(t)) return catAll(files.items, &o);
        tty_fd = @intCast(t);
    }
    var rc: u8 = 0;
    // read stdin first (before touching the terminal) so the pipe is drained
    var idx: usize = 0;
    while (idx < data_files.items.len) : (idx += 1) {
        const f = data_files.items[idx];
        var data = readOne(f, &o) orelse {
            rc = 1;
            continue;
        };
        if (!rawOn()) {
            data.copy(0, data.size);
            continue;
        }
        const label: []const u8 = if (std.mem.eql(u8, f, "-")) "" else f;
        view(&o, label, data);
        rawOff();
    }
    return rc;
}

pub fn less(args: []const []const u8) u8 {
    return pagerMain(args, true);
}

pub fn more(args: []const []const u8) u8 {
    return pagerMain(args, false);
}
