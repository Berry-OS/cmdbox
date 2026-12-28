// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// rg - recursive search in the manner of ripgrep 14 (options, output and exit status).
const std = @import("std");
const u = @import("util.zig");
const mem = @import("memops.zig");
const input = @import("input.zig");
const color = @import("color.zig");
const charset = @import("charset.zig");
const re = @import("rgregex.zig");
const ig = @import("ignore.zig");
const pools = @import("rgpool.zig");
const linux = std.os.linux;
const same = u.same;
const starts = std.mem.startsWith;

const Mode = enum { search, count, count_matches, with, without, files, types, json };
const Sort = enum { path, modified, accessed, created };
const Encoding = enum { auto, none, utf16le, utf16be, legacy };
const Style = struct {
    fg: []const u8 = "",
    bg: []const u8 = "",
    bold: bool = false,
    intense: bool = false,
    underline: bool = false,
    italic: bool = false,
    start: []const u8 = "", // escape sequence; empty: nothing to do
};

const Settings = struct {
    mode: Mode = .search,
    regex: re.Options = .{},
    hybrid: bool = false, // -P only if the pattern needs it
    stats: bool = false,
    invert: bool = false,
    quiet: bool = false,
    text: bool = false,
    binary: bool = false,
    only: bool = false,
    vimgrep: bool = false,
    passthru: bool = false,
    stop_on_nonmatch: bool = false,
    include_zero: bool = false,
    trim: bool = false,
    preview: bool = false,
    null_name: bool = false,
    line_buffered: ?bool = null,
    number: ?bool = null,
    column: ?bool = null,
    offset: bool = false,
    names: ?bool = null,
    heading: ?bool = null,
    before: ?usize = null,
    after: ?usize = null,
    context: usize = 0,
    max: usize = std.math.maxInt(usize),
    max_columns: usize = 0,
    replace: ?[]const u8 = null,
    separator: ?[]const u8 = "--",
    match_sep: []const u8 = ":",
    context_sep: []const u8 = "-",
    path_sep: ?u8 = null,
    color: enum { never, auto, always } = .auto,
    zip: bool = false,
    pre: []const u8 = "",
    encoding: Encoding = .auto,
    legacy: charset.Charset = .utf8,
    sort: Sort = .path,
    reverse: bool = false,
    ignore_files: bool = true,
    use_global: bool = true,
    glob_icase: bool = false,
    no_config: bool = false,
    threads: usize = 0,

    styles: [4]Style = .{ .{ .fg = "35" }, .{ .fg = "32" }, .{}, .{ .fg = "31", .bold = true } },
    // decided once all options are known
    colored: bool = false,
    need_spans: bool = false,
    flush: bool = false,
};
const Part = enum(u8) { path, line, column, match };

var o: Settings = .{};
var rx: *re.Regex = undefined;
var walker: ig.Walker = undefined;
var pre_globs: ig.Overrides = undefined;
var totals: Totals = .{};
var pool: ?Pool = null;
var queue: u.Vec(Queued) = undefined;
var stdout_file: ?u.Stat = null;

const Totals = extern struct { matches: usize = 0, lines: usize = 0, files_matched: usize = 0, files: usize = 0, printed: u64 = 0, searched: u64 = 0, nanos: i64 = 0 };
const Queued = struct { path: []const u8, explicit: bool, time: i128 };

// ------------------------------------------------------------------ options
const F = enum {
    regexp,
    file,
    pre,
    pre_glob,
    search_zip,
    case_sensitive,
    crlf,
    encoding,
    engine,
    fixed,
    ignore_case,
    invert,
    whole,
    max_count,
    multiline,
    dotall,
    unicode,
    null_data,
    pcre2,
    hybrid,
    smart,
    stop,
    text,
    word,
    binary,
    follow,
    glob,
    glob_icase,
    hidden,
    iglob,
    ignore_file,
    ignore_icase,
    max_depth,
    max_size,
    ignore,
    ignore_dot,
    ignore_exclude,
    ignore_files,
    ignore_global,
    ignore_parent,
    ignore_vcs,
    require_git,
    one_fs,
    type,
    type_not,
    type_add,
    type_clear,
    unrestricted,
    after,
    before,
    context,
    block,
    offset,
    color,
    colors,
    column,
    separator,
    no_separator,
    context_sep,
    match_sep,
    heading,
    include_zero,
    line_buffered,
    number,
    no_number,
    max_columns,
    preview,
    null_name,
    only,
    path_sep,
    passthru,
    pretty,
    quiet,
    replace,
    sort,
    sortr,
    sort_files,
    trim,
    vimgrep,
    with_name,
    no_name,
    count,
    count_matches,
    with,
    without,
    json,
    ignore_messages,
    messages,
    stats,
    files,
    config,
    type_list,
    version,
    help,
    pcre2_version,
    generate,
    threads,
    accept,
    accept_value,
};
/// `off`: the name that switches the option off. Names that start with "no-" switch off something that is on.
const Flag = struct { []const u8, u8, F, enum { switch_, value, negative }, []const u8 };
const flags = [_]Flag{
    .{ "regexp", 'e', .regexp, .value, "" },
    .{ "file", 'f', .file, .value, "" },
    .{ "pre", 0, .pre, .value, "no-pre" },
    .{ "pre-glob", 0, .pre_glob, .value, "" },
    .{ "search-zip", 'z', .search_zip, .switch_, "no-search-zip" },
    .{ "case-sensitive", 's', .case_sensitive, .switch_, "" },
    .{ "crlf", 0, .crlf, .switch_, "no-crlf" },
    .{ "encoding", 'E', .encoding, .value, "no-encoding" },
    .{ "engine", 0, .engine, .value, "" },
    .{ "fixed-strings", 'F', .fixed, .switch_, "no-fixed-strings" },
    .{ "ignore-case", 'i', .ignore_case, .switch_, "" },
    .{ "invert-match", 'v', .invert, .switch_, "no-invert-match" },
    .{ "line-regexp", 'x', .whole, .switch_, "" },
    .{ "max-count", 'm', .max_count, .value, "" },
    .{ "multiline", 'U', .multiline, .switch_, "no-multiline" },
    .{ "multiline-dotall", 0, .dotall, .switch_, "no-multiline-dotall" },
    .{ "no-unicode", 0, .unicode, .negative, "unicode" },
    .{ "no-pcre2-unicode", 0, .unicode, .negative, "pcre2-unicode" },
    .{ "null-data", 0, .null_data, .switch_, "" },
    .{ "pcre2", 'P', .pcre2, .switch_, "no-pcre2" },
    .{ "smart-case", 'S', .smart, .switch_, "" },
    .{ "stop-on-nonmatch", 0, .stop, .switch_, "" },
    .{ "text", 'a', .text, .switch_, "no-text" },
    .{ "word-regexp", 'w', .word, .switch_, "" },
    .{ "binary", 0, .binary, .switch_, "no-binary" },
    .{ "follow", 'L', .follow, .switch_, "no-follow" },
    .{ "glob", 'g', .glob, .value, "" },
    .{ "glob-case-insensitive", 0, .glob_icase, .switch_, "no-glob-case-insensitive" },
    .{ "hidden", '.', .hidden, .switch_, "no-hidden" },
    .{ "iglob", 0, .iglob, .value, "" },
    .{ "ignore-file", 0, .ignore_file, .value, "" },
    .{ "ignore-file-case-insensitive", 0, .ignore_icase, .switch_, "no-ignore-file-case-insensitive" },
    .{ "max-depth", 'd', .max_depth, .value, "" },
    .{ "maxdepth", 0, .max_depth, .value, "" },
    .{ "max-filesize", 0, .max_size, .value, "" },
    .{ "no-ignore", 0, .ignore, .negative, "ignore" },
    .{ "no-ignore-dot", 0, .ignore_dot, .negative, "ignore-dot" },
    .{ "no-ignore-exclude", 0, .ignore_exclude, .negative, "ignore-exclude" },
    .{ "no-ignore-files", 0, .ignore_files, .negative, "ignore-files" },
    .{ "no-ignore-global", 0, .ignore_global, .negative, "ignore-global" },
    .{ "no-ignore-parent", 0, .ignore_parent, .negative, "ignore-parent" },
    .{ "no-ignore-vcs", 0, .ignore_vcs, .negative, "ignore-vcs" },
    .{ "no-require-git", 0, .require_git, .negative, "require-git" },
    .{ "one-file-system", 0, .one_fs, .switch_, "no-one-file-system" },
    .{ "type", 't', .type, .value, "" },
    .{ "type-not", 'T', .type_not, .value, "" },
    .{ "type-add", 0, .type_add, .value, "" },
    .{ "type-clear", 0, .type_clear, .value, "" },
    .{ "unrestricted", 'u', .unrestricted, .switch_, "" },
    .{ "after-context", 'A', .after, .value, "" },
    .{ "before-context", 'B', .before, .value, "" },
    .{ "context", 'C', .context, .value, "" },
    .{ "block-buffered", 0, .block, .switch_, "no-block-buffered" },
    .{ "byte-offset", 'b', .offset, .switch_, "no-byte-offset" },
    .{ "color", 0, .color, .value, "" },
    .{ "colors", 0, .colors, .value, "" },
    .{ "column", 0, .column, .switch_, "no-column" },
    .{ "context-separator", 0, .separator, .value, "" },
    .{ "no-context-separator", 0, .no_separator, .switch_, "" },
    .{ "field-context-separator", 0, .context_sep, .value, "" },
    .{ "field-match-separator", 0, .match_sep, .value, "" },
    .{ "heading", 0, .heading, .switch_, "no-heading" },
    .{ "include-zero", 0, .include_zero, .switch_, "no-include-zero" },
    .{ "line-buffered", 0, .line_buffered, .switch_, "no-line-buffered" },
    .{ "line-number", 'n', .number, .switch_, "" },
    .{ "no-line-number", 'N', .no_number, .switch_, "" },
    .{ "max-columns", 'M', .max_columns, .value, "" },
    .{ "max-columns-preview", 0, .preview, .switch_, "no-max-columns-preview" },
    .{ "null", '0', .null_name, .switch_, "" },
    .{ "only-matching", 'o', .only, .switch_, "" },
    .{ "path-separator", 0, .path_sep, .value, "" },
    .{ "passthru", 0, .passthru, .switch_, "" },
    .{ "passthrough", 0, .passthru, .switch_, "" },
    .{ "pretty", 'p', .pretty, .switch_, "" },
    .{ "quiet", 'q', .quiet, .switch_, "" },
    .{ "replace", 'r', .replace, .value, "" },
    .{ "sort", 0, .sort, .value, "" },
    .{ "sortr", 0, .sortr, .value, "" },
    .{ "sort-files", 0, .sort_files, .switch_, "no-sort-files" },
    .{ "trim", 0, .trim, .switch_, "no-trim" },
    .{ "vimgrep", 0, .vimgrep, .switch_, "" },
    .{ "with-filename", 'H', .with_name, .switch_, "" },
    .{ "no-filename", 'I', .no_name, .switch_, "" },
    .{ "count", 'c', .count, .switch_, "" },
    .{ "count-matches", 0, .count_matches, .switch_, "" },
    .{ "files-with-matches", 'l', .with, .switch_, "" },
    .{ "files-without-match", 0, .without, .switch_, "" },
    .{ "json", 0, .json, .switch_, "no-json" },
    .{ "no-ignore-messages", 0, .ignore_messages, .negative, "ignore-messages" },
    .{ "no-messages", 0, .messages, .negative, "messages" },
    .{ "stats", 0, .stats, .switch_, "no-stats" },
    .{ "files", 0, .files, .switch_, "" },
    .{ "no-config", 0, .config, .switch_, "" },
    .{ "type-list", 0, .type_list, .switch_, "" },
    .{ "version", 'V', .version, .switch_, "" },
    .{ "help", 'h', .help, .switch_, "" },
    .{ "pcre2-version", 0, .pcre2_version, .switch_, "" },
    .{ "generate", 0, .generate, .value, "" },
    .{ "threads", 'j', .threads, .value, "" },
    // nothing to choose here: one engine, no memory maps
    .{ "dfa-size-limit", 0, .accept_value, .value, "" },
    .{ "regex-size-limit", 0, .accept_value, .value, "" },
    .{ "hostname-bin", 0, .accept_value, .value, "" },
    .{ "hyperlink-format", 0, .accept_value, .value, "" },
    .{ "mmap", 0, .accept, .switch_, "no-mmap" },
    .{ "auto-hybrid-regex", 0, .hybrid, .switch_, "no-auto-hybrid-regex" },
    .{ "debug", 0, .accept, .switch_, "" },
    .{ "trace", 0, .accept, .switch_, "" },
};

