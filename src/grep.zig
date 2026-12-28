// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const u = @import("util.zig");
const mem = @import("memops.zig");
const input = @import("input.zig");
const re = @import("regex.zig");
const dfa = @import("dfa.zig");
const pcre = @import("pcre.zig");
const wcs = @cImport({
    @cInclude("wchar.h");
    @cInclude("wctype.h");
});
const color = @import("color.zig");
const Options = struct {
    color_mode: color.Mode = .never,
    colored: bool = false,
    extended: bool = false,
    fixed: bool = false,
    perl: bool = false,
    insensitive: bool = false,
    invert: bool = false,
    number: bool = false,
    bytes: bool = false,
    count: bool = false,
    quiet: bool = false,
    only: bool = false,
    list: bool = false,
    list_without: bool = false,
    silent: bool = false,
    word: bool = false,
    whole: bool = false,
    recursive: bool = false,
    follow: bool = false,
    text: bool = false,
    ignore_binary: bool = false,
    no_filename: bool = false,
    filename: bool = false,
    null_filename: bool = false,
    delimiter: u8 = '\n',
    before: usize = 0,
    after: usize = 0,
    max: usize = std.math.maxInt(usize),
};
const Pattern = struct { text: []const u8, regex: ?re.Regex = null, literal: bool = false, dfa: ?*dfa.Dfa = null, perl: ?*pcre.Regex = null };
/// With several patterns: one pass over a line for all of them.
const AnyOf = union(enum) {
    none,
    literals: Literals,
    dfa: *dfa.Dfa,

    fn init(patterns: []const Pattern, opts: Options) AnyOf {
        if (opts.perl) return .none;
        if (patterns.len < 2) return .none;
        for (patterns) |p| {
            if (!opts.fixed and !p.literal) break;
        } else return if (Literals.init(patterns, opts.insensitive)) |l| .{ .literals = l } else .none;
        if (opts.fixed or opts.delimiter != '\n') return .none;
        const texts = u.alloc.alloc([]const u8, patterns.len) catch @panic("oom");
        defer u.alloc.free(texts);
        for (texts, patterns) |*t, p| t.* = p.text;
        return if (dfa.compileAny(texts, opts.extended, opts.insensitive)) |d| .{ .dfa = d } else .none;
    }
    fn run(self: AnyOf, line: []const u8) dfa.Result {
        return switch (self) {
            .none => .unknown,
            .literals => |*l| if (l.in(line)) .yes else .no,
            .dfa => |d| d.run(line),
        };
    }
};

/// Many plain strings at once (Wu and Manber): two bytes at the end of a window as long as the
/// shortest string tell how far it can move on.
const Literals = struct {
    patterns: []const Pattern,
    fold: [256]u8,
    window: usize,
    shift: *[65536]u8,
    heads: *[4096]u32, // strings whose window ends in this pair (hashed): index + 1
    chain: []u32,

    fn init(patterns: []const Pattern, insensitive: bool) ?Literals {
        var window: usize = 255;
        for (patterns) |p| {
            window = @min(window, p.text.len);
            if (insensitive) for (p.text) |ch| if (ch >= 0x80) return null;
        }
        if (window < 2) return null;
        var self = Literals{
            .patterns = patterns,
            .fold = undefined,
            .window = window,
            .shift = u.alloc.create([65536]u8) catch @panic("oom"),
            .heads = u.alloc.create([4096]u32) catch @panic("oom"),
            .chain = u.alloc.alloc(u32, patterns.len) catch @panic("oom"),
        };
        for (&self.fold, 0..) |*f, b| f.* = if (insensitive) std.ascii.toLower(@intCast(b)) else @intCast(b);
        @memset(self.shift, @intCast(window - 1));
        @memset(self.heads, 0);
        for (patterns, 0..) |p, k| {
            for (2..window + 1) |end| {
                const s = &self.shift[self.pair(p.text, end)];
                s.* = @min(s.*, @as(u8, @intCast(window - end)));
            }
            const head = &self.heads[bucket(self.pair(p.text, window))];
            self.chain[k] = head.*;
            head.* = @intCast(k + 1);
        }
        return self;
    }
    inline fn pair(self: *const Literals, text: []const u8, end: usize) usize {
        return @as(usize, self.fold[text[end - 2]]) << 8 | self.fold[text[end - 1]];
    }
    inline fn bucket(two: usize) usize {
        return (two ^ two >> 4) & 4095;
    }
    fn in(self: *const Literals, line: []const u8) bool {
        var end = self.window;
        while (end <= line.len) {
            const two = self.pair(line, end);
            const step = self.shift[two];
            if (step > 0) {
                end += step;
                continue;
            }
            const rest = line[end - self.window ..];
            var k = self.heads[bucket(two)];
            next: while (k != 0) : (k = self.chain[k - 1]) {
                const text = self.patterns[k - 1].text;
                if (text.len > rest.len) continue;
                for (text, rest[0..text.len]) |x, y| if (self.fold[x] != self.fold[y]) continue :next;
                return true;
            }
            end += 1;
        }
        return false;
    }
};

