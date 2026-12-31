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
const getopt = @import("getopt.zig");
const linux = std.os.linux;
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
    line_buffered: bool = false,
    align_tab: bool = false,
    skip_dirs: bool = false,
    skip_devices: ?bool = null,
    context: bool = false, // -A, -B or -C was given, if only with 0
    group_separator: ?[]const u8 = "--",
    names: []const Glob = &.{}, // --include and --exclude, in order
    dirs: []const Glob = &.{}, // --exclude-dir
};
const Glob = struct {
    text: [:0]const u8,
    include: bool = false,
    fn matches(self: Glob, name: []const u8) bool {
        return fnm.fnmatch(self.text.ptr, u.zstr(name).ptr, 0) == 0;
    }
    /// A name on the command line: all of it, or what follows any of its slashes.
    fn matchesOperand(self: Glob, name: []const u8) bool {
        if (self.matches(name)) return true;
        for (name, 0..) |ch, i| if (ch == '/' and i + 1 < name.len and name[i + 1] != '/' and self.matches(name[i + 1 ..])) return true;
        return false;
    }
};
const fnm = @cImport(@cInclude("fnmatch.h"));
/// Do --include and --exclude leave this file out? The last one that matches decides.
fn leftOut(globs: []const Glob, name: []const u8, operand: bool) bool {
    var k = globs.len;
    while (k > 0) {
        k -= 1;
        if (if (operand) globs[k].matchesOperand(name) else globs[k].matches(name)) return !globs[k].include;
    }
    return globs.len > 0 and globs[0].include;
}
var stdin_label: []const u8 = "(standard input)";