fn die(comptime fmt: []const u8, args: anytype) error{Exit} {
    u.errf("rg: " ++ fmt ++ "\n", args);
    return error.Exit;
}

const Cli = struct {
    patterns: u.Vec([]const u8),
    explicit: bool = false, // -e or -f was given
    words: u.Vec([]const u8), // everything that is no option
    globs: u.Vec(struct { text: []const u8, icase: bool }),
    pre_glob: u.Vec([]const u8),
    type_edits: u.Vec(struct { kind: F, value: []const u8 }),
    ignore_files: u.Vec([]const u8),
    unrestricted: usize = 0,
    special: ?F = null, // --version, --help...

    fn number(name: []const u8, value: []const u8) !usize {
        return std.fmt.parseInt(usize, value, 10) catch die("error parsing flag {s}: value is not a valid number: '{s}'", .{ name, value });
    }
    fn unescape(value: []const u8) []const u8 {
        var res = u.Vec(u8).init(u.alloc);
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            if (value[i] == '\\' and i + 1 < value.len) {
                i += 1;
                switch (value[i]) {
                    't' => res.push('\t'),
                    'n' => res.push('\n'),
                    'r' => res.push('\r'),
                    '0' => res.push(0),
                    '\\' => res.push('\\'),
                    'x' => if (i + 2 < value.len) {
                        res.push(std.fmt.parseInt(u8, value[i + 1 .. i + 3], 16) catch 'x');
                        i += 2;
                    },
                    else => res.pushSlice(value[i - 1 .. i + 1]),
                }
            } else res.push(value[i]);
        }
        return res.items;
    }
    fn size(value: []const u8) !u64 {
        const shift: u6 = if (value.len == 0) 0 else switch (value[value.len - 1]) {
            'K' => 10,
            'M' => 20,
            'G' => 30,
            else => 0,
        };
        const digits = value[0 .. value.len - @intFromBool(shift > 0)];
        const n = std.fmt.parseInt(u64, digits, 10) catch
            return die("error parsing flag --max-filesize: invalid format for size '{s}', which should be digits followed by an optional 'K', 'M' or 'G'", .{value});
        return n *| (@as(u64, 1) << shift);
    }
    fn mode(m: Mode, on: bool) void {
        o.mode = if (on) m else .search;
    }
    fn apply(self: *Cli, f: F, on: bool, name: []const u8, v: []const u8) !void {
        switch (f) {
            .regexp => {
                self.patterns.push(v);
                self.explicit = true;
            },
            .file => {
                const data = (if (same(v, "-")) input.readFd(0) else input.read(v, false)) orelse return error.Exit;
                self.explicit = true;
                const body = if (std.mem.endsWith(u8, data, "\n")) data[0 .. data.len - 1] else data;
                if (data.len == 0) return;
                var it = std.mem.splitScalar(u8, body, '\n');
                while (it.next()) |line| self.patterns.push(if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line);
            },
            .pre => {
                o.pre = if (on) v else "";
                if (o.pre.len > 0) o.zip = false;
            },
            .pre_glob => self.pre_glob.push(v),
            .search_zip => {
                o.zip = on;
                if (on) o.pre = "";
            },
            .case_sensitive => {
                o.regex.insensitive = false;
                o.regex.smart = false;
            },
            .ignore_case => {
                o.regex.insensitive = true;
                o.regex.smart = false;
            },
            .smart => {
                o.regex.insensitive = false;
                o.regex.smart = true;
            },
            .crlf => {
                o.regex.crlf = on;
                if (on) o.regex.term = '\n';
            },
            .null_data => {
                o.regex.crlf = false;
                o.regex.term = 0;
            },
            .encoding => {
                o.encoding = .auto;
                if (!on) return;
                const known = [_]struct { []const u8, Encoding }{
                    .{ "auto", .auto },      .{ "none", .none },        .{ "utf-8", .auto },       .{ "utf8", .auto },
                    .{ "utf-16", .utf16le }, .{ "utf-16le", .utf16le }, .{ "utf-16be", .utf16be },
                };
                for (known) |k| if (std.ascii.eqlIgnoreCase(k[0], v)) {
                    o.encoding = k[1];
                    return;
                };
                o.legacy = charset.parse(v) orelse return die("error parsing flag {s}: unknown encoding: {s}", .{ name, v });
                o.encoding = .legacy;
            },
            .engine => {
                o.hybrid = same(v, "auto");
                o.regex.pcre = same(v, "pcre2");
                if (!o.hybrid and !o.regex.pcre and !same(v, "default")) return die("error parsing flag --engine: unrecognized regex engine '{s}'", .{v});
            },
            .pcre2 => {
                o.regex.pcre = on;
                o.hybrid = false;
            },
            .hybrid => {
                o.hybrid = on;
                o.regex.pcre = false;
            },
            .fixed => o.regex.fixed = on,
            .invert => o.invert = on,
            .whole => {
                o.regex.whole = true;
                o.regex.word = false;
            },
            .word => {
                o.regex.word = true;
                o.regex.whole = false;
            },
            .max_count => o.max = try number(name, v),
            .multiline => {
                o.regex.multiline = on;
                if (on) o.stop_on_nonmatch = false;
            },
            .stop => {
                o.stop_on_nonmatch = true;
                o.regex.multiline = false;
            },
            .dotall => o.regex.dotall = on,
            .unicode => o.regex.unicode = on,
            .text => o.text = on,
            .binary => o.binary = on,
            .follow => walker.follow = on,
            .glob, .iglob => self.globs.push(.{ .text = v, .icase = f == .iglob }),
            .glob_icase => o.glob_icase = on,
            .hidden => walker.hidden = on,
            .ignore_file => self.ignore_files.push(v),
            .ignore_icase => walker.icase = on,
            .max_depth => walker.max_depth = try number(name, v),
            .max_size => walker.max_size = try size(v),
            .ignore => ignoring(on),
            .ignore_dot => walker.use_dot = on,
            .ignore_exclude => walker.use_exclude = on,
            .ignore_files => o.ignore_files = on,
            .ignore_global => o.use_global = on,
            .ignore_parent => walker.use_parent = on,
            .ignore_vcs => {
                walker.use_vcs = on;
                walker.use_exclude = on;
                o.use_global = on;
            },
            .require_git => walker.require_git = on,
            .one_fs => walker.one_fs = on,
            .type, .type_not, .type_add, .type_clear => self.type_edits.push(.{ .kind = f, .value = v }),
            .unrestricted => {
                self.unrestricted += 1;
                switch (self.unrestricted) {
                    1 => ignoring(false),
                    2 => walker.hidden = true,
                    3 => o.binary = true,
                    else => return die("error parsing flag -u: flag can only be repeated up to 3 times", .{}),
                }
            },
            .after => {
                o.after = try number(name, v);
                o.passthru = false;
            },
            .before => {
                o.before = try number(name, v);
                o.passthru = false;
            },
            .context => {
                o.context = try number(name, v);
                o.passthru = false;
            },
            .passthru => {
                o.passthru = true;
                o.after = null;
                o.before = null;
                o.context = 0;
            },
            .block => o.line_buffered = if (on) false else null,
            .line_buffered => o.line_buffered = if (on) true else null,
            .offset => o.offset = on,
            .color => o.color = if (same(v, "never")) .never else if (same(v, "auto")) .auto else if (same(v, "always") or same(v, "ansi")) .always else return die("error parsing flag --color: choice '{s}' is unrecognized", .{v}),
            .colors => try colorSpec(v),
            .column => o.column = on,
            .separator => o.separator = unescape(v),
            .no_separator => o.separator = null,
            .context_sep => o.context_sep = unescape(v),
            .match_sep => o.match_sep = unescape(v),
            .heading => o.heading = on,
            .include_zero => o.include_zero = on,
            .number => o.number = true,
            .no_number => o.number = false,
            .max_columns => o.max_columns = try number(name, v),
            .threads => o.threads = try number(name, v),
            .preview => o.preview = on,
            .null_name => o.null_name = true,
            .only => o.only = true,
            .path_sep => {
                const s = unescape(v);
                if (s.len > 1) return die("error parsing flag --path-separator: must be one byte", .{});
                o.path_sep = if (s.len == 1) s[0] else null;
            },
            .pretty => {
                o.color = .always;
                o.heading = true;
                o.number = true;
            },
            .quiet => o.quiet = true,
            .replace => o.replace = v,
            .sort, .sortr => {
                o.reverse = f == .sortr;
                o.sort = if (same(v, "none")) .path else std.meta.stringToEnum(Sort, v) orelse return die("error parsing flag {s}: choice '{s}' is unrecognized", .{ name, v });
                if (same(v, "none")) o.reverse = false;
            },
            .sort_files => {
                o.sort = .path;
                o.reverse = false;
            },
            .trim => o.trim = on,
            .vimgrep => o.vimgrep = true,
            .with_name => o.names = true,
            .no_name => o.names = false,
            .count => mode(.count, true),
            .count_matches => mode(.count_matches, true),
            .with => mode(.with, true),
            .without => mode(.without, true),
            .files => mode(.files, true),
            .type_list => mode(.types, true),
            .json => mode(.json, on),
            .ignore_messages => ig.rule_messages = on,
            .messages => ig.messages = on,
            .stats => o.stats = on,
            .config => o.no_config = true,
            .version, .help, .pcre2_version, .generate => if (self.special == null) {
                self.special = f;
            },
            .accept, .accept_value => {},
        }
    }
    fn ignoring(on: bool) void {
        walker.use_dot = on;
        walker.use_exclude = on;
        walker.use_parent = on;
        walker.use_vcs = on;
        o.use_global = on;
    }
    fn parse(self: *Cli, args: []const []const u8) !void {
        var i: usize = 0;
        next: while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (same(arg, "--")) {
                self.words.pushSlice(args[i + 1 ..]);
                return;
            }
            if (arg.len < 2 or arg[0] != '-') {
                self.words.push(arg);
                continue;
            }
            if (arg[1] == '-') {
                const eq = std.mem.indexOfScalar(u8, arg, '=');
                const name = arg[0 .. eq orelse arg.len];
                var value: ?[]const u8 = if (eq) |at| arg[at + 1 ..] else null;
                for (&flags) |*f| {
                    const on = same(f[0], name[2..]);
                    if (!on and (f[4].len == 0 or !same(f[4], name[2..]))) continue;
                    if (on and f[3] == .value) {
                        if (value == null) {
                            i += 1;
                            if (i >= args.len) return die("missing value for flag {s}", .{name});
                            value = args[i];
                        }
                    } else if (value != null) return die("unexpected argument for option '{s}'", .{name});
                    try self.apply(f[2], on != (f[3] == .negative), name, value orelse "");
                    continue :next;
                }
                return die("unrecognized flag {s}", .{name});
            }
            var k: usize = 1;
            while (k < arg.len) : (k += 1) {
                const f = for (&flags) |*f| {
                    if (f[1] == arg[k]) break f;
                } else return die("unrecognized flag -{s}", .{arg[k .. k + (std.unicode.utf8ByteSequenceLength(arg[k]) catch 1)]});
                const name = [_]u8{ '-', arg[k] };
                if (f[3] != .value) {
                    try self.apply(f[2], true, &name, "");
                    continue;
                }
                var value = arg[k + 1 ..];
                if (value.len == 0) {
                    i += 1;
                    if (i >= args.len) return die("missing value for flag {s}", .{&name});
                    value = args[i];
                } else if (value[0] == '=') value = value[1..];
                try self.apply(f[2], true, &name, value);
                break;
            }
        }
    }
};