const Hit = struct { start: usize, end: usize };
const same = u.same;
fn addPatterns(patterns: *u.Vec(Pattern), text: []const u8) void {
    var parts = std.mem.splitScalar(u8, text, '\n');
    while (parts.next()) |p| patterns.push(.{ .text = p });
}
pub fn run(args: []const []const u8) u8 {
    var opts = Options{};
    var patterns = u.Vec(Pattern).init(u.alloc);
    var files = u.Vec([]const u8).init(u.alloc);
    var explicit = false;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--")) {
            if (same(arg, "--color") or same(arg, "--colour")) opts.color_mode = .auto else if (std.mem.startsWith(u8, arg, "--color=") or std.mem.startsWith(u8, arg, "--colour=")) opts.color_mode = color.parse(arg[(std.mem.indexOfScalar(u8, arg, '=').? + 1)..]) orelse return bad(arg) else if (same(arg, "--extended-regexp")) opts.extended = true else if (same(arg, "--basic-regexp")) opts.extended = false else if (same(arg, "--perl-regexp")) opts.perl = true else if (same(arg, "--fixed-strings")) opts.fixed = true else if (same(arg, "--ignore-case")) opts.insensitive = true else if (same(arg, "--invert-match")) opts.invert = true else if (same(arg, "--line-number")) opts.number = true else if (same(arg, "--count")) opts.count = true else if (same(arg, "--quiet") or same(arg, "--silent")) opts.quiet = true else if (same(arg, "--only-matching")) opts.only = true else if (same(arg, "--word-regexp")) opts.word = true else if (same(arg, "--line-regexp")) opts.whole = true else if (same(arg, "--recursive")) opts.recursive = true else if (same(arg, "--no-filename")) opts.no_filename = true else if (same(arg, "--with-filename")) opts.filename = true else if (same(arg, "--files-with-matches")) opts.list = true else if (same(arg, "--files-without-match")) opts.list_without = true else if (same(arg, "--text")) opts.text = true else if (same(arg, "--no-messages")) opts.silent = true else if (same(arg, "--null-data")) opts.delimiter = 0 else {
                const eq = std.mem.indexOfScalar(u8, arg, '=');
                const name = arg[0 .. eq orelse arg.len];
                const value = if (eq) |at| arg[at + 1 ..] else blk: {
                    i += 1;
                    if (i >= args.len) return bad(arg);
                    break :blk args[i];
                };
                if (same(name, "--regexp")) {
                    addPatterns(&patterns, value);
                    explicit = true;
                } else if (same(name, "--file")) {
                    if (!patternFile(&patterns, value)) return 2;
                    explicit = true;
                } else if (same(name, "--max-count")) opts.max = std.fmt.parseInt(usize, value, 10) catch return bad(arg) else if (same(name, "--after-context")) opts.after = std.fmt.parseInt(usize, value, 10) catch return bad(arg) else if (same(name, "--before-context")) opts.before = std.fmt.parseInt(usize, value, 10) catch return bad(arg) else if (same(name, "--context")) {
                    opts.after = std.fmt.parseInt(usize, value, 10) catch return bad(arg);
                    opts.before = opts.after;
                } else return bad(arg);
            }
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            var k: usize = 1;
            while (k < arg.len) : (k += 1) switch (arg[k]) {
                'E' => opts.extended = true,
                'G' => opts.extended = false,
                'P' => opts.perl = true,
                'F' => opts.fixed = true,
                'i', 'y' => opts.insensitive = true,
                'v' => opts.invert = true,
                'n' => opts.number = true,
                'b' => opts.bytes = true,
                'c' => opts.count = true,
                'q' => opts.quiet = true,
                'o' => opts.only = true,
                'l' => opts.list = true,
                'L' => opts.list_without = true,
                's' => opts.silent = true,
                'w' => opts.word = true,
                'x' => opts.whole = true,
                'r' => opts.recursive = true,
                'R' => {
                    opts.recursive = true;
                    opts.follow = true;
                },
                'a' => opts.text = true,
                'I' => opts.ignore_binary = true,
                'h' => opts.no_filename = true,
                'H' => opts.filename = true,
                'z' => opts.delimiter = 0,
                'Z' => opts.null_filename = true,
                'e', 'f', 'm', 'A', 'B', 'C' => |flag| {
                    const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        if (i >= args.len) return bad(arg);
                        break :blk args[i];
                    };
                    if (flag == 'e') {
                        addPatterns(&patterns, value);
                        explicit = true;
                    } else if (flag == 'f') {
                        if (!patternFile(&patterns, value)) return 2;
                        explicit = true;
                    } else {
                        const n = std.fmt.parseInt(usize, value, 10) catch return bad(arg);
                        switch (flag) {
                            'm' => opts.max = n,
                            'A' => opts.after = n,
                            'B' => opts.before = n,
                            'C' => {
                                opts.before = n;
                                opts.after = n;
                            },
                            else => unreachable,
                        }
                    }
                    break;
                },
                else => return bad(arg),
            };
            continue;
        }
        files.push(arg);
    }
    if (!explicit) {
        if (files.items.len == 0) return bad("missing pattern");
        addPatterns(&patterns, files.items[0]);
        files.items = files.items[1..];
    }
    if (opts.fixed) opts.perl = false;
    if (opts.perl) for (patterns.items) |*pattern| {
        const wrap: [2][]const u8 = if (opts.whole) .{ "(?m:^)(?:", ")(?m:$)" } else if (opts.word) .{ "(?<!\\w)(?:", ")(?!\\w)" } else .{ "", "" };
        const utf = u.utf8Locale();
        pattern.perl = pcre.compile(std.mem.concat(u.alloc, u8, &.{ wrap[0], pattern.text, wrap[1] }) catch return 2, .{
            .insensitive = opts.insensitive,
            .multiline = opts.delimiter == 0,
            .dollar_end = true,
            .utf = utf,
            .unicode = utf,
            .ascii_digits = true,
        }) orelse {
            u.errf("grep: {s}\n", .{pcre.problem.text});
            return 2;
        };
    };
    for (patterns.items) |*pattern| if (!opts.fixed and !opts.perl) {
        // no regex metacharacters (and ASCII when case-folding): use the fast substring search
        pattern.literal = pattern.text.len > 0 and for (pattern.text) |ch| {
            if (std.mem.indexOfScalar(u8, "\\.[]*^$+?(){}|", ch) != null or opts.insensitive and ch >= 0x80) break false;
        } else true;
        if (pattern.literal) continue;
        if (opts.delimiter == '\n') pattern.dfa = dfa.compile(pattern.text, opts.extended, opts.insensitive);
        pattern.regex = re.Regex.init(pattern.text, opts.extended, opts.insensitive) orelse return 2;
    };
    defer for (patterns.items) |*p| {
        if (p.regex) |*regex| regex.deinit();
    };
    // single pattern with a required literal: lets the reader skip non-candidate records in bulk
    const skip_lit: ?[]const u8 = blk: {
        if (patterns.items.len != 1 or opts.invert) break :blk null;
        const p = patterns.items[0];
        if (opts.fixed or p.literal) break :blk if (p.text.len > 0) p.text else null;
        if (p.perl) |x| break :blk if (x.lit.len > 0) x.lit else null;
        if (opts.insensitive) break :blk null;
        break :blk requiredLiteral(p.text, opts.extended);
    };
    const any_of = AnyOf.init(patterns.items, opts);
    if (files.items.len == 0) files.push(if (opts.recursive) "." else "-");
    gnu_ow_quirk = u.getEnv("CMDBOX_GREP_CORRECT") == null;
    opts.colored = color.grepEnabled(opts.color_mode);
    var expanded = u.Vec([]const u8).init(u.alloc);
    var failed = false;
    var ancestors = u.Vec(u.Stat).init(u.alloc);
    for (files.items) |name| expand(name, opts, &expanded, &failed, true, &ancestors);
    const show_name = !opts.no_filename and (opts.filename or files.items.len > 1 or opts.recursive);
    var any = false;
    var group_printed = false;
    for (expanded.items) |name| {
        var rd = input.Reader.open(name, opts.silent, opts.delimiter) orelse {
            failed = true;
            continue;
        };
        rd.split_nul = !opts.text and opts.delimiter != 0;
        defer rd.close();
        var ring = Ring{};
        defer ring.deinit();
        var skipped_binary = false;
        var matches: usize = 0;
        var printed_until: usize = 0;
        var after_until: usize = 0;
        var binary_reported = false;
        var file_printed = false;
        var index: usize = 0;
        var cur: input.Record = undefined;
        while (true) : ({
            if (opts.before > 0) ring.push(index, cur, opts.before);
            index += 1;
        }) {
            if (matches >= opts.max and index >= after_until) break;
            // jump over whole records that cannot match (required literal absent)
            if (skip_lit) |lit| if (opts.before == 0 and index >= after_until) {
                index += rd.skipWithout(lit, opts.insensitive);
            };
            cur = rd.next() orelse break;
            const record = cur;
            const binary = !opts.text and opts.delimiter != 0 and rd.saw_nul;
            if (binary and opts.ignore_binary) {
                skipped_binary = true;
                break;
            }
            const quick = any_of.run(record.text);
            const match = if (quick == .no) false else if (quick == .yes and !opts.word and !opts.whole) true else if (!opts.only and !opts.colored) anyMatch(patterns.items, record.text, opts) else find(patterns.items, record.text, 0, opts) != null;
            const hit = match != opts.invert and matches < opts.max;
            if (hit) {
                matches += 1;
                any = true;
                if (opts.quiet) return 0;
                if (opts.list or opts.list_without) break;
            }
            if (opts.count or opts.list or opts.list_without) continue;
            if (binary) {
                if (hit and !binary_reported) {
                    u.errf("grep: {s}: binary file matches\n", .{displayName(name)});
                    binary_reported = true;
                }
                continue;
            }
            if (hit) {
                if (opts.only) {
                    if (opts.invert) continue;
                    var offset: usize = 0;
                    while (find(patterns.items, record.text, offset, opts)) |found| {
                        if (found.end > found.start) {
                            prefix(name, index + 1, record.offset + found.start, ':', show_name, opts);
                            const active = opts.colored and color.grepStart("ms", color.setting("GREP_COLORS", "mt", "01;31"));
                            u.out(record.text[found.start..found.end]);
                            if (active) color.grepEnd();
                            delimiter(opts);
                        }
                        if (found.end == record.text.len) break;
                        offset = if (found.end > found.start) found.end else found.end + 1;
                    }
                } else {
                    const start = @max(printed_until, index -| opts.before);
                    if (group_printed and (!file_printed or start > printed_until) and (opts.before > 0 or opts.after > 0)) {
                        const active = opts.colored and color.grepStart("se", "36");
                        u.out("--");
                        if (active) color.grepEnd();
                        u.out("\n");
                    }
                    for (start..index) |j| emit(name, ring.get(j), j + 1, '-', show_name, opts, patterns.items);
                    emit(name, record, index + 1, ':', show_name, opts, patterns.items);
                    printed_until = index + 1;
                    after_until = index +| opts.after +| 1;
                    group_printed = true;
                    file_printed = true;
                }
            } else if (index < after_until and !opts.only) {
                emit(name, record, index + 1, '-', show_name, opts, patterns.items);
                printed_until = index + 1;
            }
        }
        if (rd.failed) failed = true;
        if (skipped_binary) {
            if (opts.list_without) printName(name, opts);
            continue;
        }
        if (opts.list and matches > 0 or opts.list_without and matches == 0) printName(name, opts);
        if (opts.count and !opts.list and !opts.list_without) {
            if (show_name) filenamePrefix(name, ':', opts);
            u.outf("{d}\n", .{matches});
        }
    }
    return if (failed) 2 else if (any) 0 else 1;
}
/// Ring of the last `before` records (copied, since reader slices are short-lived).
const Ring = struct {
    slots: u.Vec(Slot) = .{ .a = u.alloc },
    const Slot = struct { text: []u8 = &.{}, len: usize = 0, offset: u64 = 0, terminated: bool = true };
    fn push(self: *Ring, idx: usize, rec: input.Record, cap: usize) void {
        const at = idx % cap;
        if (at >= self.slots.items.len) self.slots.push(.{});
        const slot = &self.slots.items[at];
        if (slot.text.len < rec.text.len) slot.text = (if (slot.text.len == 0) u.alloc.alloc(u8, rec.text.len) else u.alloc.realloc(slot.text, rec.text.len)) catch @panic("oom");
        @memcpy(slot.text[0..rec.text.len], rec.text);
        slot.offset = rec.offset;
        slot.terminated = rec.terminated;
        slot.len = rec.text.len;
    }
    fn get(self: *Ring, idx: usize) input.Record {
        const slot = self.slots.items[idx % self.slots.items.len];
        return .{ .text = slot.text[0..slot.len], .offset = slot.offset, .terminated = slot.terminated };
    }
    fn deinit(self: *Ring) void {
        for (self.slots.items) |slot| if (slot.text.len > 0) u.alloc.free(slot.text);
    }
};

