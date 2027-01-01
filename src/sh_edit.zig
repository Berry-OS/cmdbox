// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_edit.zig - editing a line on the terminal (Emacs keys, history, search, completion)
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const term = @import("term.zig");

pub const Item = struct {
    insert: []const u8, // what replaces the word
    show: []const u8, // what the list shows
    end: []const u8 = "", // added when it is the only one
};
pub const Completion = struct { start: usize = 0, items: []const Item = &.{} };

pub const Host = struct {
    complete: ?*const fn (a: std.mem.Allocator, line: []const u8, pos: usize) Completion = null,
    historyCount: *const fn () usize = none,
    history: *const fn (i: usize) []const u8 = empty,
    /// Called when a signal interrupts the wait for a key.
    signal: ?*const fn () void = null,
    /// What the shell shows at the right end of the line.
    right: []const u8 = "",
    /// Key bindings of the user, and how to run what is bound; it returns keys to go on with.
    keys: ?*const fn (keys: []const u8) Found = null,
    call: ?*const fn (name: []const u8, buf: *u.Vec(u8), pos: *usize) []const u8 = null,
    /// New prompts if a function asked for them.
    prompts: ?*const fn (a: std.mem.Allocator) ?Prompts = null,
    /// Asked every now and then while nothing is typed: is there something to say about jobs?
    idle: ?*const fn () Idle = null,
    report: ?*const fn () void = null,
    /// Other files to wait for while nothing is typed, and what to do when one has something.
    watched: ?*const fn () []const i32 = null,
    ready: ?*const fn (fd: i32, trouble: []const u8, buf: *u.Vec(u8), pos: *usize) void = null,
    kill_all: bool = false, // ctrl-U takes the whole line, as in zsh

    fn none() usize {
        return 0;
    }
    fn empty(_: usize) []const u8 {
        return "";
    }
};

/// What a key binding says about the keys typed so far. `more`: they may be the start of one.
pub const Found = union(enum) { none, more, keys: []const u8, call: []const u8, search: bool };
pub const Idle = enum { sleep, ask_again, report };
pub const Prompts = struct { left: []const u8, right: []const u8 };

pub const Result = union(enum) { line: []const u8, interrupt, eof };

const Place = struct { row: usize = 0, col: usize = 0 };
/// The text that was cut last, for Ctrl-Y.
var killed: []const u8 = "";