fn colorSpec(spec: []const u8) !void {
    const bad = "error parsing flag --colors: invalid color spec '{s}'. Valid format is '(path|line|column|match):(fg|bg|style):(value)'.";
    var it = std.mem.splitScalar(u8, spec, ':');
    const part = std.meta.stringToEnum(Part, it.first()) orelse return die(bad, .{spec});
    const style = &o.styles[@intFromEnum(part)];
    const what = it.next() orelse return die(bad, .{spec});
    if (same(what, "none")) {
        style.* = .{};
        return;
    }
    const value = it.next() orelse return die(bad, .{spec});
    if (it.next() != null) return die(bad, .{spec});
    if (same(what, "style")) {
        const off = starts(u8, value, "no");
        const name = if (off) value[2..] else value;
        if (same(name, "bold")) style.bold = !off else if (same(name, "intense")) style.intense = !off else if (same(name, "underline")) style.underline = !off else if (same(name, "italic")) style.italic = !off else return die(bad, .{spec});
        return;
    }
    const back = same(what, "bg");
    if (!back and !same(what, "fg")) return die(bad, .{spec});
    const code = try colorCode(value, back);
    if (back) style.bg = code else style.fg = code;
}
fn colorCode(value: []const u8, back: bool) ![]const u8 {
    if (same(value, "none")) return "";
    const base: u8 = if (back) 40 else 30;
    for ([_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }, 0..) |name, k| {
        if (same(name, value)) return u.allocPrint(u.alloc, "{d}", .{base + k}) catch @panic("oom");
    }
    var n: [3]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |text| : (count += 1) {
        const hex = starts(u8, text, "0x");
        if (count == 3) break;
        n[count] = std.fmt.parseInt(u8, if (hex) text[2..] else text, if (hex) 16 else 10) catch return die("error parsing flag --colors: unrecognized color '{s}'", .{value});
    }
    return (switch (count) {
        1 => u.allocPrint(u.alloc, "{d};5;{d}", .{ base + 8, n[0] }),
        3 => u.allocPrint(u.alloc, "{d};2;{d};{d};{d}", .{ base + 8, n[0], n[1], n[2] }),
        else => return die("error parsing flag --colors: unrecognized color '{s}'", .{value}),
    }) catch @panic("oom");
}
fn finishStyle(s: *Style, always: bool) void {
    var b = u.Vec(u8).init(u.alloc);
    if (s.bold) b.pushSlice("\x1b[1m");
    if (s.italic) b.pushSlice("\x1b[3m");
    if (s.underline) b.pushSlice("\x1b[4m");
    for ([_][]const u8{ s.fg, s.bg }, 0..) |code, back| if (code.len > 0) {
        if (s.intense and code.len == 2) {
            // the bright variants of the eight basic colors
            b.pushSlice(if (back == 1) "\x1b[48;5;" else "\x1b[38;5;");
            u.putUint(&b, code[1] - '0' + 8, 10, 0, ' ');
        } else {
            b.pushSlice("\x1b[");
            b.pushSlice(code);
        }
        b.push('m');
    };
    if (b.items.len > 0 or always) s.start = std.mem.concat(u.alloc, u8, &.{ "\x1b[0m", b.items }) catch @panic("oom");
}

// ------------------------------------------------------------------ output
fn put(text: []const u8) void {
    totals.printed += text.len;
    u.out(text);
}
fn putNumber(n: u64) void {
    var b: [24]u8 = undefined;
    put(u.bufPrint(&b, "{d}", .{n}) catch unreachable);
}
fn begin(part: Part) bool {
    const s = o.styles[@intFromEnum(part)].start;
    if (!o.colored or s.len == 0) return false;
    u.out(s); // not among the "bytes printed"
    return true;
}
fn finish(active: bool) void {
    if (active) u.out("\x1b[0m");
}
fn putName(name: []const u8) void {
    const active = begin(.path);
    if (o.path_sep) |sep| {
        for (name) |c| put(&.{if (c == '/') sep else c});
    } else put(name);
    finish(active);
}
fn nameLine(name: []const u8) void {
    putName(name);
    put(if (o.null_name) "\x00" else lineEnd());
}
fn lineEnd() []const u8 {
    return if (o.regex.crlf) "\r\n" else "\n";
}