const Pattern = struct { text: []const u8, regex: ?re.Regex = null, literal: bool = false, dfa: ?*dfa.Dfa = null, perl: ?*pcre.Regex = null };
/// With several patterns: one pass over a line for all of them.
const AnyOf = union(enum) {
    none,
    literals: Literals,
    dfa: *dfa.Dfa,

    fn init(patterns: []const Pattern, opts: Options) AnyOf {
        if (opts.perl) return .none;
        if (patterns.len == 1 and !opts.fixed) {
            // "abc|xyz|qq": a line matches when one of the plain branches is in it
            const branches = literalBranches(patterns[0].text, opts.extended, opts.insensitive) orelse return .none;
            // with short strings the jumps are too small to beat the automaton
            for (branches) |b| if (b.text.len < 5) return .none;
            return if (Literals.init(branches, opts.insensitive)) |l| .{ .literals = l } else .none;
        }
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
    fn run(self: *const AnyOf, line: []const u8) dfa.Result {
        return switch (self.*) {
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

/// The branches of a pattern that is only plain strings joined by "|" ("\\|" in a BRE), or null.
fn literalBranches(text: []const u8, ere: bool, insensitive: bool) ?[]const Pattern {
    const meta = if (ere) "\\.[]*^$+?(){}|" else "\\.[]*^$";
    var out = u.Vec(Pattern).init(u.alloc);
    var start: usize = 0;
    var i: usize = 0;
    while (true) {
        const end = i >= text.len;
        const sep = if (end) 0 else if (ere) @as(usize, @intFromBool(text[i] == '|')) else if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == '|') @as(usize, 2) else 0;
        if (end or sep > 0) {
            if (i == start) return null; // an empty branch matches every line
            out.push(.{ .text = text[start..i], .literal = true });
            if (end) break;
            i += sep;
            start = i;
            continue;
        }
        const ch = text[i];
        if (std.mem.indexOfScalar(u8, meta, ch) != null or insensitive and ch >= 0x80) return null;
        i += 1;
    }
    if (out.items.len < 2) return null;
    return out.items;
}

const Hit = struct { start: usize, end: usize };
const same = u.same;
fn addPatterns(patterns: *u.Vec(Pattern), text: []const u8) void {
    var parts = std.mem.splitScalar(u8, text, '\n');
    while (parts.next()) |p| patterns.push(.{ .text = p });
}
const EXCLUDE = 210;
const long_options = [_]getopt.Opt{
    .{ .name = "extended-regexp", .key = 'E' },     .{ .name = "fixed-strings", .key = 'F' },       .{ .name = "basic-regexp", .key = 'G' },
    .{ .name = "perl-regexp", .key = 'P' },         .{ .name = "regexp", .key = 'e', .arg = .req }, .{ .name = "file", .key = 'f', .arg = .req },
    .{ .name = "ignore-case", .key = 'i' },         .{ .key = 'y' },                                .{ .name = "no-ignore-case", .key = 211 },
    .{ .name = "word-regexp", .key = 'w' },         .{ .name = "line-regexp", .key = 'x' },         .{ .name = "null-data", .key = 'z' },
    .{ .name = "no-messages", .key = 's' },         .{ .name = "invert-match", .key = 'v' },        .{ .name = "version", .key = 'V' },
    .{ .name = "help", .key = getopt.HELP },        .{ .name = "max-count", .key = 'm', .arg = .req }, .{ .name = "byte-offset", .key = 'b' },
    .{ .name = "line-number", .key = 'n' },         .{ .name = "line-buffered", .key = 212 },       .{ .name = "with-filename", .key = 'H' },
    .{ .name = "no-filename", .key = 'h' },         .{ .name = "label", .key = 213, .arg = .req },  .{ .name = "only-matching", .key = 'o' },
    .{ .name = "quiet", .key = 'q' },               .{ .name = "silent", .key = 'q' },              .{ .name = "binary-files", .key = 214, .arg = .req },
    .{ .name = "text", .key = 'a' },                .{ .key = 'I' },                                .{ .name = "directories", .key = 'd', .arg = .req },
    .{ .name = "devices", .key = 'D', .arg = .req }, .{ .name = "recursive", .key = 'r' },          .{ .name = "dereference-recursive", .key = 'R' },
    .{ .name = "include", .key = 215, .arg = .req }, .{ .name = "exclude", .key = EXCLUDE, .arg = .req }, .{ .name = "exclude-from", .key = 216, .arg = .req },
    .{ .name = "exclude-dir", .key = 217, .arg = .req }, .{ .name = "files-without-match", .key = 'L' }, .{ .name = "files-with-matches", .key = 'l' },
    .{ .name = "count", .key = 'c' },               .{ .name = "initial-tab", .key = 'T' },         .{ .name = "null", .key = 'Z' },
    .{ .name = "before-context", .key = 'B', .arg = .req }, .{ .name = "after-context", .key = 'A', .arg = .req }, .{ .name = "context", .key = 'C', .arg = .req },
    .{ .name = "group-separator", .key = 218, .arg = .req }, .{ .name = "no-group-separator", .key = 219 }, .{ .name = "color", .key = 220, .arg = .opt },
    .{ .name = "colour", .key = 220, .arg = .opt }, .{ .name = "binary", .key = 'U' },              .{ .name = "unix-byte-offsets", .key = 'u' },
    .{ .key = '0' },                                .{ .key = '1' },                                .{ .key = '2' },
    .{ .key = '3' },                                .{ .key = '4' },                                .{ .key = '5' },
    .{ .key = '6' },                                .{ .key = '7' },                                .{ .key = '8' },
    .{ .key = '9' },
};
const usage_line = "Usage: grep [OPTION]... PATTERNS [FILE]...\n";
fn usage() u8 {
    u.err(usage_line ++ "Try 'grep --help' for more information.\n");
    return 2;
}
fn wrong(value: []const u8, comptime what: []const u8) u8 {
    if (value.len > 0) u.errf("grep: {s}: " ++ what ++ "\n", .{value}) else u.err("grep: " ++ what ++ "\n");
    return 2;
}
fn number(text: []const u8) ?usize {
    if (text.len == 0) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(usize, text, 10) catch std.math.maxInt(usize);
}
pub fn egrep(args: []const []const u8) u8 {
    return runAs(args, .{ .extended = true });
}
pub fn fgrep(args: []const []const u8) u8 {
    return runAs(args, .{ .fixed = true });
}
pub fn run(args: []const []const u8) u8 {
    return runAs(args, .{});
}
fn runAs(args: []const []const u8, defaults: Options) u8 {
    var opts = defaults;
    var patterns = u.Vec(Pattern).init(u.alloc);
    var names = u.Vec(Glob).init(u.alloc);
    var dirs = u.Vec(Glob).init(u.alloc);
    var explicit = false;
    var matcher: ?u8 = if (defaults.extended) 'E' else if (defaults.fixed) 'F' else null;
    var context: ?usize = null; // -C and -NUM: for what -A and -B leave open
    var before: ?usize = null;
    var after: ?usize = null;
    var digits_from: usize = std.math.maxInt(usize); // the argument the digits of -NUM are from
    var parser = getopt.Parser.init("grep", args, &long_options);
    parser.no_hint = true;
    while (true) {
        const at = parser.i;
        const it = (parser.next() catch return usage()) orelse break;
        const value = it.val orelse "";
        switch (it.key) {
            '0'...'9' => {
                const old = if (digits_from == at) context.? else 0;
                context = old *| 10 +| (it.key - '0');
                digits_from = at;
            },
            'E', 'G', 'F', 'P' => |kind| {
                if (matcher) |m| if (m != kind) return wrong("", "conflicting matchers specified");
                matcher = kind;
                opts.extended = kind == 'E';
                opts.fixed = kind == 'F';
                opts.perl = kind == 'P';
            },
            'i', 'y' => opts.insensitive = true,
            211 => opts.insensitive = false,
            'v' => opts.invert = true,
            'n' => opts.number = true,
            'b' => opts.bytes = true,
            'c' => opts.count = true,
            'q' => opts.quiet = true,
            'o' => opts.only = true,
            'l' => {
                opts.list = true;
                opts.list_without = false;
            },
            'L' => {
                opts.list_without = true;
                opts.list = false;
            },
            's' => opts.silent = true,
            'w' => opts.word = true,
            'x' => opts.whole = true,
            'r' => {
                opts.recursive = true;
                opts.follow = false;
            },
            'R' => {
                opts.recursive = true;
                opts.follow = true;
            },
            'a' => opts.text = true,
            'I' => opts.ignore_binary = true,
            'h' => {
                opts.no_filename = true;
                opts.filename = false;
            },
            'H' => {
                opts.filename = true;
                opts.no_filename = false;
            },
            'z' => opts.delimiter = 0,
            'Z' => opts.null_filename = true,
            'T' => opts.align_tab = true,
            'U', 'u' => {},
            'e' => {
                addPatterns(&patterns, value);
                explicit = true;
            },
            'f' => {
                if (!patternFile(&patterns, value)) return 2;
                explicit = true;
            },
            'm' => opts.max = if (value.len > 1 and value[0] == '-' and number(value[1..]) != null) std.math.maxInt(usize) else number(value) orelse return wrong("", "invalid max count"),
            'A' => after = number(value) orelse return wrong(value, "invalid context length argument"),
            'B' => before = number(value) orelse return wrong(value, "invalid context length argument"),
            'C' => context = number(value) orelse return wrong(value, "invalid context length argument"),
            212 => opts.line_buffered = true,
            213 => stdin_label = value,
            214 => {
                opts.text = same(value, "text");
                opts.ignore_binary = same(value, "without-match");
                if (!opts.text and !opts.ignore_binary and !same(value, "binary")) return wrong(value, "unknown binary-files type");
            },
            'd' => {
                opts.recursive = same(value, "recurse");
                opts.skip_dirs = same(value, "skip");
                if (!opts.recursive and !opts.skip_dirs and !same(value, "read")) {
                    u.errf("grep: invalid argument '{s}' for '--directories'\nValid arguments are:\n  - 'read'\n  - 'recurse'\n  - 'skip'\n", .{value});
                    return usage();
                }
            },
            'D' => {
                opts.skip_devices = same(value, "skip");
                if (!opts.skip_devices.? and !same(value, "read")) return wrong("", "unknown devices method");
            },
            215, EXCLUDE => names.push(.{ .text = u.zstr(value), .include = it.key == 215 }),
            216 => {
                const data = input.read(value, false) orelse return 2;
                for (input.records(data, '\n').items) |line| if (line.text.len > 0) names.push(.{ .text = u.zstr(line.text) });
            },
            217 => {
                const end = std.mem.trimEnd(u8, value, "/");
                dirs.push(.{ .text = u.zstr(if (end.len > 0) end else value) });
            },
            218 => opts.group_separator = value,
            219 => opts.group_separator = null,
            220 => opts.color_mode = if (it.val) |v| color.parse(v) orelse return usage() else .auto,
            'V' => {
                u.out("grep (cmdbox, compatible with GNU grep) 3.12\n");
                return 0;
            },
            getopt.HELP => {
                u.out(usage_line);
                u.out(u.helpText("grep"));
                return 0;
            },
            else => return usage(),
        }
    }
    var files = parser.operands;
    opts.after = after orelse context orelse 0;
    opts.before = before orelse context orelse 0;
    opts.context = after != null or before != null or context != null;
    opts.names = names.items;
    opts.dirs = dirs.items;
    if (!explicit) {
        if (files.items.len == 0) return usage();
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
        const lit = requiredLiteral(p.text, opts.extended) orelse break :blk null;
        // the reader folds ASCII only
        if (opts.insensitive) for (lit) |ch| if (ch >= 0x80) break :blk null;
        break :blk lit;
    };
    const any_of = AnyOf.init(patterns.items, opts);
    const implied = files.items.len == 0;
    if (implied) files.push(if (opts.recursive) "." else "-");
    gnu_ow_quirk = u.getEnv("CMDBOX_GREP_CORRECT") == null;
    opts.colored = color.grepEnabled(opts.color_mode);
    var expanded = u.Vec(Source).init(u.alloc);
    var failed = false;
    var ancestors = u.Vec(u.Stat).init(u.alloc);
    for (files.items) |name| expand(name, opts, &expanded, &failed, if (implied) .implied else .operand, &ancestors);
    var any = false;
    var group_printed = false;
    for (expanded.items) |source| {
        const name = source.name;
        const show_name = !opts.no_filename and (opts.filename or files.items.len > 1 or source.found);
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
            defer if (opts.line_buffered) u.flush();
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
                    if (group_printed and (!file_printed or start > printed_until) and opts.context and opts.group_separator != null) {
                        const active = opts.colored and color.grepStart("se", "36");
                        u.out(opts.group_separator.?);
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
fn patternFile(patterns: *u.Vec(Pattern), name: []const u8) bool {
    const data = input.read(name, false) orelse return false;
    const lines = input.records(data, '\n');
    for (lines.items) |line| patterns.push(.{ .text = line.text });
    return true;
}
const Source = struct { name: []const u8, found: bool }; // found in a directory, not named
const From = enum { operand, implied, directory };
fn expand(name: []const u8, opts: Options, files: *u.Vec(Source), failed: *bool, from: From, ancestors: *u.Vec(u.Stat)) void {
    const command_line = from != .directory;
    const base = if (command_line) name else u.basename(name);
    if (!same(name, "-") or !command_line) if (u.stat(name, command_line or opts.follow)) |st| {
        const kind = st.mode & linux.S.IFMT;
        if (kind == linux.S.IFDIR) {
            if (opts.skip_dirs) return;
            if (opts.recursive and from != .implied) for (opts.dirs) |g| if (if (command_line) g.matchesOperand(std.mem.trimEnd(u8, name, "/")) else g.matches(base)) return;
        } else {
            if (kind == linux.S.IFLNK) return; // only met below a directory
            if (kind != linux.S.IFREG and (opts.skip_devices orelse !command_line)) return;
            if (leftOut(opts.names, base, command_line)) return;
        }
    } else if (!command_line and leftOut(opts.names, base, false)) return;
    if (opts.recursive and !same(name, "-") and u.isDir(name)) {
        if (!command_line and !opts.follow) {
            const st = u.stat(name, false) orelse return;
            if (st.mode & std.os.linux.S.IFMT == std.os.linux.S.IFLNK) return;
        }
        const directory = u.stat(name, true) orelse return;
        for (ancestors.items) |ancestor| if (ancestor.dev == directory.dev and ancestor.ino == directory.ino) {
            if (!opts.silent) u.errf("grep: {s}: warning: recursive directory loop\n", .{name});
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
            const child = (if (from == .implied) u.alloc.dupe(u8, entry.name) else u.allocPrint(u.alloc, "{s}{s}{s}", .{ name, if (std.mem.endsWith(u8, name, "/")) "" else "/", entry.name })) catch return;
            expand(child, opts, files, failed, .directory, ancestors);
        }
    } else files.push(.{ .name = name, .found = !command_line });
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
    return if (same(name, "-")) stdin_label else name;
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
fn prefix(name: []const u8, line_number: usize, offset: u64, sep: u8, show_name: bool, opts: Options) void {
    if (show_name) filenamePrefix(name, sep, opts);
    var buffer: [32]u8 = undefined;
    if (opts.number) {
        const text = (if (opts.align_tab) u.bufPrint(&buffer, "{d:>2}", .{line_number}) else u.bufPrint(&buffer, "{d}", .{line_number})) catch return;
        coloredText(text, "ln", "32", opts);
        coloredText(&.{sep}, "se", "36", opts);
    }
    if (opts.bytes) {
        const text = (if (opts.align_tab) u.bufPrint(&buffer, "{d:>2}", .{offset}) else u.bufPrint(&buffer, "{d}", .{offset})) catch return;
        coloredText(text, "bn", "32", opts);
        coloredText(&.{sep}, "se", "36", opts);
    }
    if (opts.align_tab and (show_name or opts.number or opts.bytes)) u.out("\t");
}
fn emit(name: []const u8, record: input.Record, line_number: usize, sep: u8, show_name: bool, opts: Options, patterns: []const Pattern) void {
    prefix(name, line_number, record.offset, sep, show_name, opts);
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