const Editor = struct {
    a: std.mem.Allocator,
    host: Host,
    prompt: []const u8, // its last line
    buf: u.Vec(u8),
    pos: usize = 0,
    row: usize = 0, // of the cursor, from the start of the prompt
    cols: usize = 80,
    found: []const u8 = "", // what Page Up and Page Down showed last, and how much of it was typed
    typed: usize = 0,
    at: usize = 0, // in the history; its length: the new line
    stash: []const u8 = "",
    tabbed: bool = false, // the last key was a Tab that did not help
    before: u.Vec([]const u8) = undefined, // older states of the text, for undo
    kills: u8 = 0, // > 0: the last key was a kill
    queue: []const u8 = "", // keys that are read before those of the terminal
    right_col: usize = 0, // where the right prompt is on the screen (0: nowhere)
    drawn: ?u.Vec(u8) = null, // the text on the screen
    drawn_pos: usize = 0,
    drawn_prompt: []const u8 = "",
    drawn_col: usize = 0,

    // ----- display
    fn write(s: []const u8) void {
        var n: usize = 0;
        while (n < s.len) {
            const rc = linux.write(2, s.ptr + n, s.len - n);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) return;
            n += rc;
        }
    }
    fn step(self: *const Editor, p: *Place, width: usize) void {
        if (p.col + width > self.cols) p.* = .{ .row = p.row + 1 };
        p.col += width;
    }
    /// How the character at the start of `s` looks: control characters as ^X.
    fn look(s: []const u8, b: *[2]u8) struct { len: usize, width: usize, text: []const u8 } {
        if (s[0] < 32 or s[0] == 127) {
            b.* = .{ '^', s[0] ^ 64 };
            return .{ .len = 1, .width = 2, .text = b };
        }
        const ch = term.char(s);
        return .{ .len = ch.len, .width = ch.width, .text = s[0..ch.len] };
    }

    /// The screen does not show the text any more.
    fn moved(self: *Editor) void {
        self.row = 0;
        self.drawn = null;
    }
    /// Draws only what is needed: nothing, or what was typed at the end of the line.
    fn update(self: *Editor) void {
        const d = self.drawn orelse return self.refresh();
        const t = self.buf.items;
        if (self.drawn_prompt.ptr != self.prompt.ptr or !std.mem.startsWith(u8, t, d.items)) return self.refresh();
        if (t.len == d.items.len and self.pos == self.drawn_pos) return;
        if (self.drawn_pos != d.items.len or self.pos != t.len) return self.refresh();
        const added = t[d.items.len..];
        for (added) |ch| if (ch < 32 or ch == 127) return self.refresh();
        const width = term.width(added);
        if (self.drawn_col + width >= (if (self.right_col > 0) self.right_col -| 1 else self.cols)) return self.refresh();
        write(added);
        self.remember(self.drawn_col + width);
    }
    fn remember(self: *Editor, col: usize) void {
        if (self.drawn == null) self.drawn = u.Vec(u8).init(self.a);
        self.drawn.?.items.len = 0;
        self.drawn.?.pushSlice(self.buf.items);
        self.drawn_pos = self.pos;
        self.drawn_prompt = self.prompt;
        self.drawn_col = col;
    }

    fn refresh(self: *Editor) void {
        if (term.size()) |sz| self.cols = @max(sz.col, 4);
        var o = u.Vec(u8).init(self.a);
        if (self.row > 0) o.pushSlice(u.allocPrint(self.a, "\x1b[{d}A", .{self.row}) catch "");
        o.pushSlice("\r\x1b[J");
        var p = Place{};
        self.putPrompt(&o, &p, self.prompt);
        var cursor = p;
        const t = self.buf.items;
        var i: usize = 0;
        while (i < t.len) {
            if (i == self.pos) cursor = p;
            if (t[i] == '\n') {
                o.pushSlice("\r\n");
                p = .{ .row = p.row + 1 };
                i += 1;
                continue;
            }
            var b: [2]u8 = undefined;
            const ch = look(t[i..], &b);
            o.pushSlice(ch.text);
            self.step(&p, ch.width);
            i += ch.len;
        }
        if (self.pos >= t.len) cursor = p;
        if (p.col == self.cols) {
            // the terminal wraps only with the next character
            o.pushSlice(" \r");
            p = .{ .row = p.row + 1 };
        }
        if (cursor.col == self.cols) cursor = .{ .row = cursor.row + 1 };
        self.right_col = 0;
        if (self.host.right.len > 0 and p.row == 0) {
            var w = Place{};
            const at = o.items.len;
            self.putPrompt(&o, &w, self.host.right);
            o.items.len = at;
            if (w.row == 0 and p.col + w.col + 2 < self.cols) {
                self.right_col = self.cols - w.col - 1;
                o.pushSlice(u.allocPrint(self.a, "\x1b[{d}G", .{self.right_col + 1}) catch "");
                self.putPrompt(&o, &w, self.host.right);
            }
        }
        if (p.row > cursor.row) o.pushSlice(u.allocPrint(self.a, "\x1b[{d}A", .{p.row - cursor.row}) catch "");
        o.push('\r');
        if (cursor.col > 0) o.pushSlice(u.allocPrint(self.a, "\x1b[{d}C", .{cursor.col}) catch "");
        self.row = cursor.row;
        write(o.items);
        self.remember(cursor.col);
    }

    /// \x01 and \x02 enclose what takes no room; escape sequences never do.
    fn putPrompt(self: *const Editor, o: *u.Vec(u8), p: *Place, text: []const u8) void {
        var hidden = false;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == 1 or text[i] == 2) {
                hidden = text[i] == 1;
                i += 1;
                continue;
            }
            if (text[i] == 27) {
                const n = escapeLen(text[i..]);
                o.pushSlice(text[i..][0..n]);
                i += n;
                continue;
            }
            const ch = term.char(text[i..]);
            o.pushSlice(text[i..][0..ch.len]);
            if (!hidden) self.step(p, ch.width);
            i += ch.len;
        }
    }

    fn finish(self: *Editor, end: []const u8) void {
        self.pos = self.buf.items.len;
        self.update();
        write(end);
    }

    // ----- input
    fn byte(self: *Editor) ?u8 {
        if (self.queue.len > 0) {
            defer self.queue = self.queue[1..];
            return self.queue[0];
        }
        var b: [1]u8 = undefined;
        if (self.host.idle) |f| while (true) switch (f()) {
            .sleep => if (self.waitAll(-1)) break,
            .ask_again => if (self.waitAll(150)) break,
            .report => {
                if (self.row > 0) write(u.allocPrint(self.a, "\x1b[{d}A", .{self.row}) catch "");
                write("\r\x1b[J");
                self.host.report.?();
                self.row = 0;
                self.refresh();
            },
        };
        while (true) {
            const rc = linux.read(0, &b, 1);
            if (u.errno(rc) == .INTR) {
                if (self.host.signal) |f| f();
                self.refresh(); // the size may have changed
                continue;
            }
            return if (u.ok(rc) and rc == 1) b[0] else null;
        }
    }
    /// Wait for a key, or call who waits for another file; true: go and read the key.
    fn waitAll(self: *Editor, ms: i32) bool {
        const fds = if (self.host.watched) |f| f() else &.{};
        if (fds.len == 0) return ms < 0 or waiting(ms);
        var list: [33]linux.pollfd = undefined;
        list[0] = .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 };
        const n = @min(fds.len, list.len - 1);
        for (fds[0..n], list[1 .. n + 1]) |fd, *p| p.* = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
        if (!u.ok(linux.poll(&list, n + 1, ms))) {
            if (self.host.signal) |f| f();
            self.refresh();
            return false;
        }
        if (list[0].revents != 0) return true;
        for (list[1 .. n + 1]) |p| if (p.revents != 0) {
            const trouble: []const u8 = if (p.revents & linux.POLL.IN != 0) "" else if (p.revents & linux.POLL.HUP != 0) "hup" else if (p.revents & linux.POLL.NVAL != 0) "nval" else "err";
            self.host.ready.?(p.fd, trouble, &self.buf, &self.pos);
            self.newPrompts();
            self.refresh();
            break; // it may have changed the list
        };
        return false;
    }
    fn newPrompts(self: *Editor) void {
        const p = (self.host.prompts orelse return)(self.a) orelse return;
        self.prompt = p.left[(if (std.mem.lastIndexOfScalar(u8, p.left, '\n')) |k| k + 1 else 0)..];
        self.host.right = p.right;
        self.drawn = null;
    }
    fn waiting(ms: i32) bool {
        var pfd = [1]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&pfd, 1, ms);
        return u.ok(rc) and rc > 0;
    }

    // ----- text
    fn insert(self: *Editor, s: []const u8) void {
        const n = self.buf.items.len;
        self.buf.pushN(0, s.len);
        std.mem.copyBackwards(u8, self.buf.items[self.pos + s.len ..], self.buf.items[self.pos..n]);
        @memcpy(self.buf.items[self.pos..][0..s.len], s);
        self.pos += s.len;
    }
    fn remove(self: *Editor, from: usize, to: usize) void {
        std.mem.copyForwards(u8, self.buf.items[from..], self.buf.items[to..]);
        self.buf.items.len -= to - from;
        if (self.pos >= to) self.pos -= to - from else if (self.pos > from) self.pos = from;
    }
    fn kill(self: *Editor, from: usize, to: usize) void {
        if (from == to) return;
        // one kill right after another adds to it
        const old: []const u8 = if (self.kills > 0) killed else "";
        const text = self.buf.items[from..to];
        const new = std.mem.concat(u.alloc, u8, if (from >= self.pos) &.{ old, text } else &.{ text, old }) catch "";
        if (killed.len > 0) u.alloc.free(killed);
        killed = new;
        self.kills = 2;
        self.remove(from, to);
    }
    fn set(self: *Editor, s: []const u8) void {
        self.buf.items.len = 0;
        self.buf.pushSlice(s);
        self.pos = s.len;
    }
    fn prev(self: *const Editor, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (self.buf.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }
    fn next(self: *const Editor, at: usize) usize {
        var i = at;
        while (i < self.buf.items.len) {
            i += 1;
            if (i == self.buf.items.len or self.buf.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }
    fn isWord(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch >= 0x80;
    }
    fn wordLeft(self: *const Editor) usize {
        var i = self.pos;
        while (i > 0 and !isWord(self.buf.items[i - 1])) i -= 1;
        while (i > 0 and isWord(self.buf.items[i - 1])) i -= 1;
        return i;
    }
    fn wordRight(self: *const Editor) usize {
        var i = self.pos;
        while (i < self.buf.items.len and !isWord(self.buf.items[i])) i += 1;
        while (i < self.buf.items.len and isWord(self.buf.items[i])) i += 1;
        return i;
    }

    // ----- history
    fn go(self: *Editor, to: usize) void {
        const n = self.host.historyCount();
        if (to > n or to == self.at) return;
        if (self.at == n) self.stash = self.a.dupe(u8, self.buf.items) catch "";
        self.at = to;
        self.set(if (to == n) self.stash else self.host.history(to));
    }
    /// Up and down inside of a text with several lines first.
    fn vertical(self: *Editor, up: bool) bool {
        const t = self.buf.items;
        const start = if (std.mem.lastIndexOfScalar(u8, t[0..self.pos], '\n')) |k| k + 1 else 0;
        const col = self.pos - start;
        if (up) {
            if (start == 0) return false;
            const before = if (std.mem.lastIndexOfScalar(u8, t[0 .. start - 1], '\n')) |k| k + 1 else 0;
            self.pos = @min(before + col, start - 1);
        } else {
            const end = std.mem.indexOfScalarPos(u8, t, self.pos, '\n') orelse return false;
            const after = std.mem.indexOfScalarPos(u8, t, end + 1, '\n') orelse t.len;
            self.pos = @min(end + 1 + col, after);
        }
        while (self.pos > 0 and self.pos < t.len and t[self.pos] & 0xC0 == 0x80) self.pos -= 1;
        return true;
    }

    /// Ctrl-R. Returns the key that ended the search and still has to do its work.
    fn search(self: *Editor) ?u8 {
        const old = self.a.dupe(u8, self.buf.items) catch return null;
        const old_prompt = self.prompt;
        var text = u.Vec(u8).init(self.a);
        var i = self.host.historyCount();
        var failed = false;
        defer self.prompt = old_prompt;
        while (true) {
            self.prompt = u.allocPrint(self.a, "({s}reverse-i-search)`{s}': ", .{ if (failed) "failed " else "", text.items }) catch return null;
            self.refresh();
            const key = self.byte() orelse return null;
            var from = i;
            switch (key) {
                18 => {}, // the next older one
                7 => {
                    self.set(old);
                    return null;
                },
                8, 127 => {
                    while (text.items.len > 0) {
                        const last = text.items[text.items.len - 1];
                        text.pop();
                        if (last & 0xC0 != 0x80) break;
                    }
                    from = self.host.historyCount();
                },
                else => {
                    if (key < 32) return key;
                    text.push(key);
                    from = @min(i + 1, self.host.historyCount());
                },
            }
            if (text.items.len == 0) continue;
            failed = true;
            while (from > 0) {
                from -= 1;
                const line = self.host.history(from);
                if (std.mem.lastIndexOf(u8, line, text.items)) |k| {
                    self.set(line);
                    self.pos = k;
                    i = from;
                    self.at = from;
                    failed = false;
                    break;
                }
            }
            if (failed) write("\x07");
        }
    }

    // ----- completion
    fn complete(self: *Editor) void {
        const f = self.host.complete orelse return;
        const found = f(self.a, self.buf.items, self.pos);
        if (found.items.len == 0) return write("\x07");
        var common = found.items[0].insert;
        for (found.items[1..]) |it| {
            var k: usize = 0;
            while (k < common.len and k < it.insert.len and common[k] == it.insert[k]) k += 1;
            common = common[0..k];
        }
        while (common.len > 0 and found.items.len > 1 and !std.unicode.utf8ValidateSlice(common)) common = common[0 .. common.len - 1];
        const had = self.buf.items[found.start..self.pos];
        const only = found.items.len == 1;
        const longer = !std.mem.eql(u8, had, common) and (only or common.len >= had.len);
        if (longer) {
            const text = self.a.dupe(u8, common) catch return;
            self.remove(found.start, self.pos);
            self.insert(text);
        }
        if (only) return self.insert(found.items[0].end);
        if (longer) return;
        if (!self.tabbed) {
            self.tabbed = true;
            return write("\x07");
        }
        self.show(found.items);
    }
    fn show(self: *Editor, items: []const Item) void {
        const pos = self.pos;
        self.finish("\r\n");
        if (items.len > 100) {
            write(u.allocPrint(self.a, "Display all {d} possibilities? (y or n)", .{items.len}) catch "");
            const key = self.byte() orelse 'n';
            write("\r\n");
            if (key != 'y' and key != 'Y' and key != ' ') {
                self.pos = pos;
                self.moved();
                return;
            }
        }
        var wide: usize = 0;
        for (items) |it| wide = @max(wide, term.width(it.show));
        wide += 2;
        const across = @max(self.cols / wide, 1);
        const down = (items.len + across - 1) / across;
        var o = u.Vec(u8).init(self.a);
        for (0..down) |r| {
            var i = r;
            while (i < items.len) : (i += down) {
                o.pushSlice(items[i].show);
                if (i + down < items.len) o.pushN(' ', wide - term.width(items[i].show));
            }
            o.pushSlice("\r\n");
        }
        write(o.items);
        self.pos = pos;
        self.moved();
    }

    // ----- keys
    fn escape(self: *Editor) void {
        const b0 = self.byte() orelse return;
        switch (b0) {
            '[', 'O' => {
                var num: [16]u8 = undefined;
                var n: usize = 0;
                const final = while (true) {
                    const b = self.byte() orelse return;
                    if (b >= 0x40 and b <= 0x7e) break b;
                    if (n < num.len) {
                        num[n] = b;
                        n += 1;
                    }
                };
                const arg = num[0..n];
                const ctrl = std.mem.endsWith(u8, arg, ";5") or std.mem.endsWith(u8, arg, ";3");
                switch (final) {
                    'A' => if (!self.vertical(true)) self.go(self.at -| 1),
                    'B' => if (!self.vertical(false)) self.go(self.at + 1),
                    'C' => self.pos = if (ctrl) self.wordRight() else self.next(self.pos),
                    'D' => self.pos = if (ctrl) self.wordLeft() else self.prev(self.pos),
                    'H' => self.pos = 0,
                    'F' => self.pos = self.buf.items.len,
                    '~' => {
                        const code = std.fmt.parseInt(u32, arg[0..(std.mem.indexOfScalar(u8, arg, ';') orelse n)], 10) catch 0;
                        switch (code) {
                            1, 7 => self.pos = 0,
                            4, 8 => self.pos = self.buf.items.len,
                            3 => self.remove(self.pos, self.next(self.pos)),
                            5 => self.page(true),
                            6 => self.page(false),
                            200 => self.paste(),
                            else => {},
                        }
                    },
                    else => {},
                }
            },
            'b' => self.pos = self.wordLeft(),
            'f' => self.pos = self.wordRight(),
            'd' => self.kill(self.pos, self.wordRight()),
            8, 127 => self.kill(self.wordLeft(), self.pos),
            '<' => self.go(0),
            '>' => self.go(self.host.historyCount()),
            '.', '_' => {
                // the last word of the command before
                const n = self.host.historyCount();
                if (n == 0) return;
                const line = std.mem.trimEnd(u8, self.host.history(n - 1), " \t\n");
                self.insert(line[(if (std.mem.lastIndexOfAny(u8, line, " \t\n")) |k| k + 1 else 0)..]);
            },
            'u', 'l', 'c' => {
                while (self.pos < self.buf.items.len and !isWord(self.buf.items[self.pos])) self.pos += 1;
                const end = self.wordRight();
                for (self.buf.items[self.pos..end], 0..) |*ch, k| ch.* = if (b0 == 'u' or b0 == 'c' and k == 0) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
                self.pos = end;
            },
            '#' => {
                self.pos = 0;
                self.insert("#");
                self.queue = "\r";
            },
            else => {},
        }
    }
    /// Text between ESC [200~ and ESC [201~ is taken as it is.
    fn paste(self: *Editor) void {
        var text = u.Vec(u8).init(self.a);
        const end = "\x1b[201~";
        while (!std.mem.endsWith(u8, text.items, end)) text.push(self.byte() orelse return);
        text.items.len -= end.len;
        for (text.items) |*ch| if (ch.* == '\r') {
            ch.* = '\n';
        };
        self.insert(std.mem.trimEnd(u8, text.items, "\n"));
    }

    /// Page Up and Page Down: the lines of the history that start like what was typed, with the cursor at the end.
    fn page(self: *Editor, up: bool) void {
        const at = self.pos;
        const again = at == self.buf.items.len and self.typed <= at and std.mem.eql(u8, self.found, self.buf.items);
        if (again) self.pos = self.typed else self.typed = at;
        const old = self.at;
        self.sameStart(up);
        if (self.at == old) {
            self.pos = at;
            return;
        }
        self.pos = self.buf.items.len;
        self.found = self.a.dupe(u8, self.buf.items) catch "";
    }
    /// Lines of the history that start like the text before the cursor.
    fn sameStart(self: *Editor, up: bool) void {
        const pos = self.pos;
        const lead = self.a.dupe(u8, self.buf.items[0..pos]) catch return;
        const n = self.host.historyCount();
        var i = self.at;
        while (if (up) i > 0 else i < n) {
            i = if (up) i - 1 else i + 1;
            if (i == n) {
                self.go(n);
                break;
            }
            const line = self.host.history(i);
            if (std.mem.startsWith(u8, line, lead) and !std.mem.eql(u8, line, self.buf.items)) {
                self.go(i);
                break;
            }
        } else return write("\x07");
        if (pos > 0) self.pos = @min(pos, self.buf.items.len);
    }
    /// Keys from the terminal go through the bindings; null: read on.
    fn bound(self: *Editor, first: u8) ?[]const u8 {
        const find = self.host.keys orelse return self.a.dupe(u8, &.{first}) catch "";
        var seq = u.Vec(u8).init(self.a);
        seq.push(first);
        while (true) switch (find(seq.items)) {
            .none => return seq.items,
            .more => {
                if (!waiting(400)) return seq.items;
                seq.push(self.byte() orelse return seq.items);
            },
            .keys => |k| return if (k.len == 0) null else k,
            .search => |up| {
                if (!self.vertical(up)) self.sameStart(up);
                return null;
            },
            .call => |name| {
                const f = self.host.call orelse return null;
                const again = f(name, &self.buf, &self.pos);
                self.drawn = null;
                self.newPrompts();
                if (again.len == 0) {
                    self.refresh();
                    return null;
                }
                return again;
            },
        };
    }

    fn run(self: *Editor) Result {
        self.at = self.host.historyCount();
        self.before = u.Vec([]const u8).init(self.a);
        self.refresh();
        while (true) {
            // draw once for what comes at the same time
            if (self.queue.len == 0) {
                if (!waiting(0)) self.update();
                const first = self.byte() orelse return .eof;
                self.queue = self.bound(first) orelse continue;
            }
            const key = self.byte() orelse return .eof;
            const old = self.a.dupe(u8, self.buf.items) catch "";
            self.kills -|= 1;
            if (self.act(key)) |r| return r;
            if (key != 31 and !std.mem.eql(u8, old, self.buf.items)) self.before.push(old);
        }
    }
    /// Does what a key says; a result ends the editing.
    fn act(self: *Editor, key: u8) ?Result {
        const tab = self.tabbed;
        self.tabbed = false;
        {
            switch (key) {
                '\r', '\n' => {
                    self.finish("\r\n");
                    return .{ .line = self.buf.items };
                },
                1 => self.pos = 0,
                2 => self.pos = self.prev(self.pos),
                3 => {
                    self.finish("^C\r\n");
                    return .interrupt;
                },
                4 => {
                    if (self.buf.items.len == 0) {
                        return .eof;
                    }
                    self.remove(self.pos, self.next(self.pos));
                },
                5 => self.pos = self.buf.items.len,
                6 => self.pos = self.next(self.pos),
                8, 127 => self.remove(self.prev(self.pos), self.pos),
                9 => {
                    self.tabbed = tab;
                    self.complete();
                },
                11 => self.kill(self.pos, self.buf.items.len),
                12 => {
                    write("\x1b[H\x1b[2J");
                    self.moved();
                },
                14 => self.go(self.at + 1),
                16 => self.go(self.at -| 1),
                18 => if (self.search()) |k| {
                    self.queue = self.a.dupe(u8, &.{k}) catch "";
                },
                20 => {
                    // swap the two characters around the cursor
                    if (self.pos == 0 or self.buf.items.len < 2) return null;
                    const b = if (self.pos == self.buf.items.len) self.prev(self.pos) else self.pos;
                    const from = self.prev(b);
                    const to = self.next(b);
                    if (from == b) return null;
                    const text = std.mem.concat(self.a, u8, &.{ self.buf.items[b..to], self.buf.items[from..b] }) catch return null;
                    @memcpy(self.buf.items[from..to], text);
                    self.pos = to;
                },
                21 => self.kill(0, if (self.host.kill_all) self.buf.items.len else self.pos),
                31 => if (self.before.items.len > 0) {
                    self.set(self.before.items[self.before.items.len - 1]);
                    self.before.pop();
                },
                22 => if (self.byte()) |b| self.insert(&.{b}),
                23 => {
                    var i = self.pos;
                    while (i > 0 and std.ascii.isWhitespace(self.buf.items[i - 1])) i -= 1;
                    while (i > 0 and !std.ascii.isWhitespace(self.buf.items[i - 1])) i -= 1;
                    self.kill(i, self.pos);
                },
                25 => self.insert(killed),
                27 => self.escape(),
                else => {
                    if (key < 32) return null;
                    var b: [4]u8 = .{ key, 0, 0, 0 };
                    const len = std.unicode.utf8ByteSequenceLength(key) catch 1;
                    for (1..len) |k| b[k] = self.byte() orelse return .eof;
                    self.insert(b[0..len]);
                },
            }
        }
        return null;
    }
};

var current: ?*Editor = null;
/// For a function that is bound to a key: do what `keys` do to the text. False: not now.
pub fn apply(keys: []const u8) bool {
    const ed = current orelse return false;
    if (keys.len == 0) return true;
    if (std.mem.indexOfScalar(u8, "\r\n\t\x03\x0c\x12", keys[0]) != null) return false;
    const outer = ed.queue;
    defer ed.queue = outer;
    ed.queue = keys;
    while (ed.queue.len > 0) if (ed.act(ed.byte() orelse break) != null) break;
    return true;
}

/// The length of the escape sequence at the start of `s`.
fn escapeLen(s: []const u8) usize {
    if (s.len < 2) return s.len;
    if (s[1] == '[') {
        var i: usize = 2;
        while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
        return @min(i + 1, s.len);
    }
    if (s[1] == ']') {
        // up to BEL or ESC \
        var i: usize = 2;
        while (i < s.len) : (i += 1) {
            if (s[i] == 7) return i + 1;
            if (s[i] == 27) return @min(i + 2, s.len);
        }
        return s.len;
    }
    return 2;
}

/// Reads one line from the terminal; `prompt` may have \x01...\x02 around what takes no room.
pub fn read(a: std.mem.Allocator, prompt: []const u8, initial: []const u8, host: Host) Result {
    var old: linux.termios = undefined;
    if (!u.ok(linux.tcgetattr(0, &old))) return .eof;
    var t = old;
    t.iflag.IXON = false;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.cc[@intFromEnum(linux.V.MIN)] = 1;
    t.cc[@intFromEnum(linux.V.TIME)] = 0;
    _ = linux.tcsetattr(0, .DRAIN, &t);
    const nl = if (std.mem.lastIndexOfScalar(u8, prompt, '\n')) |k| k + 1 else 0;
    var ed = Editor{ .a = a, .host = host, .prompt = prompt[nl..], .buf = u.Vec(u8).init(a) };
    ed.set(initial);
    var o = u.Vec(u8).init(a);
    for (prompt[0..nl]) |ch| if (ch != 1 and ch != 2) {
        if (ch == '\n') o.push('\r');
        o.push(ch);
    };
    o.pushSlice("\x1b[?2004h");
    Editor.write(o.items);
    const outer = current;
    current = &ed;
    defer current = outer;
    const result = ed.run();
    Editor.write("\x1b[?2004l");
    _ = linux.tcsetattr(0, .DRAIN, &old);
    return result;
}