const Json = struct {
    fn string(text: []const u8) void {
        put("\"");
        var from: usize = 0;
        for (text, 0..) |c, i| {
            if (c >= 0x20 and c != '"' and c != '\\') continue;
            put(text[from..i]);
            from = i + 1;
            switch (c) {
                '"' => put("\\\""),
                '\\' => put("\\\\"),
                '\n' => put("\\n"),
                '\r' => put("\\r"),
                '\t' => put("\\t"),
                8 => put("\\b"),
                12 => put("\\f"),
                else => {
                    var b: [8]u8 = undefined;
                    put(u.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable);
                },
            }
        }
        put(text[from..]);
        put("\"");
    }
    fn data(text: []const u8) void {
        if (std.unicode.utf8ValidateSlice(text)) {
            put("{\"text\":");
            string(text);
        } else {
            const enc = std.base64.standard.Encoder;
            const b = u.alloc.alloc(u8, enc.calcSize(text.len)) catch @panic("oom");
            defer u.alloc.free(b);
            put("{\"bytes\":\"");
            put(enc.encode(b, text));
            put("\"");
        }
        put("}");
    }
    fn field(name: []const u8, value: u64) void {
        put(name);
        putNumber(value);
    }
    fn elapsed(nanos: i64, sorted: bool) void {
        var b: [160]u8 = undefined;
        const n: u64 = @intCast(@max(nanos, 0));
        const secs = n / std.time.ns_per_s;
        const rest = n % std.time.ns_per_s;
        const micros = rest / 1000;
        put((if (sorted)
            u.bufPrint(&b, "{{\"human\":\"{d}.{d:0>6}s\",\"nanos\":{d},\"secs\":{d}}}", .{ secs, micros, rest, secs })
        else
            u.bufPrint(&b, "{{\"secs\":{d},\"nanos\":{d},\"human\":\"{d}.{d:0>6}s\"}}", .{ secs, rest, secs, micros })) catch unreachable);
    }
};

// ------------------------------------------------------------------ search in one file
const window = 64 * 1024;