/// Longest literal substring every match of the pattern must contain, or null when none
/// can be proven (alternation, or nothing but metacharacters). Deliberately conservative:
/// anything inside groups or brackets is ignored.
fn requiredLiteral(pat: []const u8, ere: bool) ?[]const u8 {
    var cur_run: [512]u8 = undefined;
    var rlen: usize = 0;
    var best: []const u8 = "";
    var depth: usize = 0;
    var i: usize = 0;
    var best_buf: [512]u8 = undefined;
    while (i < pat.len) : (i += 1) {
        const ch = pat[i];
        var kind: enum { lit, brk, quant, open, close, alt } = .lit;
        var byte = ch;
        if (ch == '\\') {
            if (i + 1 >= pat.len) return null;
            i += 1;
            const e = pat[i];
            if (ere) {
                if (std.ascii.isAlphanumeric(e) or e == '<' or e == '>' or e == '`' or e == '\'') kind = .brk else byte = e;
            } else switch (e) {
                '(' => kind = .open,
                ')' => kind = .close,
                '|' => kind = .alt,
                '{' => {
                    kind = .quant;
                    while (i + 1 < pat.len and !(pat[i] == '\\' and pat[i + 1] == '}')) i += 1;
                    i += 1;
                },
                '+', '?' => kind = .quant,
                else => if (std.ascii.isAlphanumeric(e) or e == '<' or e == '>' or e == '`' or e == '\'') {
                    kind = .brk;
                } else {
                    byte = e;
                },
            }
        } else switch (ch) {
            '*' => kind = .quant,
            '.', '^', '$' => kind = .brk,
            '[' => {
                kind = .brk;
                var j = i + 1;
                if (j < pat.len and pat[j] == '^') j += 1;
                if (j < pat.len and pat[j] == ']') j += 1;
                while (j < pat.len and pat[j] != ']') : (j += 1) {
                    if (pat[j] == '[' and j + 1 < pat.len and (pat[j + 1] == ':' or pat[j + 1] == '.' or pat[j + 1] == '=')) {
                        const t = pat[j + 1];
                        j += 2;
                        while (j + 1 < pat.len and !(pat[j] == t and pat[j + 1] == ']')) j += 1;
                        j += 1;
                    }
                }
                i = j;
            },
            '(' => if (ere) {
                kind = .open;
            },
            ')' => if (ere) {
                kind = .close;
            },
            '|' => if (ere) {
                kind = .alt;
            },
            '+', '?' => if (ere) {
                kind = .quant;
            },
            '{' => if (ere) {
                kind = .quant;
                while (i < pat.len and pat[i] != '}') i += 1;
            },
            else => {},
        }
        switch (kind) {
            .alt => return null,
            .open => {
                if (rlen > 0) {
                    if (rlen > best.len) {
                        @memcpy(best_buf[0..rlen], cur_run[0..rlen]);
                        best = best_buf[0..rlen];
                    }
                    rlen = 0;
                }
                depth += 1;
            },
            .close => {
                if (depth == 0) return null;
                depth -= 1;
            },
            .quant => {
                if (depth == 0) {
                    if (rlen > 0) rlen -= 1;
                    if (rlen > best.len) {
                        @memcpy(best_buf[0..rlen], cur_run[0..rlen]);
                        best = best_buf[0..rlen];
                    }
                    rlen = 0;
                }
            },
            .brk => {
                if (depth == 0 and rlen > best.len) {
                    @memcpy(best_buf[0..rlen], cur_run[0..rlen]);
                    best = best_buf[0..rlen];
                }
                rlen = 0;
            },
            .lit => if (depth == 0) {
                if (rlen == cur_run.len) return null;
                cur_run[rlen] = byte;
                rlen += 1;
            },
        }
    }
    if (depth != 0) return null;
    if (rlen > best.len) {
        @memcpy(best_buf[0..rlen], cur_run[0..rlen]);
        best = best_buf[0..rlen];
    }
    if (best.len == 0) return null;
    return u.alloc.dupe(u8, best) catch null;
}
fn bad(arg: []const u8) u8 {
    u.errf("grep: invalid argument: {s}\n", .{arg});
    return 2;
}
fn patternFile(patterns: *u.Vec(Pattern), name: []const u8) bool {
    const data = input.read(name, false) orelse return false;
    const lines = input.records(data, '\n');
    for (lines.items) |line| patterns.push(.{ .text = line.text });
    return true;
}
fn expand(name: []const u8, opts: Options, files: *u.Vec([]const u8), failed: *bool, command_line: bool, ancestors: *u.Vec(u.Stat)) void {
    if (!command_line and !opts.follow) {
        const st = u.stat(name, false) orelse return;
        if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFLNK) return;
    }
    if (opts.recursive and !same(name, "-") and u.isDir(name)) {
        if (!command_line and !opts.follow) {
            const st = u.stat(name, false) orelse return;
            if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFLNK) return;
        }
        const directory = u.stat(name, true) orelse return;
        for (ancestors.items) |ancestor| if (ancestor.dev == directory.dev and ancestor.ino == directory.ino) {
            failed.* = true;
            if (!opts.silent) u.errf("grep: {s}: recursive directory loop\n", .{name});
            return;
        };
        ancestors.push(directory);
        defer ancestors.pop();
        var entries = u.Vec(u.DirEnt).init(u.alloc);
        if (!u.listDir(name, &entries)) {
            failed.* = true;
            return;
        }
        for (entries.items) |entry| {
            const child = u.allocPrint(u.alloc, "{s}/{s}", .{ name, entry.name }) catch return;
            expand(child, opts, files, failed, false, ancestors);
        }
    } else files.push(name);
}
fn word(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}
fn find(patterns: []const Pattern, line: []const u8, offset: usize, opts: Options) ?Hit {
    var best: ?Hit = null;
    for (patterns) |*pattern| {
        if (pattern.perl) |p| {
            const m = p.exec(line, offset) orelse {
                if (p.limited) {
                    u.flush();
                    u.err("grep: exceeded PCRE's backtracking limit\n");
                    std.process.exit(2);
                }
                continue;
            };
            if (best == null or m[0] < best.?.start) best = .{ .start = @min(m[0], m[1]), .end = m[1] };
            continue;
        }
        var position = offset;
        while (position <= line.len) {
            const hit0: Hit = if (opts.fixed or pattern.literal) blk: {
                var found: ?usize = null;
                if (pattern.text.len <= line.len) {
                    found = if (opts.insensitive) mem.findNoCase(line, position, pattern.text) else mem.find(line, position, pattern.text);
                }
                const start = found orelse break;
                break :blk .{ .start = start, .end = start + pattern.text.len };
            } else blk: {
                // DFA says "no match anywhere in this line": skip the (much slower) regexec
                if (pattern.dfa) |d| {
                    if (position == 0 and d.run(line) == .no) break;
                    var ds: usize = undefined;
                    var de: usize = undefined;
                    switch (d.leftmostLongest(line, position, &ds, &de)) {
                        .yes => break :blk .{ .start = ds, .end = de },
                        .no => break,
                        .unknown => {},
                    }
                }
                const found = pattern.regex.?.span(line, position) orelse break;
                break :blk .{ .start = found.start, .end = found.end };
            };
            var hit = hit0;
            var boundary = boundaryOk(line, hit, opts);
            // GNU -w: when the longest match fails the word test, retry shorter matches at the same start
            if (!boundary and opts.word and !opts.whole and !(opts.fixed or pattern.literal)) {
                var lim = hit.end;
                while (lim > hit.start + 1) {
                    lim -= 1;
                    // GNU quirk (dfasearch.c): the retry's subject length is computed relative to the
                    // -o search offset, so for later matches the window shrinks by that offset
                    // CMDBOX_GREP_CORRECT=1 selects the intended behaviour (window not shrunk)
                    const eff = if (gnu_ow_quirk) (if (lim > offset) lim - offset else 0) else lim;
                    if (eff <= hit.start) break;
                    var cand: Hit = undefined;
                    var via_dfa = false;
                    if (pattern.dfa) |d| {
                        var e: usize = undefined;
                        switch (d.longestAt(line, hit.start, eff, &e)) {
                            .yes => {
                                cand = .{ .start = hit.start, .end = e };
                                via_dfa = true;
                            },
                            .no => break,
                            .unknown => {},
                        }
                    }
                    if (!via_dfa) {
                        const m = pattern.regex.?.spanLimit(line[0..eff], hit.start) orelse break;
                        if (m.start != hit.start) break;
                        cand = .{ .start = m.start, .end = m.end };
                    }
                    if (cand.end == cand.start) break;
                    const m = cand;
                    if (boundaryOk(line, cand, opts)) {
                        hit = cand;
                        boundary = true;
                        break;
                    }
                    lim = m.end;
                }
            }
            if (boundary) {
                if (best == null or hit.start < best.?.start or hit.start == best.?.start and hit.end > best.?.end) best = hit;
                break;
            }
            position = hit.start + 1;
        }
    }
    return best;
}
/// does any pattern match the line? (no span needed, so the DFA can answer outright)
fn anyMatch(patterns: []const Pattern, line: []const u8, opts: Options) bool {
    for (patterns, 0..) |*p, k| {
        if (p.dfa) |d| {
            switch (d.run(line)) {
                .no => continue,
                .yes => if (!opts.whole and !opts.word) return true,
                .unknown => {},
            }
        }
        if (find(patterns[k .. k + 1], line, 0, opts) != null) return true;
    }
    return false;
}
/// word constituent at line[idx] (GNU: letters, digits, '_' in the current locale)
fn wordAt(line: []const u8, idx: usize) bool {
    const b = line[idx];
    if (b < 0x80) return word(b);
    var wide: wcs.wchar_t = undefined;
    var st = std.mem.zeroes(wcs.mbstate_t);
    const n = wcs.mbrtowc(&wide, line[idx..].ptr, line.len - idx, &st);
    if (n == 0 or n == std.math.maxInt(usize) or n == std.math.maxInt(usize) - 1) return false;
    return wcs.iswalnum(@intCast(wide)) != 0;
}
/// word constituent ending just before `end`
fn wordBefore(line: []const u8, end: usize) bool {
    var s = end - 1;
    if (line[s] < 0x80) return word(line[s]);
    var k: usize = 0;
    while (s > 0 and k < 3 and (line[s] & 0xC0) == 0x80) : (k += 1) s -= 1;
    return wordAt(line[0..end], s);
}
/// GNU grep 3.x computes the shorter-match window relative to the -o offset (a bug);
/// reproduce it by default for output parity, unless CMDBOX_GREP_CORRECT is set.
var gnu_ow_quirk = true;