const Search = struct {
    name: []const u8,
    explicit: bool,
    fd: i32,
    buf: u.Vec(u8),
    base: u64 = 0, // offset in the file of buf[0]
    number: usize = 1, // of the line at `counted`
    counted: usize = 0,
    done: usize = 0, // everything before is printed or will not be
    printed_to: ?usize = null, // end of the last line printed
    after_left: usize = 0,
    lines: usize = 0,
    matches: usize = 0,
    nul: ?u64 = null, // offset of the first NUL byte
    cut: bool = false, // stopped there
    shown: bool = false, // the name of the file is printed
    printed_before: u64,
    spans: u.Vec(re.Match),
    before: usize,
    after: usize,
    stopped: bool = false,

    fn term() u8 {
        return o.regex.term;
    }
    fn nextLine(self: *const Search, at: usize, limit: usize) usize {
        return if (std.mem.indexOfScalarPos(u8, self.buf.items[0..limit], at, term())) |nl| nl + 1 else limit;
    }
    fn lineStart(self: *const Search, at: usize, from: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, self.buf.items[from..at], term())) |nl| from + nl + 1 else from;
    }
    /// The start of the `n` lines before `at`.
    fn linesBefore(self: *const Search, at: usize, n: usize) usize {
        var p = at;
        var left = n;
        while (left > 0 and p > self.done) : (left -= 1) p = self.lineStart(p - 1, self.done);
        return p;
    }
    fn lineNumber(self: *Search, at: usize) usize {
        self.number += mem.count(self.buf.items[self.counted..at], term());
        self.counted = at;
        return self.number;
    }

    // ---- printing
    fn printsLines() bool {
        return (o.mode == .search or o.mode == .json) and !o.quiet;
    }
    fn introduce(self: *Search) void {
        if (self.shown) return;
        self.shown = true;
        if (o.mode == .json) {
            put("{\"type\":\"begin\",\"data\":{\"path\":");
            Json.data(self.name);
            put("}}\n");
            return;
        }
        if (parallel.worker) parallel.introduced = true else between();
        if (o.heading.? and o.names.?) nameLine(self.name);
    }
    /// What separates the output of two files.
    fn between() void {
        if (totals.files_matched == 0) return;
        if (o.heading.? and o.names.?) put("\n") else if ((o.before orelse o.context) + (o.after orelse o.context) > 0 and !o.passthru) separator();
    }
    fn separator() void {
        if (o.separator) |s| {
            put(s);
            put(lineEnd());
        }
    }
    /// A line is about to be printed: is there a gap before it?
    fn gap(self: *Search, at: usize) void {
        const contiguous = self.printed_to == null or self.printed_to.? == at;
        self.introduce();
        if (!contiguous and (self.before > 0 or self.after > 0) and o.mode != .json) separator();
    }
    fn prefix(self: *Search, number: usize, column: ?usize, offset: u64, is_match: bool) void {
        const sep = if (is_match) o.match_sep else o.context_sep;
        if (o.names.? and !o.heading.?) {
            putName(self.name);
            put(if (o.null_name) "\x00" else sep);
        }
        if (o.number.?) {
            const active = begin(.line);
            putNumber(number);
            finish(active);
            put(sep);
        }
        if (column) |c| if (o.column.?) {
            const active = begin(.column);
            putNumber(c);
            finish(active);
            put(sep);
        };
        if (o.offset) {
            const active = begin(.column);
            putNumber(offset);
            finish(active);
            put(sep);
        }
    }
    /// The text of a line with its matches marked; `spans` are relative to `origin`.
    /// `total` is the number of matches to mention.
    fn body(text: []const u8, line_at: usize, spans: []const re.Match, total: usize, is_match: bool) void {
        var line = text;
        var at = line_at;
        var tail: []const u8 = "";
        if (std.mem.endsWith(u8, line, &.{term()})) {
            tail = line[line.len - 1 ..];
            line = line[0 .. line.len - 1];
            if (o.regex.crlf and std.mem.endsWith(u8, line, "\r")) {
                tail = text[line.len - 1 ..];
                line = line[0 .. line.len - 1];
            }
        } else tail = &.{term()};
        if (o.regex.crlf and (spans.len > 0 and (o.colored or o.only or o.replace != null) or tail.ptr != text.ptr + text.len - tail.len)) tail = "\r\n";
        if (o.trim) {
            const cut = std.mem.trimStart(u8, line, " \t\n\x0b\x0c\r");
            at += line.len - cut.len;
            line = cut;
        }
        // ripgrep counts the line end too, but not after a replacement
        const length = if (o.replace != null and spans.len > 0) line.len else text.len - (at - line_at);
        if (o.max_columns > 0 and length > o.max_columns) {
            if (!o.preview) {
                if (o.regex.crlf) tail = "\r\n";
                if (total == 0 or o.only) put(if (is_match) "[Omitted long matching line]" else "[Omitted long context line]") else {
                    put("[Omitted long line with ");
                    putNumber(total);
                    put(" matches]");
                }
                put(tail);
                return;
            }
            // whole characters only
            var end: usize = 0;
            var chars: usize = 0;
            while (end < line.len and chars < o.max_columns) : (chars += 1) end += re.charLen(line, end);
            marked(line[0..end], at, spans);
            if (spans.len == 0) put(" [... omitted end of long line]") else {
                var left: usize = 0;
                for (spans) |s| left += @intFromBool(s.start >= at + end and s.start < at + line.len);
                put(" [... ");
                putNumber(left);
                put(if (left == 1) " more match]" else " more matches]");
            }
            put(tail);
            return;
        }
        marked(line, at, spans);
        put(tail);
    }
    fn marked(line: []const u8, at: usize, spans: []const re.Match) void {
        var p: usize = 0;
        if (o.colored) for (spans, 0..) |s, k| {
            const from = @max(p, @min(s.start -| at, line.len));
            var to = @min(s.end -| at, line.len);
            for (spans[k + 1 ..]) |n| { // matches without a gap are shown as one
                if (n.start -| at != to) break;
                to = @min(n.end -| at, line.len);
            }
            if (to <= from) continue;
            put(line[p..from]);
            const active = begin(.match);
            put(line[from..to]);
            finish(active);
            p = to;
        };
        put(line[p..]);
    }
    fn contextLine(self: *Search, at: usize, end: usize) void {
        // among the context of -v are the lines that match
        const kept = self.spans;
        self.spans = u.Vec(re.Match).init(u.alloc);
        defer {
            self.spans.deinit();
            self.spans = kept;
        }
        if (o.invert and o.need_spans) self.collect(at, end);
        self.show(at, end, false);
    }
    const Changed = struct {
        text: u.Vec(u8),
        spans: u.Vec(re.Match),
        fn init() Changed {
            return .{ .text = .init(u.alloc), .spans = .init(u.alloc) };
        }
        fn deinit(self: *Changed) void {
            self.text.deinit();
            self.spans.deinit();
        }
    };
    /// The lines at..end with every match in self.spans replaced.
    fn replaceAll(self: *Search, res: *Changed, at: usize, end: usize) void {
        const text = self.buf.items[at..end];
        var p: usize = 0;
        for (self.spans.items) |s| {
            res.text.pushSlice(text[p..s.start]);
            const from = res.text.items.len;
            self.substitute(&res.text, o.replace.?, at, end, s);
            res.spans.push(.{ .start = from, .end = res.text.items.len });
            p = s.end;
        }
        res.text.pushSlice(text[p..]);
    }
    fn jsonLines(self: *Search, kind: []const u8, at: usize, end: usize) void {
        put("{\"type\":\"");
        put(kind);
        put("\",\"data\":{\"path\":");
        Json.data(self.name);
        put(",\"lines\":");
        Json.data(self.buf.items[at..end]);
        put(",\"line_number\":");
        if (o.number.?) putNumber(self.lineNumber(at)) else put("null");
        Json.field(",\"absolute_offset\":", self.base + at);
        put(",\"submatches\":[");
        for (self.spans.items, 0..) |s, k| {
            put(if (k > 0) ",{\"match\":" else "{\"match\":");
            Json.data(self.buf.items[at + s.start .. at + s.end]);
            Json.field(",\"start\":", s.start);
            Json.field(",\"end\":", s.end);
            put("}");
        }
        put("]}}\n");
    }
    /// What the regex sees of the lines at..end.
    fn subject(self: *const Search, at: usize, end: usize) []const u8 {
        if (o.regex.multiline) return self.buf.items[at..end];
        var text = self.buf.items[at..end];
        if (std.mem.endsWith(u8, text, &.{term()})) text = text[0 .. text.len - 1];
        if (o.regex.crlf and std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
        return text;
    }
    var slots: []usize = &.{};
    /// Append the replacement for one match: $1, $name, ${name}, $$.
    fn substitute(self: *Search, res: *u.Vec(u8), with: []const u8, at: usize, end: usize, m: re.Match) void {
        if (std.mem.indexOfScalar(u8, with, '$') == null) return res.pushSlice(with);
        const text = self.subject(at, end);
        if (slots.len == 0) slots = u.alloc.alloc(usize, 2 * rx.names.len) catch @panic("oom");
        rx.captures(text, m, slots);
        var i: usize = 0;
        while (i < with.len) {
            const c = with[i];
            i += 1;
            if (c != '$' or i == with.len) {
                res.push(c);
                continue;
            }
            if (with[i] == '$') {
                res.push('$');
                i += 1;
                continue;
            }
            var name: []const u8 = undefined;
            var next = i;
            if (with[i] == '{') {
                next = std.mem.indexOfScalarPos(u8, with, i, '}') orelse {
                    res.push('$');
                    continue;
                };
                name = with[i + 1 .. next];
                next += 1;
            } else {
                while (next < with.len and (std.ascii.isAlphanumeric(with[next]) or with[next] == '_')) next += 1;
                name = with[i..next];
            }
            if (name.len == 0) {
                res.push('$');
                continue;
            }
            i = next;
            const group = std.fmt.parseInt(usize, name, 10) catch for (rx.names, 0..) |have, k| {
                if (have) |h| if (same(h, name)) break k;
            } else continue;
            if (group < rx.names.len and slots[2 * group] != re.unset and slots[2 * group + 1] != re.unset)
                res.pushSlice(text[slots[2 * group]..slots[2 * group + 1]]);
        }
    }
    /// Print the lines at..end, which hold the matches in self.spans.
    fn show(self: *Search, at: usize, end: usize, is_match: bool) void {
        self.gap(at);
        self.printed_to = end;
        if (o.mode == .json) return self.jsonLines(if (is_match) "match" else "context", at, end);
        const number = if (o.number.?) self.lineNumber(at) else 0;
        const offset = self.base + at;
        if (self.spans.items.len == 0) {
            // one line, or several that belong together
            var p = at;
            var n = number;
            while (p < end) : (n += 1) {
                const next = self.nextLine(p, end);
                self.prefix(n, null, self.base + p, is_match);
                body(self.buf.items[p..next], 0, &.{}, 0, is_match);
                p = next;
            }
            return;
        }
        var text: []const u8 = self.buf.items[at..end];
        var spans: []const re.Match = self.spans.items;
        var changed = Changed.init();
        defer changed.deinit();
        if (o.replace != null) {
            self.replaceAll(&changed, at, end);
            text = changed.text.items;
            spans = changed.spans.items;
        }
        if (o.only) {
            for (spans) |s| {
                const part = text[s.start..s.end];
                if (part.len == 0 and o.regex.multiline) continue;
                var n = number + mem.count(text[0..s.start], term());
                var p: usize = 0;
                while (true) : (n += 1) {
                    const next = if (std.mem.indexOfScalarPos(u8, part, p, term())) |nl| nl + 1 else part.len;
                    self.prefix(n, s.start + 1, offset + s.start, is_match);
                    body(part[p..next], s.start + p, &.{s}, 1, is_match);
                    p = next;
                    if (p >= part.len) break;
                }
            }
            return;
        }
        if (o.vimgrep) {
            for (spans) |s| {
                const from = columnBase(text, s.start);
                const to = if (std.mem.indexOfScalarPos(u8, text, s.start, term())) |nl| nl + 1 else text.len;
                self.prefix(number + mem.count(text[0..from], term()), s.start - from + 1, offset + s.start, is_match);
                body(text[from..to], from, &.{s}, spans.len, is_match);
            }
            return;
        }
        var p: usize = 0;
        var n = number;
        const column = spans[0].start + 1;
        while (true) : (n += 1) {
            const next = if (std.mem.indexOfScalarPos(u8, text, p, term())) |nl| nl + 1 else text.len;
            self.prefix(n, column, offset + p, is_match);
            body(text[p..next], p, spans, spans.len, is_match);
            p = next;
            if (p >= text.len) break;
        }
    }
    /// Start of the line that contains `at`.
    fn columnBase(text: []const u8, at: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, text[0..at], term())) |nl| nl + 1 else 0;
    }

    // ---- searching
    /// Print what surrounds the last match and the next one, which is at `to` (null: none so far).
    fn context(self: *Search, to: usize, match_follows: bool) void {
        if (!printsLines()) {
            self.done = to;
            return;
        }
        while (self.done < to and (self.after_left > 0 or o.passthru)) {
            const next = self.nextLine(self.done, to);
            self.contextLine(self.done, next);
            self.done = next;
            self.after_left -|= 1;
        }
        if (!match_follows) return;
        var p = self.linesBefore(to, self.before);
        while (p < to) {
            const next = self.nextLine(p, to);
            self.contextLine(p, next);
            p = next;
        }
        self.done = to;
    }
    fn hit(self: *Search, at: usize, end: usize) void {
        // in a binary file: say so, and that is all
        if (self.nul != null and self.explicitBinary() and o.mode == .search and !o.quiet) {
            self.lines += 1;
            self.stopped = true;
            return;
        }
        const over = self.lines >= o.max; // only here because of -A
        self.context(at, !over);
        if (over and self.after_left == 0) {
            self.stopped = true;
            return;
        }
        self.lines += if (o.regex.multiline and !o.invert and (o.stats or o.mode == .json))
            mem.count(self.buf.items[at..end], term()) + @intFromBool(end > at and self.buf.items[end - 1] != term())
        else
            1;
        if (o.invert) self.spans.items.len = 0;
        if (o.need_spans and !o.invert) {
            if (!o.regex.multiline) self.collect(at, end); // multiline() has them already
            self.matches += self.spans.items.len;
        }
        if (o.quiet and !o.stats or o.mode == .with or o.mode == .without) {
            if (!o.stats) self.stopped = true;
            return;
        }
        if (printsLines()) self.show(at, end, true);
        self.done = end;
        if (over) self.after_left -= 1 else self.after_left = self.after;
        if (self.lines >= o.max and self.after_left == 0) self.stopped = true;
    }
    fn collect(self: *Search, at: usize, end: usize) void {
        self.spans.items.len = 0;
        var it = re.Iterator{ .re = rx, .text = self.subject(at, end) };
        while (it.next()) |m| if (m.start < end - at) self.spans.push(m);
    }
    fn binary(self: *Search, from: usize) void {
        const data = self.buf.items[from..];
        const at = std.mem.indexOfScalar(u8, data, 0) orelse return;
        if (self.nul == null) self.nul = self.base + from + at;
        if (self.explicitBinary()) {
            std.mem.replaceScalar(u8, data, 0, '\n');
        } else {
            self.buf.items.len = from + at;
            self.cut = true;
        }
    }
    fn explicitBinary(self: *const Search) bool {
        return self.explicit or o.binary;
    }
    fn read(self: *Search, amount: usize) bool {
        const from = self.buf.items.len;
        self.buf.reserve(amount);
        while (true) {
            const rc = linux.read(self.fd, self.buf.items.ptr + from, amount);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) {
                ig.reportErrno(self.name, u.errno(rc));
                return false;
            }
            self.buf.items = self.buf.items.ptr[0 .. from + rc];
            totals.searched += rc;
            return rc > 0;
        }
    }
    fn checkBinary() bool {
        return !o.text and term() != 0;
    }
    fn run(self: *Search) void {
        var more = self.read(window);
        if (self.transcode(more)) more = false;
        var from: usize = 0;
        if (checkBinary()) self.binary(0);
        if (self.cut) {
            self.buf.items.len = 0;
            return;
        }
        if (o.regex.multiline) {
            while (more and self.read(@max(window, self.buf.items.len))) {}
            if (checkBinary()) self.binary(0);
            if (!self.cut or !self.explicitBinary()) self.multiline();
            return;
        }
        while (true) {
            // complete lines, or all that is left
            const all = self.buf.items.len;
            const limit = if (!more and !self.cut) all else if (std.mem.lastIndexOfScalar(u8, self.buf.items[from..], term())) |nl| from + nl + 1 else from;
            if (limit > from) {
                self.lineRange(from, limit);
                if (o.flush) u.flush();
            }
            if (self.stopped or self.cut or !more) return;
            // keep the unfinished line, and lines that may be needed as context
            const keep = @max(self.done, if (self.before > 0) self.linesBefore(limit, self.before) else limit);
            if (o.number.? and printsLines()) _ = self.lineNumber(keep);
            self.counted = 0;
            const rest = all - keep;
            u.move(u8, self.buf.items[0..rest], self.buf.items[keep..]);
            self.buf.items.len = rest;
            self.base += keep;
            self.done = 0;
            if (self.printed_to) |p| self.printed_to = if (p >= keep) p - keep else std.math.maxInt(usize);
            from = limit - keep;
            more = self.read(@max(4 * window, rest));
            if (checkBinary()) self.binary(rest);
        }
    }
    fn findLine(self: *Search, from: usize, limit: usize) ?usize {
        const text = self.buf.items;
        const open = text[limit - 1] != term();
        if (!o.regex.crlf) return rx.anyLine(text, from, limit, open);
        // CR LF: the regex must not see the CR
        var p = from;
        while (p < limit) {
            const next = self.nextLine(p, limit);
            const line = self.subject(p, next);
            if (rx.anyLine(line, 0, line.len, true) != null) return p;
            p = next;
        }
        return null;
    }
    fn lineRange(self: *Search, from: usize, limit: usize) void {
        var p = from;
        while (p < limit and !self.stopped) {
            const found = self.findLine(p, limit);
            const at = if (found) |f| self.lineStart(f, p) else limit;
            const end = if (found == null) limit else self.nextLine(at, limit);
            if (o.invert) {
                while (p < at and !self.stopped) {
                    const next = self.nextLine(p, limit);
                    if (!self.overLimit(p)) self.hit(p, next);
                    p = next;
                }
                if (self.stopped) return;
            } else if (at > p and self.lines > 0 and o.stop_on_nonmatch or self.lines >= o.max and self.after_left > 0) {
                const stop = at > p and self.lines > 0 and o.stop_on_nonmatch;
                self.context(if (stop) self.nextLine(p, limit) else at, false);
                self.stopped = self.after_left == 0 or stop;
                if (self.stopped) return;
            }
            if (found != null) {
                if (o.invert) {
                    if (self.lines > 0 and o.stop_on_nonmatch) self.stopped = true;
                } else if (!self.overLimit(at)) self.hit(at, end);
            }
            p = end;
        }
        if (!self.stopped) self.context(limit, false);
    }
    fn overLimit(self: *Search, at: usize) bool {
        _ = at;
        if (self.lines < o.max or self.after_left > 0) return false;
        self.stopped = true;
        return true;
    }
    fn multiline(self: *Search) void {
        const text = self.buf.items;
        var it = re.Iterator{ .re = rx, .text = text };
        var pending = if (rx.anyLine(text, 0, text.len, true) == null) null else it.next();
        var p: usize = 0;
        while (p < text.len and !self.stopped) {
            const m = pending orelse {
                if (o.invert) self.invertedTo(p, text.len);
                break;
            };
            const at = self.lineStart(m.start, p);
            if (at >= text.len) {
                pending = null;
                continue;
            }
            var end = self.regionEnd(m, at);
            self.spans.items.len = 0;
            self.spans.push(.{ .start = m.start - at, .end = m.end - at });
            pending = it.next();
            while (pending) |n| : (pending = it.next()) {
                if (n.start >= end and self.lineStart(n.start, end) > end) break; // neighbors count as one
                if (n.start >= text.len) { // at the end of a line without a line end: not counted
                    if (text[text.len - 1] != term()) end = text.len;
                    pending = null;
                    break;
                }
                end = @max(end, self.regionEnd(n, at));
                self.spans.push(.{ .start = n.start - at, .end = n.end - at });
            }
            if (!o.need_spans) self.spans.items.len = 0;
            if (o.invert) self.invertedTo(p, at) else if (!self.overLimit(at)) self.hit(at, end);
            p = end;
        }
        if (!self.stopped) self.context(text.len, false);
    }
    fn regionEnd(self: *Search, m: re.Match, at: usize) usize {
        const text = self.buf.items;
        if (m.end > at and m.end > m.start and text[m.end - 1] == term()) return m.end;
        return self.nextLine(m.end, text.len);
    }
    fn invertedTo(self: *Search, from: usize, to: usize) void {
        var p = from;
        while (p < to and !self.stopped) {
            const next = self.nextLine(p, to);
            if (!self.overLimit(p)) self.hit(p, next);
            p = next;
        }
    }
    /// Other encodings are converted to UTF-8 first; true: the whole input is in the buffer now.
    fn transcode(self: *Search, more: bool) bool {
        const b = self.buf.items;
        var kind = o.encoding;
        if (kind == .none) return false;
        if (starts(u8, b, "\xef\xbb\xbf")) {
            u.move(u8, b[0 .. b.len - 3], b[3..]);
            self.buf.items.len -= 3;
            return false;
        }
        const bom = starts(u8, b, "\xff\xfe") or starts(u8, b, "\xfe\xff");
        if (bom) kind = if (b[0] == 0xff) .utf16le else .utf16be;
        if (kind == .auto) return false;
        while (more and self.read(@max(window, self.buf.items.len))) {}
        const raw = self.buf.items[if (bom) 2 else 0..];
        var res = u.Vec(u8).init(u.alloc);
        if (kind == .legacy) charset.toUtf8(o.legacy, raw, &res) else {
            const endian: std.builtin.Endian = if (kind == .utf16le) .little else .big;
            var i: usize = 0;
            while (i < raw.len) {
                var c: u21 = 0xfffd;
                if (i + 1 < raw.len) {
                    c = std.mem.readInt(u16, raw[i..][0..2], endian);
                    if (c >= 0xd800 and c < 0xe000) {
                        const low: u21 = if (i + 3 < raw.len) std.mem.readInt(u16, raw[i + 2 ..][0..2], endian) else 0;
                        if (c < 0xdc00 and low >= 0xdc00 and low < 0xe000) {
                            c = 0x10000 + ((c - 0xd800) << 10) + (low - 0xdc00);
                            i += 2;
                        } else c = 0xfffd;
                    }
                }
                i += 2;
                var out: [4]u8 = undefined;
                res.pushSlice(out[0 .. std.unicode.utf8Encode(c, &out) catch unreachable]);
            }
        }
        self.buf.deinit();
        self.buf = res;
        return true;
    }

    // ---- result
    fn conclude(self: *Search, nanos: i64) void {
        const has = self.lines > 0;
        const cut = self.cut and !self.explicitBinary();
        switch (o.mode) {
            .search => if (!o.quiet and has) if (self.nul) |at| {
                if (self.explicitBinary() or cut) {
                    if (o.names.?) {
                        putName(self.name);
                        put(": ");
                    }
                    if (cut) put("WARNING: stopped searching binary file after match (found \"\\0\" byte around offset ") else put("binary file matches (found \"\\0\" byte around offset ");
                    putNumber(at);
                    put(")\n");
                }
            },
            .count, .count_matches => {
                const n = if (o.mode == .count_matches) self.matches else self.lines;
                if (!o.quiet and !cut and (has or o.include_zero)) {
                    if (o.names.?) {
                        putName(self.name);
                        put(if (o.null_name) "\x00" else o.match_sep);
                    }
                    putNumber(n);
                    put(lineEnd());
                }
            },
            .with => if (has and !o.quiet) nameLine(self.name),
            .without => if (!has and !cut and !o.quiet) nameLine(self.name),
            .json => if (self.shown) {
                put("{\"type\":\"end\",\"data\":{\"path\":");
                const printed = totals.printed - self.printed_before - "{\"type\":\"end\",\"data\":{\"path\":".len;
                Json.data(self.name);
                put(",\"binary_offset\":");
                if (self.nul) |n| putNumber(n) else put("null");
                put(",\"stats\":{\"elapsed\":");
                Json.elapsed(nanos, false);
                put(if (has) ",\"searches\":1,\"searches_with_match\":1" else ",\"searches\":1,\"searches_with_match\":0");
                Json.field(",\"bytes_searched\":", if (self.stopped) self.base + self.done else totals.searched);
                Json.field(",\"bytes_printed\":", printed);
                Json.field(",\"matched_lines\":", self.lines);
                Json.field(",\"matches\":", self.matches);
                put("}}}\n");
                totals.printed = self.printed_before + printed;
            },
            .files, .types => {},
        }
    }
};

/// Start a program whose output is searched; `in` becomes its standard input.
fn pipeFrom(path: [:0]const u8, argv: []const [:0]const u8, in: i32) ?struct { fd: i32, pid: i32 } {
    var ends: [2]i32 = undefined;
    if (!u.ok(linux.pipe2(&ends, .{ .CLOEXEC = true }))) return null;
    u.flush();
    const list = u.argvp(argv);
    const env = u.envp(&.{});
    const pid = linux.fork();
    if (!u.ok(pid)) return null;
    if (pid == 0) {
        _ = linux.dup2(in, 0);
        _ = linux.dup2(ends[1], 1);
        _ = linux.execve(path.ptr, list, env);
        linux.exit_group(127);
    }
    _ = linux.close(ends[1]);
    return .{ .fd = ends[0], .pid = @intCast(pid) };
}
fn unpacker(name: []const u8) ?struct { []const u8, bool } {
    const known = [_]struct { []const u8, []const u8, bool }{
        .{ ".gz", "gzip", true },   .{ ".tgz", "gzip", true }, .{ ".bz2", "bzip2", true },  .{ ".tbz2", "bzip2", true },
        .{ ".xz", "xz", true },     .{ ".txz", "xz", true },   .{ ".lzma", "lzma", true },  .{ ".zst", "zstd", true },
        .{ ".zstd", "zstd", true }, .{ ".lz4", "lz4", false }, .{ ".br", "brotli", false },
    };
    for (known) |k| if (std.mem.endsWith(u8, name, k[0])) return .{ k[1], k[2] };
    return null;
}