fn boundaryOk(line: []const u8, hit: Hit, opts: Options) bool {
    return (!opts.whole or hit.start == 0 and hit.end == line.len) and (!opts.word or (hit.start == 0 or !wordBefore(line, hit.start)) and (hit.end == line.len or !wordAt(line, hit.end)));
}
fn displayName(name: []const u8) []const u8 {
    return if (same(name, "-")) "(standard input)" else name;
}
fn delimiter(opts: Options) void {
    const d = [_]u8{opts.delimiter};
    u.out(&d);
}
fn coloredText(text: []const u8, key: []const u8, fallback: []const u8, opts: Options) void {
    const active = opts.colored and color.grepStart(key, fallback);
    u.out(text);
    if (active) color.grepEnd();
}
fn printName(name: []const u8, opts: Options) void {
    coloredText(displayName(name), "fn", "35", opts);
    if (opts.null_filename) u.out(&.{0}) else u.out("\n");
}
fn filenamePrefix(name: []const u8, separator: u8, opts: Options) void {
    coloredText(displayName(name), "fn", "35", opts);
    if (opts.null_filename) u.out(&.{0}) else coloredText(&.{separator}, "se", "36", opts);
}
fn prefix(name: []const u8, number: usize, offset: u64, sep: u8, show_name: bool, opts: Options) void {
    if (show_name) filenamePrefix(name, sep, opts);
    var buffer: [32]u8 = undefined;
    if (opts.number) {
        const text = u.bufPrint(&buffer, "{d}", .{number}) catch return;
        coloredText(text, "ln", "32", opts);
        coloredText(&.{sep}, "se", "36", opts);
    }
    if (opts.bytes) {
        const text = u.bufPrint(&buffer, "{d}", .{offset}) catch return;
        coloredText(text, "bn", "32", opts);
        coloredText(&.{sep}, "se", "36", opts);
    }
}
fn emit(name: []const u8, record: input.Record, number: usize, sep: u8, show_name: bool, opts: Options, patterns: []const Pattern) void {
    prefix(name, number, record.offset, sep, show_name, opts);
    if (!opts.colored) {
        u.out(record.text);
        delimiter(opts);
        return;
    }
    var selected = sep == ':';
    if (opts.invert and color.has("GREP_COLORS", "rv")) selected = !selected;
    const base = if (selected) "sl" else "cx";
    const base_active = color.grepStart(base, "");
    var position: usize = 0;
    var search: usize = 0;
    var base_current = base_active;
    while (find(patterns, record.text, search, opts)) |hit| {
        if (hit.end > hit.start) {
            u.out(record.text[position..hit.start]);
            const active = color.grepStart(if (sep == ':') "ms" else "mc", color.setting("GREP_COLORS", "mt", "01;31"));
            u.out(record.text[hit.start..hit.end]);
            position = hit.end;
            if (active) {
                color.grepEnd();
                base_current = false;
                if (base_active and hit.end < record.text.len) base_current = color.grepStart(base, "");
            }
        }
        if (hit.end == record.text.len) break;
        search = if (hit.end > hit.start) hit.end else hit.end + 1;
    }
    u.out(record.text[position..]);
    if (base_current) color.grepEnd();
    delimiter(opts);
}