/// false: enough, stop everything
fn searchFile(name: []const u8, explicit: bool) bool {
    const stdin = explicit and same(name, "-");
    const start = u.nowMonoNanos();
    var fd: i32 = 0;
    if (!stdin) {
        var z = u.PathZ{};
        defer z.deinit();
        const rc = u.open(z.set(name), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (!u.ok(rc)) {
            ig.reportErrno(name, u.errno(rc));
            return true;
        }
        fd = @intCast(rc);
    }
    defer if (fd != 0) {
        _ = linux.close(fd);
    };
    if (stdout_file) |out| if (!stdin) if (u.statFd(fd)) |st| {
        if (st.ino == out.ino and st.dev == out.dev) return true; // our own output
    };
    var child: i32 = 0;
    if (!stdin) {
        var made: @TypeOf(pipeFrom("", &.{}, 0)) = null;
        if (o.zip) {
            if (unpacker(name)) |tool| {
                const z = u.zstr(tool[0]);
                defer u.alloc.free(z);
                var pb: [u.PATH_MAX]u8 = undefined;
                if (tool[1]) made = pipeFrom("/proc/self/exe", &.{ z, "-dc" }, fd) else if (u.findInPath(z, &pb)) |path| {
                    made = pipeFrom(path, &.{ z, "-dc" }, fd);
                }
            }
        } else if (o.pre.len > 0 and (pre_globs.parts.items.len == 0 or pre_globs.verdict(u.joinPath("", name), false) == .allow)) {
            var pb: [u.PATH_MAX]u8 = undefined;
            const command = u.zstr(o.pre);
            defer u.alloc.free(command);
            const arg = u.zstr(name);
            defer u.alloc.free(arg);
            const path = u.findInPath(command, &pb) orelse {
                ig.report("{s}: preprocessor command could not start: '{s}'", .{ name, o.pre });
                return true;
            };
            made = pipeFrom(path, &.{ command, arg }, fd);
        }
        if (made) |m| {
            _ = linux.close(fd);
            fd = m.fd;
            child = m.pid;
        }
    }
    const searched_before = totals.searched;
    totals.searched = 0;
    const context_lines = o.mode == .search or o.mode == .json;
    var s = Search{
        .name = if (stdin) "<stdin>" else name,
        .explicit = explicit,
        .fd = fd,
        .buf = spare,
        .spans = u.Vec(re.Match).init(u.alloc),
        .printed_before = totals.printed,
        .before = if (context_lines) o.before orelse o.context else 0,
        .after = if (context_lines) o.after orelse o.context else 0,
    };
    s.buf.items.len = 0;
    defer {
        spare = s.buf;
        s.spans.deinit();
    }
    if (o.max > 0) s.run();
    if (child != 0) {
        _ = linux.close(fd);
        fd = 0;
        var status: u32 = 0;
        _ = linux.waitpid(child, &status, 0);
        if (status != 0 and status & 0x7f != @intFromEnum(linux.SIG.PIPE) and !s.stopped and o.pre.len > 0)
            ig.report("{s}: preprocessor command failed", .{name});
    }
    const nanos = u.nowMonoNanos() - start;
    s.conclude(nanos);
    if (s.stopped) totals.searched = s.base + s.done;
    if (o.mode != .search and o.mode != .json) totals.printed = 0;
    if (o.mode == .json and !s.shown) {
        totals.searched = searched_before;
        return true;
    }
    totals.searched += searched_before;
    totals.nanos += nanos;
    totals.files += 1;
    totals.lines += s.lines;
    totals.matches += if (o.need_spans and !o.invert) s.matches else 0;
    const found = (s.lines > 0) != (o.mode == .without) and !(o.mode == .without and s.cut);
    if (found) totals.files_matched += 1;
    if (o.flush) u.flush();
    return !(found and o.quiet and !o.stats);
}
var spare: u.Vec(u8) = undefined; // buffer for the next file

// ------------------------------------------------------------------ several processes
const Outcome = extern struct { totals: Totals, introduced: bool, failed: bool, gave_up: bool, more: bool };
const Pool = pools.Pool(Outcome);
const parallel = struct {
    var worker = false;
    var introduced = false;
    var limit: usize = 0;
    var began: i64 = 0;
    const worth = 1500 * std.time.ns_per_us; // of searching, before there are workers; -j wants them at once

    /// As searchFile, but the search may be done by a worker.
    fn visit(name: []const u8, explicit: bool) bool {
        const p = if (pool) |*x| x else {
            if (limit < 2 or o.threads == 0 and u.nowMonoNanos() - began < worth or explicit and same(name, "-")) return searchFile(name, explicit);
            pool = .{ .limit = limit, .work = work, .partly = partly, .take = take, .goes_on = goesOn, .hurry = o.quiet };
            if (!pool.?.start()) {
                pool = null;
                limit = 1;
                return searchFile(name, explicit);
            }
            ig.before_report = settle;
            return visit(name, explicit);
        };
        // standard input, and names the kernel will refuse, are for this process
        if (explicit and same(name, "-") or name.len >= 4096) return p.drain() and searchFile(name, explicit);
        return p.add(name, explicit);
    }
    fn settle() void {
        if (pool) |*p| _ = p.drain();
    }
    fn end() void {
        ig.before_report = null;
        if (pool) |*p| {
            _ = p.drain();
            p.end();
            if (p.broken) ig.report("a search process has failed", .{});
        }
        pool = null;
    }
    fn work(name: []const u8, explicit: bool, r: *Outcome) void {
        worker = true;
        ig.before_report = null;
        totals = .{};
        introduced = false;
        ig.failed = false;
        re.gave_up = false;
        r.more = searchFile(name, explicit);
        partly(r);
    }
    fn goesOn(r: *const Outcome) bool {
        return r.more;
    }
    fn partly(r: *Outcome) void {
        r.* = .{ .totals = totals, .introduced = introduced, .failed = ig.failed, .gave_up = re.gave_up, .more = r.more };
    }
    fn take(r: *const Outcome, data: []const u8, first: bool, last: bool) bool {
        if (first and r.introduced and o.mode != .json) Search.between();
        u.out(data);
        if (!last) return true;
        inline for (std.meta.fields(Totals)) |f| @field(totals, f.name) += @field(r.totals, f.name);
        if (o.mode != .search and o.mode != .json) totals.printed = 0;
        ig.failed = ig.failed or r.failed;
        re.gave_up = re.gave_up or r.gave_up;
        if (o.flush) u.flush();
        return r.more;
    }
};

fn listFile(name: []const u8, _: bool) bool {
    totals.files += 1;
    totals.files_matched += 1;
    if (o.quiet) return false;
    nameLine(name);
    return true;
}
fn enqueue(name: []const u8, explicit: bool) bool {
    var time: i128 = 0;
    if (o.sort != .path) if (u.stat(name, true)) |st| {
        time = switch (o.sort) {
            .modified => nanoTime(st.mtime, st.mtime_nsec),
            .accessed => nanoTime(st.atime, st.atime_nsec),
            else => nanoTime(st.btime, st.btime_nsec),
        };
    };
    queue.push(.{ .path = u.alloc.dupe(u8, name) catch @panic("oom"), .explicit = explicit, .time = time });
    return true;
}
fn nanoTime(secs: i64, nanos: u32) i128 {
    return @as(i128, secs) * std.time.ns_per_s + nanos;
}
fn earlier(_: void, a: Queued, b: Queued) bool {
    return a.time < b.time;
}

// ------------------------------------------------------------------ main
fn configArgs() ![]const []const u8 {
    var res = u.Vec([]const u8).init(u.alloc);
    const path = u.getEnv("RIPGREP_CONFIG_PATH") orelse return &.{};
    if (path.len == 0) return &.{};
    const data = input.read(path, false) orelse return &.{};
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] != '#') res.push(line);
    }
    return res.items;
}
fn stdinReadable() bool {
    const st = u.statFd(0) orelse return false;
    const kind = st.mode & linux.S.IFMT;
    return kind == linux.S.IFREG or kind == linux.S.IFIFO or kind == linux.S.IFSOCK;
}
fn regexProblem() error{Exit} {
    const p = re.problem;
    if (o.regex.pcre) return die("PCRE2: error compiling pattern at offset {d}: {s}", .{ p.at, p.text });
    if (p.pattern.len == 0) return die("{s}", .{p.text});
    if (starts(u8, p.text, "the ")) return die("{s}\n\nConsider enabling multiline mode with the --multiline flag (or -U for short).\nWhen multiline mode is enabled, new line characters can be matched.", .{p.text});
    var marks = u.Vec(u8).init(u.alloc);
    var i: usize = 0;
    while (i < p.at) : (i += re.charLen(p.pattern, i)) marks.push(' ');
    marks.pushN('^', @max(p.len, 1));
    return die("regex parse error:\n    {s}\n    {s}\nerror: {s}", .{ p.pattern, marks.items, p.text });
}
pub fn run(args: []const []const u8) u8 {
    return runInner(args) catch 2;
}
fn runInner(args: []const []const u8) !u8 {
    const start = u.nowMonoNanos();
    o = .{};
    totals = .{};
    ig.messages = true;
    ig.rule_messages = true;
    ig.failed = false;
    walker = .{ .overrides = .{ .parts = .init(u.alloc) }, .visit = searchFile, .path = .init(u.alloc), .abs = .init(u.alloc) };
    pre_globs = .{ .parts = .init(u.alloc) };
    queue = .init(u.alloc);
    spare = .init(u.alloc);
    var cli = Cli{
        .patterns = .init(u.alloc),
        .words = .init(u.alloc),
        .globs = .init(u.alloc),
        .pre_glob = .init(u.alloc),
        .type_edits = .init(u.alloc),
        .ignore_files = .init(u.alloc),
    };
    for (args) |arg| {
        if (same(arg, "--")) break;
        if (same(arg, "--no-config")) o.no_config = true;
    }
    if (!o.no_config) {
        try cli.parse(try configArgs());
        cli.words.items.len = 0;
    }
    try cli.parse(args);
    if (cli.special) |f| switch (f) {
        .help => {
            u.out(@embedFile("rg_help.txt"));
            return 0;
        },
        .version => {
            u.out("ripgrep 14.1.1 compatible (cmdbox)\n\nfeatures:+pcre2\n");
            return 0;
        },
        .pcre2_version => {
            u.out("PCRE2 10.43 compatible (cmdbox) is available (JIT is unavailable)\n");
            return 0;
        },
        else => return die("--generate is not supported", .{}),
    };

    if (cli.type_edits.items.len > 0 or o.mode == .types) {
        var types = ig.Types.load();
        for (cli.type_edits.items) |e| switch (e.kind) {
            .type_add => if (types.define(e.value)) |why| return die("{s}", .{why}),
            .type_clear => if (types.get(e.value, false)) |t| {
                t.globs.items.len = 0;
            },
            else => {},
        };
        if (o.mode == .types) {
            u.sort(ig.Type, types.list.items, {}, struct {
                fn less(_: void, a: ig.Type, b: ig.Type) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            for (types.list.items) |t| {
                if (t.globs.items.len == 0) continue;
                u.sort([]const u8, t.globs.items, {}, u.lessText);
                u.out(t.name);
                for (t.globs.items, 0..) |g, k| {
                    if (k > 0 and same(g, t.globs.items[k - 1])) continue;
                    u.out(if (k == 0) ": " else ", ");
                    u.out(g);
                }
                u.out("\n");
            }
            return 0;
        }
        for (cli.type_edits.items) |e| if (e.kind == .type or e.kind == .type_not) {
            if (!types.choose(e.value, e.kind == .type_not)) return die("unrecognized file type: {s}", .{e.value});
        };
        walker.types = types;
    }

    // the pattern
    var paths = cli.words.items;
    if (o.mode != .files) {
        if (!cli.explicit) {
            if (paths.len == 0) return die("ripgrep requires at least one pattern to execute a search", .{});
            cli.patterns.push(paths[0]);
            paths = paths[1..];
        }
        if (cli.patterns.items.len == 0) { // -f with an empty file
            cli.patterns.push("[a&&b]");
            o.regex.fixed = false;
        }
        rx = re.compile(cli.patterns.items, o.regex) orelse again: {
            if (!o.hybrid) return regexProblem();
            const first = re.problem;
            o.regex.pcre = true;
            break :again re.compile(cli.patterns.items, o.regex) orelse {
                re.problem = first;
                o.regex.pcre = false;
                return regexProblem();
            };
        };
        // no match can reach a second line: search line by line
        if (o.regex.multiline and !rx.canMatchTerm()) {
            o.regex.multiline = false;
            rx = re.compile(cli.patterns.items, o.regex) orelse return regexProblem();
        }
    }
    var cwd: [u.PATH_MAX]u8 = undefined;
    if (u.ok(linux.getcwd(&cwd, cwd.len))) walker.cwd = u.alloc.dupe(u8, std.mem.sliceTo(&cwd, 0)) catch @panic("oom");
    for (cli.globs.items) |g| if (walker.overrides.add(walker.cwd, g.text, g.icase or o.glob_icase)) |why|
        return die("error parsing glob '{s}': {s}", .{ g.text, why });
    for (cli.pre_glob.items) |g| if (pre_globs.add(walker.cwd, g, false)) |why| return die("error parsing glob '{s}': {s}", .{ g, why });
    if (o.ignore_files and cli.ignore_files.items.len > 0) {
        walker.extra = ig.Rules.init(u.alloc, walker.cwd, walker.icase);
        for (cli.ignore_files.items) |f| if (!walker.extra.?.addFile(f, f)) ig.reportErrno(f, .NOENT);
    }
    if (o.use_global and walker.use_vcs) walker.global = ig.globalRules(walker.cwd, walker.icase);

    // what to print
    const tty = u.isTty(1);
    const implicit = paths.len == 0;
    const use_stdin = implicit and o.mode != .files and stdinReadable();
    if (use_stdin) paths = @constCast(&[_][]const u8{"-"}) else if (implicit) paths = @constCast(&[_][]const u8{"./"});
    const one_file = paths.len == 1 and (same(paths[0], "-") or !u.isDir(paths[0]));
    if (o.mode == .count_matches and o.invert) o.mode = .count else if (o.mode == .count and (o.only or o.regex.multiline and !o.invert)) o.mode = .count_matches;
    if (o.vimgrep) {
        if (o.column == null) o.column = true;
        o.heading = false;
        if (o.names == null) o.names = true;
    }
    if (o.column == null) o.column = false;
    if (o.number == null) o.number = o.mode == .json or o.column.? or tty and !use_stdin;
    if (o.names == null) o.names = !one_file;
    if (o.heading == null) o.heading = tty;
    o.colored = switch (o.color) {
        .always => true,
        .never => false,
        .auto => tty and color.grepEnabled(.auto) and u.getEnv("NO_COLOR") == null,
    } and o.mode != .json;
    for (&o.styles, 0..) |*s, k| finishStyle(s, k != @intFromEnum(Part.match));
    o.need_spans = o.colored and (o.styles[@intFromEnum(Part.match)].start.len > 0) or o.only or o.column.? or o.vimgrep or o.replace != null or
        o.mode == .count_matches or o.mode == .json or o.stats;
    if (o.mode == .count or o.mode == .with or o.mode == .without) o.need_spans = o.stats;
    o.flush = o.line_buffered orelse tty;
    if (u.statFd(1)) |st| if (st.mode & linux.S.IFMT == linux.S.IFREG) {
        stdout_file = st;
    };

    // search
    const visit: *const fn ([]const u8, bool) bool = if (o.mode == .files) listFile else parallel.visit;
    parallel.began = u.nowMonoNanos();
    parallel.limit = if (o.threads > 0) @min(o.threads, Pool.max_workers) else @min(pools.processors(), 12);
    defer if (pool != null) parallel.end();
    const collect = o.sort != .path or o.reverse;
    walker.visit = if (collect) enqueue else visit;
    for (paths) |p| if (!(if (same(p, "-") and o.mode != .files) walker.visit(p, true) else walker.start(p, implicit))) break;
    if (collect) {
        if (o.sort != .path) u.sort(Queued, queue.items, {}, earlier);
        if (o.reverse) std.mem.reverse(Queued, queue.items);
        for (queue.items) |q| if (!visit(q.path, q.explicit)) break;
    }
    parallel.end();
    if (implicit and !use_stdin and totals.files == 0 and o.mode != .files)
        ig.report("No files were searched, which means ripgrep probably applied a filter you didn't expect.", .{});
    if (o.mode == .json) summaryJson(u.nowMonoNanos() - start) else if (o.stats and o.mode != .files) summary(u.nowMonoNanos() - start);
    if (re.gave_up) ig.report("PCRE2: error matching: match limit exceeded", .{});
    if (totals.files_matched > 0 and (o.quiet or !ig.failed)) return 0;
    return if (ig.failed) 2 else 1;
}
fn seconds(nanos: i64) f64 {
    return @as(f64, @floatFromInt(nanos)) / std.time.ns_per_s;
}
fn summary(nanos: i64) void {
    const t = totals;
    u.outf("\n{d} matches\n{d} matched lines\n{d} files contained matches\n{d} files searched\n{d} bytes printed\n{d} bytes searched\n{d:.6} seconds spent searching\n{d:.6} seconds\n", .{ t.matches, t.lines, t.files_matched, t.files, t.printed, t.searched, seconds(t.nanos), seconds(nanos) });
}
fn summaryJson(nanos: i64) void {
    const t = totals;
    put("{\"data\":{\"elapsed_total\":");
    Json.elapsed(nanos, true);
    Json.field(",\"stats\":{\"bytes_printed\":", t.printed);
    Json.field(",\"bytes_searched\":", t.searched);
    put(",\"elapsed\":");
    Json.elapsed(t.nanos, true);
    Json.field(",\"matched_lines\":", t.lines);
    Json.field(",\"matches\":", t.matches);
    Json.field(",\"searches\":", t.files);
    Json.field(",\"searches_with_match\":", t.files_matched);
    put("}},\"type\":\"summary\"}\n");
}
