// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// GNU-style patch: unified, context, normal and git diffs, and ed scripts.
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const input = @import("input.zig");
const bulk = @import("bulk.zig");
const datetime = @import("datetime.zig");
const linux = std.os.linux;
const S = linux.S;

const usage =
    \\Usage: patch [OPTION]... [ORIGFILE [PATCHFILE]]
    \\Apply a unified, context, normal or git diff, or an ed script, to files.
    \\
    \\  -p, --strip=NUM         strip NUM leading components from file names
    \\  -i, --input=PATCHFILE   read the patch from PATCHFILE
    \\  -d, --directory=DIR     change to DIR first
    \\  -R, --reverse           undo a patch
    \\  -N, --forward           skip patches that are already applied
    \\  -F, --fuzz=LINES        context lines that may differ (2)
    \\  -l, --ignore-whitespace
    \\  -f, --force             ask nothing; assume patches are not reversed
    \\  -t, --batch             ask nothing; assume that they are
    \\  -c, -e, -n, -u          the kind of diff (normally recognized)
    \\      --merge[=merge|diff3]   put conflicts into the file, between <<<<<<<, ======= and >>>>>>>
    \\  -D, --ifdef=NAME        keep both versions, between #ifdef NAME, #else and #endif
    \\  -o, --output=FILE       write the result to FILE
    \\  -r, --reject-file=FILE  write rejects to FILE ("-": discard)
    \\      --reject-format=FORMAT   context or unified
    \\  -E, --remove-empty-files
    \\  -T, --set-time  -Z, --set-utc   times from the patch
    \\  -b, --backup            keep the original (.orig)
    \\      --[no-]backup-if-mismatch
    \\  -V, --version-control=METHOD   simple, numbered, existing
    \\  -B, --prefix=PRE  -Y, --basename-prefix=PRE  -z, --suffix=SUFFIX
    \\      --dry-run           change nothing
    \\      --follow-symlinks  --binary  --posix
    \\  -s, --quiet  --verbose
    \\
;
const Kind = enum { none, unified, context, normal, git, ed };
const Line = struct { tag: u8, text: []const u8 }; // ' ' '-' '+'
const Hunk = struct { old: usize, new: usize, lines: []Line, func: []const u8 = "", n_old: usize = 0, n_new: usize = 0 };
const Side = struct {
    raw: ?[]const u8 = null, // what follows "--- "
    name: ?[]const u8 = null, // stripped
    time: ?datetime.Ts = null,
    absent: u2 = 0, // 1: says it is empty, 2: says it does not exist
    mode: u32 = 0,
};
const Patch = struct {
    kind: Kind = .none,
    side: [2]Side = .{ .{}, .{} },
    index: ?[]const u8 = null,
    rename: bool = false,
    copy: bool = false,
    binary: bool = false,
    is_git: bool = false,
    hunks: u.Vec(Hunk),
    line: usize = 0, // of the first hunk
    header: usize = 0, // where the text before it begins
    bad: ?usize = null,
};
const Options = struct {
    strip: ?usize = null,
    reverse: bool = false,
    forward: bool = false,
    force: bool = false,
    batch: bool = false,
    fuzz: usize = 2,
    loose: bool = false,
    kind: Kind = .none,
    output: ?[]const u8 = null,
    rejects: ?[]const u8 = null,
    reject_kind: Kind = .none,
    remove_empty: bool = false,
    set_time: bool = false,
    set_utc: bool = false,
    backup: bool = false,
    backup_mismatch: bool = true,
    method: enum { simple, numbered, existing } = .existing,
    prefix: ?[]const u8 = null,
    base_prefix: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    dry: bool = false,
    follow: bool = false,
    binary: bool = false,
    quiet: bool = false,
    verbose: bool = false,
    merge: enum { no, merge, diff3 } = .no,
    ifdef: ?[]const u8 = null,
};
var o = Options{};
var text: [][]const u8 = &.{}; // the patch, by lines
var at: usize = 0;
var out_fd: ?i32 = null; // -o
var backed = std.StringHashMap(void).init(u.alloc);

fn say(comptime fmt: []const u8, args: anytype) void {
    if (!o.quiet) tell(fmt, args);
}
var to_err = false; // the result goes to standard output
fn tell(comptime fmt: []const u8, args: anytype) void {
    if (to_err) u.errf(fmt, args) else u.outf(fmt, args);
}
fn die(comptime fmt: []const u8, args: anytype) noreturn {
    u.flush();
    u.errf("patch: **** " ++ fmt ++ "\n", args);
    std.process.exit(2);
}
/// A name the way a shell would need it.
fn quoted(name: []const u8) []const u8 {
    var plain = name.len > 0;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "%+,-./:=@_^]{}~#", ch) == null and ch < 128 or ch == '~' and name[0] == '~' or ch == '#' and name[0] == '#') {
        plain = false;
    };
    if (plain) return name;
    if (std.mem.indexOfScalar(u8, name, '\'') != null and std.mem.indexOfAny(u8, name, "\"$`\\!") == null)
        return u.allocPrint(u.alloc, "\"{s}\"", .{name}) catch name;
    var out = u.Vec(u8).init(u.alloc);
    out.push('\'');
    for (name) |ch| if (ch == '\'') out.pushSlice("'\\''") else out.push(ch);
    out.push('\'');
    return out.items;
}
fn ask(comptime prompt: []const u8) u8 {
    tell(prompt, .{});
    u.flush();
    if (u.File.open("/dev/tty", .{ .ACCMODE = .RDWR }, 0)) |tty| {
        defer tty.close();
        var b: [256]u8 = undefined;
        const n = tty.read(&b);
        if (n > 0) return b[0];
    }
    tell("\n", .{});
    return 0;
}

// ---------------------------------------------------------------- reading patches
fn lineAt(i: usize) []const u8 {
    if (i >= text.len) return "";
    return std.mem.trimEnd(u8, text[i], "\r\n");
}
fn num(s: []const u8, p: *usize) ?usize {
    const from = p.*;
    while (p.* < s.len and std.ascii.isDigit(s[p.*])) p.* += 1;
    return std.fmt.parseInt(usize, s[from..p.*], 10) catch null;
}
/// Names in git patches may be quoted like C strings.
fn unquote(s: []const u8) []const u8 {
    if (s.len < 2 or s[0] != '"') return s;
    var out = u.Vec(u8).init(u.alloc);
    var i: usize = 1;
    while (i < s.len and s[i] != '"') : (i += 1) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            out.push(s[i]);
            continue;
        }
        i += 1;
        if (s[i] >= '0' and s[i] <= '3' and i + 2 < s.len) {
            out.push(std.fmt.parseInt(u8, s[i..][0..3], 8) catch '?');
            i += 2;
        } else out.push(switch (s[i]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'a' => 7,
            'b' => 8,
            'v' => 11,
            'f' => 12,
            else => s[i],
        });
    }
    return out.items;
}
fn stripped(name: []const u8, implied: usize) ?[]const u8 {
    if (u.same(name, "/dev/null")) return null;
    var s = name;
    if (o.strip) |n_| {
        var n = n_ -| implied;
        while (n > 0) : (n -= 1) {
            const i = std.mem.indexOfScalar(u8, s, '/') orelse return null;
            s = std.mem.trimStart(u8, s[i..], "/");
        }
    } else s = s[if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| i + 1 else 0..];
    return if (s.len == 0) null else s;
}
/// "name<TAB>time"
fn header(side: *Side, raw_in: []const u8) void {
    const raw = std.mem.trimEnd(u8, raw_in, "\r\n");
    side.raw = raw;
    var name = raw;
    var time: []const u8 = "";
    if (raw.len > 0 and raw[0] == '"') {
        name = unquote(raw);
    } else if (std.mem.indexOfScalar(u8, raw, '\t')) |t| {
        name = raw[0..t];
        time = raw[t + 1 ..];
    } else if (std.mem.indexOfScalar(u8, raw, ' ')) |t| {
        // a time may also follow a space
        if (datetime.parse(raw[t + 1 ..], .{ .sec = 0 })) |x| {
            _ = x;
            name = raw[0..t];
            time = raw[t + 1 ..];
        } else if (o.strip == null or true) name = raw[0..if (std.mem.indexOfScalar(u8, raw[t..], '/') != null) raw.len else raw.len];
    }
    if (time.len > 0) side.time = datetime.parse(time, .{ .sec = 0 });
    if (u.same(name, "/dev/null")) {
        side.absent = 2;
        side.time = .{ .sec = 0 };
    }
    side.name = stripped(name, 0);
}
fn isNormal(s: []const u8) ?struct { a: usize, b: usize, op: u8, c: usize, d: usize } {
    var p: usize = 0;
    const a = num(s, &p) orelse return null;
    var b = a;
    if (p < s.len and s[p] == ',') {
        p += 1;
        b = num(s, &p) orelse return null;
    }
    if (p >= s.len or std.mem.indexOfScalar(u8, "acd", s[p]) == null) return null;
    const op = s[p];
    p += 1;
    const c = num(s, &p) orelse return null;
    var d = c;
    if (p < s.len and s[p] == ',') {
        p += 1;
        d = num(s, &p) orelse return null;
    }
    if (p != s.len) return null;
    return .{ .a = a, .b = b, .op = op, .c = c, .d = d };
}
fn wants(k: Kind) bool {
    return o.kind == .none or o.kind == k;
}
/// The next patch for a file, or null at the end.
fn next() ?Patch {
    var p = Patch{ .hunks = .init(u.alloc), .header = at };
    var git_at: ?usize = null;
    var git_names: [2]?[]const u8 = .{ null, null };
    var ext = false;
    while (at < text.len) : (at += 1) {
        const s = lineAt(at);
        const has = std.mem.startsWith;
        if (has(u8, s, "diff --git ")) {
            if (git_at != null and ext) break; // the one before had no hunks
            p = .{ .hunks = p.hunks, .header = p.header };
            git_at = at;
            ext = false;
            gitNames(s[11..], &git_names);
            continue;
        }
        if (git_at != null) {
            var e = true;
            if (has(u8, s, "old mode ")) p.side[0].mode = mode(s[9..]) else if (has(u8, s, "new mode ")) p.side[1].mode = mode(s[9..]) else if (has(u8, s, "deleted file mode ")) {
                p.side[0].mode = mode(s[18..]);
                p.side[1].absent = 2;
            } else if (has(u8, s, "new file mode ")) {
                p.side[1].mode = mode(s[14..]);
                p.side[0].absent = 2;
            } else if (has(u8, s, "rename from ")) {
                p.rename = true;
                git_names[0] = unquote(s[12..]);
            } else if (has(u8, s, "rename to ")) git_names[1] = unquote(s[10..]) else if (has(u8, s, "copy from ")) {
                p.copy = true;
                git_names[0] = unquote(s[10..]);
            } else if (has(u8, s, "copy to ")) git_names[1] = unquote(s[8..]) else if (has(u8, s, "index ")) {
                e = false;
                if (std.mem.lastIndexOfScalar(u8, s, ' ')) |i| if (i > 6) {
                    for (&p.side) |*x| x.mode = mode(s[i + 1 ..]);
                };
            } else if (has(u8, s, "GIT binary patch") or has(u8, s, "Binary files ") and std.mem.endsWith(u8, s, " differ")) p.binary = true else e = false;
            if (e) ext = true;
        }
        if (has(u8, s, "Index:")) {
            p.index = stripped(std.mem.trim(u8, s[6..], " \t"), 0);
            continue;
        }
        if (has(u8, s, "--- ") and has(u8, lineAt(at + 1), "+++ ") and wants(.unified) and has(u8, lineAt(at + 2), "@@ -")) {
            carriage();
            header(&p.side[0], text[at][4..]);
            header(&p.side[1], text[at + 1][4..]);
            at += 2;
            p.kind = .unified;
            break;
        }
        if (has(u8, s, "*** ") and has(u8, lineAt(at + 1), "--- ") and has(u8, lineAt(at + 2), "***************") and wants(.context)) {
            carriage();
            header(&p.side[0], text[at][4..]);
            header(&p.side[1], text[at + 1][4..]);
            at += 2;
            p.kind = .context;
            break;
        }
        if (has(u8, s, "@@ -") and wants(.unified)) {
            p.kind = .unified;
            break;
        }
        if (has(u8, s, "***************") and has(u8, lineAt(at + 1), "*** ") and wants(.context)) {
            p.kind = .context;
            break;
        }
        if (wants(.ed) and p.kind == .none and git_at == null and isEd(s)) {
            p.kind = .ed;
            break;
        }
        if (isNormal(s) != null and wants(.normal) and (has(u8, lineAt(at + 1), "< ") or has(u8, lineAt(at + 1), "> ") or u.same(lineAt(at + 1), "<") or u.same(lineAt(at + 1), ">"))) {
            p.kind = .normal;
            break;
        }
    }
    p.is_git = git_at != null;
    if (p.kind == .none and !(p.is_git and ext)) return null;
    if (p.kind == .none) p.kind = .git;
    p.line = at + 1;
    if (p.is_git) for (&p.side, 0..) |*x, i| if (x.name == null and x.absent != 2 or p.rename or p.copy) {
        // rename lines have no a/ and b/
        if (git_names[i]) |n| x.name = stripped(n, if (p.rename or p.copy) 1 else 0);
        if (p.rename or p.copy) if (o.strip) |k| if (k == 0) {
            x.name = u.allocPrint(u.alloc, "{c}/{s}", .{ @as(u8, if (i == 0) 'a' else 'b'), git_names[i] orelse "" }) catch null;
        };
    };
    if (p.kind != .git and p.kind != .ed) hunks(&p);
    if (p.hunks.items.len > 0) {
        const h = p.hunks.items[0];
        const counts = [2]usize{ h.old, h.new };
        const lens = [2]usize{ h.n_old, h.n_new };
        for (&p.side, 0..) |*x, i| if (counts[i] == 0 and lens[i] == 0 and x.absent == 0 and p.hunks.items.len == 1) {
            x.absent = if (x.time != null and x.time.?.sec == 0) 2 else 1;
        };
    }
    return p;
}
fn mode(s: []const u8) u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, s, " "), 8) catch 0;
}
fn gitNames(s: []const u8, names: *[2]?[]const u8) void {
    names.* = .{ null, null };
    if (s.len > 0 and s[0] == '"') {
        names[0] = unquote(s);
        var i: usize = 1;
        while (i < s.len and s[i] != '"') : (i += 1) if (s[i] == '\\') {
            i += 1;
        };
        if (i + 2 < s.len) names[1] = unquote(s[i + 2 ..]);
        return;
    }
    // "a/x b/x": both halves are the same apart from the prefix
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, ' ')) |sp| : (i = sp + 1) {
        const a = s[0..sp];
        const b = unquote(s[sp + 1 ..]);
        const ta = if (std.mem.indexOfScalar(u8, a, '/')) |x| a[x..] else a;
        const tb = if (std.mem.indexOfScalar(u8, b, '/')) |x| b[x..] else b;
        if (u.same(ta, tb)) {
            names.* = .{ a, b };
            return;
        }
    }
}
/// The header ends in CR LF: the whole patch was converted.
fn carriage() void {
    if (o.binary or !std.mem.endsWith(u8, text[at], "\r\n")) return;
    say("(Stripping trailing CRs from patch; use --binary to disable.)\n", .{});
    for (text[at..]) |*l| if (std.mem.endsWith(u8, l.*, "\r\n")) {
        const c = u.alloc.dupe(u8, l.*[0 .. l.len - 1]) catch @panic("oom");
        c[c.len - 1] = '\n';
        l.* = c;
    };
}
fn noNewline(lines: *u.Vec(Line)) void {
    if (at < text.len and text[at].len > 0 and text[at][0] == '\\') {
        at += 1;
        if (lines.items.len > 0) {
            const l = &lines.items[lines.items.len - 1];
            l.text = std.mem.trimEnd(u8, l.text, "\n");
        }
    }
}
fn hunks(p: *Patch) void {
    while (at < text.len) {
        const from = at;
        const h = (switch (p.kind) {
            .unified => unified(p),
            .context => context(p),
            else => normal(p),
        }) orelse {
            if (p.bad == null) at = from;
            return;
        };
        p.hunks.push(h);
    }
}
fn finishHunk(h: *Hunk) void {
    for (h.lines) |l| {
        if (l.tag != '+') h.n_old += 1;
        if (l.tag != '-') h.n_new += 1;
    }
}
fn range(s: []const u8, p: *usize, first: *usize, count: *usize) bool {
    first.* = num(s, p) orelse return false;
    count.* = 1;
    if (p.* < s.len and s[p.*] == ',') {
        p.* += 1;
        count.* = num(s, p) orelse return false;
    }
    return true;
}
fn unified(p: *Patch) ?Hunk {
    const s = lineAt(at);
    if (!std.mem.startsWith(u8, s, "@@ -")) return null;
    var i: usize = 4;
    var h = Hunk{ .old = 0, .new = 0, .lines = &.{} };
    var n_old: usize = 0;
    var n_new: usize = 0;
    p.bad = at;
    if (!range(s, &i, &h.old, &n_old) or !std.mem.startsWith(u8, s[i..], " +")) return null;
    i += 2;
    if (!range(s, &i, &h.new, &n_new)) return null;
    if (std.mem.indexOfPos(u8, s, i, "@@")) |e| h.func = std.mem.trimEnd(u8, text[at], "\n")[e + 2 ..];
    if (std.mem.trim(u8, h.func, " \r").len == 0) h.func = "";
    at += 1;
    var lines = u.Vec(Line).init(u.alloc);
    while (n_old > 0 or n_new > 0) {
        p.bad = at;
        if (at >= text.len) {
            // trailing empty context lines may have been cut off
            if (n_old == n_new and n_old < 3 and lines.items.len > 0) {
                while (n_old > 0) : (n_old -= 1) lines.push(.{ .tag = ' ', .text = "\n" });
                break;
            }
            return null;
        }
        const l = text[at];
        var tag: u8 = if (l.len == 0) ' ' else l[0];
        var body = if (l.len > 0) l[1..] else l;
        if (tag == '\n' or tag == '\r' or tag == '\t') { // an empty line whose blank is gone
            tag = ' ';
            body = l;
        }
        switch (tag) {
            ' ' => {
                if (n_old == 0 or n_new == 0) return null;
                n_old -= 1;
                n_new -= 1;
            },
            '-' => {
                if (n_old == 0) return null;
                n_old -= 1;
            },
            '+' => {
                if (n_new == 0) return null;
                n_new -= 1;
            },
            else => return null,
        }
        lines.push(.{ .tag = tag, .text = body });
        at += 1;
        noNewline(&lines);
    }
    p.bad = null;
    h.lines = lines.items;
    finishHunk(&h);
    if (h.n_old == 0) h.old += 1;
    if (h.n_new == 0) h.new += 1;
    if (p.hunks.items.len == 0) { // so that "0,0" is still seen
        if (h.n_old == 0) h.old -= 1;
        if (h.n_new == 0) h.new -= 1;
    }
    return h;
}
fn context(p: *Patch) ?Hunk {
    if (!std.mem.startsWith(u8, lineAt(at), "***************")) return null;
    var h = Hunk{ .old = 0, .new = 0, .lines = &.{}, .func = lineAt(at)[15..] };
    p.bad = at;
    at += 1;
    var ends: [2]usize = .{ 0, 0 };
    var parts: [2]u.Vec(Line) = .{ .init(u.alloc), .init(u.alloc) };
    for (0..2) |k| {
        p.bad = at;
        const s = lineAt(at);
        const mark = if (k == 0) "*** " else "--- ";
        if (!std.mem.startsWith(u8, s, mark)) return null;
        var i: usize = 4;
        const first = num(s, &i) orelse return null;
        ends[k] = first;
        if (i < s.len and s[i] == ',') {
            i += 1;
            ends[k] = num(s, &i) orelse return null;
        }
        if (k == 0) h.old = first else h.new = first;
        at += 1;
        var left = if (ends[k] == 0) 0 else ends[k] + 1 -| first;
        while (at < text.len and left > 0) {
            const l = text[at];
            if (l.len < 2 or std.mem.indexOfScalar(u8, " -+!", l[0]) == null or l[1] != ' ' and l[1] != '\t' and l[1] != '\n') {
                if (l.len > 0 and (l[0] == '\n')) {
                    parts[k].push(.{ .tag = ' ', .text = l });
                    at += 1;
                    left -= 1;
                    continue;
                }
                break;
            }
            if (k == 0 and std.mem.startsWith(u8, l, "--- ") and std.mem.endsWith(u8, lineAt(at), " ----")) break;
            const body = if (l[1] == '\n') l[1..] else l[2..];
            parts[k].push(.{ .tag = l[0], .text = body });
            at += 1;
            left -= 1;
            noNewline(&parts[k]);
        }
        if (left > 0 and parts[k].items.len > 0) return null; // only a part without changes may be missing
    }
    const count = [2]usize{ if (ends[0] == 0) 0 else ends[0] + 1 - h.old, if (ends[1] == 0) 0 else ends[1] + 1 - h.new };
    // the half that was left out is the context of the other one
    for (0..2) |k| if (parts[k].items.len == 0 and count[k] > 0) for (parts[1 - k].items) |l| if (l.tag == ' ') parts[k].push(l);
    if (parts[0].items.len != count[0] or parts[1].items.len != count[1]) return null;
    var lines = u.Vec(Line).init(u.alloc);
    var a: usize = 0;
    var b: usize = 0;
    const x = parts[0].items;
    const y = parts[1].items;
    while (a < x.len or b < y.len) {
        while (a < x.len and x[a].tag != ' ') : (a += 1) lines.push(.{ .tag = '-', .text = x[a].text });
        while (b < y.len and y[b].tag != ' ') : (b += 1) lines.push(.{ .tag = '+', .text = y[b].text });
        if (a < x.len and b < y.len) {
            lines.push(x[a]);
            a += 1;
            b += 1;
        } else if (a < x.len or b < y.len) return null;
    }
    p.bad = null;
    h.lines = lines.items;
    finishHunk(&h);
    return h;
}
fn normal(p: *Patch) ?Hunk {
    const r = isNormal(lineAt(at)) orelse return null;
    p.bad = at;
    at += 1;
    var lines = u.Vec(Line).init(u.alloc);
    if (r.op != 'a') for (r.a..r.b + 1) |_| {
        p.bad = at;
        if (at >= text.len or text[at][0] != '<') return null;
        lines.push(.{ .tag = '-', .text = text[at][@min(2, text[at].len - 1)..] });
        at += 1;
        noNewline(&lines);
    };
    if (r.op == 'c') {
        p.bad = at;
        if (!std.mem.startsWith(u8, lineAt(at), "---")) return null;
        at += 1;
    }
    if (r.op != 'd') for (r.c..r.d + 1) |_| {
        p.bad = at;
        if (at >= text.len or text[at][0] != '>') return null;
        lines.push(.{ .tag = '+', .text = text[at][@min(2, text[at].len - 1)..] });
        at += 1;
        noNewline(&lines);
    };
    p.bad = null;
    var h = Hunk{ .old = r.a, .new = r.c, .lines = lines.items };
    finishHunk(&h);
    if (h.n_old == 0) h.old += 1;
    if (h.n_new == 0) h.new += 1;
    return h;
}
fn swap(h: *Hunk) void {
    std.mem.swap(usize, &h.old, &h.new);
    std.mem.swap(usize, &h.n_old, &h.n_new);
    for (h.lines) |*l| l.tag = switch (l.tag) {
        '-' => '+',
        '+' => '-',
        else => ' ',
    };
    // removed lines come first
    var i: usize = 0;
    while (i < h.lines.len) {
        if (h.lines[i].tag == ' ') {
            i += 1;
            continue;
        }
        var e = i;
        while (e < h.lines.len and h.lines[e].tag != ' ') e += 1;
        std.mem.sort(Line, h.lines[i..e], {}, struct {
            fn lt(_: void, a: Line, b: Line) bool {
                return a.tag == '-' and b.tag == '+';
            }
        }.lt);
        i = e;
    }
}

// ---------------------------------------------------------------- applying
const Job = struct {
    in: bulk.Lines,
    back: bulk.Lines = .{}, // the same for searching backwards, with a window of its own
    all: [][]const u8 = &.{}, // all lines of the input, for merging and ed scripts
    out: bulk.Spool = .{},
    lines_out: usize = 0,
    frozen: usize = 0, // lines of the input that are done
    in_offset: isize = 0,
    out_offset: isize = 0,

    fn emit(self: *Job, s: []const u8) void {
        if (s.len == 0) return;
        if (self.out.size > 0 and self.out.last != '\n') {
            self.out.add("\n");
            self.lines_out += 1;
        }
        self.out.add(s);
        if (o.merge != .no) self.lines_out += std.mem.count(u8, s, "\n");
    }
    fn copyTo(self: *Job, line: usize) void {
        while (self.frozen < line and self.frozen < self.in.count) : (self.frozen += 1) self.emit(self.in.get(self.frozen));
    }
    const merge = mergeHunk;
    fn matches(lines: *bulk.Lines, old: []const []const u8, where: isize, prefix: usize, suffix: usize) bool {
        if (where < 1) return false;
        var i = prefix;
        while (i + suffix < old.len) : (i += 1) {
            const n = @as(usize, @intCast(where)) - 1 + i;
            if (n >= lines.count) return false;
            const a = lines.get(n);
            const b = old[i];
            if (if (o.loose) !similar(a, b) else !std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }
    /// The line where the hunk fits, 0 if there is none.
    fn locate(self: *Job, h: *const Hunk, fuzz: usize) usize {
        var old = u.Vec([]const u8).init(u.alloc);
        defer old.deinit();
        for (h.lines) |l| if (l.tag != '+') old.push(l.text);
        const n: isize = @intCast(old.items.len);
        const guess = @as(isize, @intCast(h.old)) + self.in_offset;
        if (n == 0) return @intCast(@max(1, guess));
        var pre: isize = 0;
        while (h.lines[@intCast(pre)].tag == ' ') pre += 1;
        var suf: isize = 0;
        while (h.lines[h.lines.len - 1 - @as(usize, @intCast(suf))].tag == ' ') suf += 1;
        const ctx = @max(pre, suf);
        const extra: isize = @intCast(fuzz);
        var pf = extra + pre - ctx;
        const sf = extra + suf - ctx;
        const total: isize = @intCast(self.in.count);
        const frozen: isize = @intCast(self.frozen);
        const max_pos = total - (n - sf) + 1 - guess;
        var max_neg = guess - (frozen + 1);
        if (guess <= max_neg) max_neg = guess - 1;
        const z = struct {
            fn f(x: isize) usize {
                return @intCast(@max(0, x));
            }
        }.f;
        if (pf < 0 and h.old <= 1) { // only at the beginning
            if (sf < 0 and (n != total or pre < frozen)) return 0;
            const d = 1 - guess;
            if (frozen <= pre and d <= max_pos and matches(&self.in, old.items, 1, 0, z(sf))) {
                self.in_offset += d;
                return 1;
            }
            return 0;
        }
        pf = @max(pf, 0);
        if (sf < 0) { // only at the end
            const d = guess - (total - n + 1);
            if (d <= max_neg and matches(&self.back, old.items, guess - d, z(pf), 0)) {
                self.in_offset -= d;
                return @intCast(guess - d);
            }
            return 0;
        }
        var d: isize = 0;
        while (d <= @max(max_pos, max_neg)) : (d += 1) {
            if (d <= max_pos and guess + d > frozen and matches(&self.in, old.items, guess + d, z(pf), z(sf))) {
                self.in_offset += d;
                return @intCast(guess + d);
            }
            if (d > 0 and d <= max_neg and matches(&self.back, old.items, guess - d, z(pf), z(sf))) {
                self.in_offset -= d;
                return @intCast(guess - d);
            }
        }
        return 0;
    }
    fn apply(self: *Job, h: *const Hunk, where: usize) void {
        self.copyTo(where - 1);
        var n = where - 1;
        var state: enum { both, old, new } = .both; // --ifdef: which version the lines are of
        for (h.lines) |l| {
            if (o.ifdef) |name| if (o.merge == .no) {
                const line = struct {
                    fn f(j: *Job, a: []const u8, b: []const u8) void {
                        j.emit(std.mem.concat(u.alloc, u8, &.{ a, b, "\n" }) catch @panic("oom"));
                    }
                }.f;
                switch (l.tag) {
                    ' ' => if (state != .both) line(self, "#endif", ""),
                    '-' => if (state == .both) line(self, "#ifndef ", name),
                    else => if (state == .old) line(self, "#else", "") else if (state == .both) line(self, "#ifdef ", name),
                }
                state = switch (l.tag) {
                    ' ' => .both,
                    '-' => .old,
                    else => .new,
                };
                if (l.tag == '-' and n < self.in.count) self.emit(self.in.get(n));
            };
            switch (l.tag) {
                ' ' => {
                    if (n < self.in.count) self.emit(self.in.get(n));
                    n += 1;
                },
                '-' => n += 1,
                else => self.emit(l.text),
            }
        }
        if (state != .both) self.emit("#endif\n");
        self.frozen = n;
        self.out_offset += @as(isize, @intCast(h.n_new)) - @as(isize, @intCast(h.n_old));
    }
};
fn blank(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}
fn similar(a_in: []const u8, b_in: []const u8) bool {
    const a = std.mem.trimEnd(u8, a_in, " \t\r\n");
    const b = std.mem.trimEnd(u8, b_in, " \t\r\n");
    var i: usize = 0;
    var k: usize = 0;
    while (true) {
        if (i < a.len and k < b.len and blank(a[i]) and blank(b[k])) {
            while (i < a.len and blank(a[i])) i += 1;
            while (k < b.len and blank(b[k])) k += 1;
        }
        if (i == a.len or k == b.len) return i == a.len and k == b.len;
        if (a[i] != b[k]) return false;
        i += 1;
        k += 1;
    }
}

// ---------------------------------------------------------------- ed scripts
/// "LINE[,LINE]COMMAND" with a, c, d or i, the way diff -e writes it.
fn edCommand(s: []const u8) ?struct { a: usize, b: usize, op: u8 } {
    var p: usize = 0;
    const a = num(s, &p) orelse return null;
    var b = a;
    if (p < s.len and s[p] == ',') {
        p += 1;
        b = num(s, &p) orelse return null;
    }
    if (p + 1 != s.len or std.mem.indexOfScalar(u8, "acdi", s[p]) == null) return null;
    return .{ .a = a, .b = b, .op = s[p] };
}
fn isEd(s: []const u8) bool {
    return edCommand(s) != null;
}
/// Carry out the script at `at`; it ends at the first line that is no command.
fn edit(job: *Job) void {
    if (o.verbose) say("Hmm...  Looks like an ed script to me...\n", .{});
    var lines = u.Vec([]const u8).init(u.alloc);
    lines.pushSlice(job.all);
    var dot: usize = 0; // the last line that was added
    while (at < text.len) {
        if (u.same(lineAt(at), "s/.//")) { // after a line "..": diff -e cannot write "." otherwise
            at += 1;
            if (dot == 0 or lines.items[dot - 1].len < 2) die("ed script failed at line {d}", .{at});
            lines.items[dot - 1] = lines.items[dot - 1][1..];
            continue;
        }
        const k = edCommand(lineAt(at)) orelse break;
        at += 1;
        const bad = k.b < k.a or k.b > lines.items.len or k.a == 0 and k.op != 'a' and k.op != 'i';
        if (bad) die("ed script failed at line {d}", .{at});
        const from = at;
        if (k.op != 'd') while (true) : (at += 1) {
            if (at >= text.len) die("ed script failed: the text is not ended by \".\"", .{});
            if (u.same(lineAt(at), ".")) break;
        };
        const added = text[from..at];
        if (k.op != 'd') at += 1;
        const start = switch (k.op) {
            'a' => k.b,
            'i' => k.b -| 1,
            else => k.a - 1,
        };
        const gone = if (k.op == 'c' or k.op == 'd') k.b + 1 - k.a else 0;
        const tail = u.alloc.dupe([]const u8, lines.items[start + gone ..]) catch @panic("oom");
        defer u.alloc.free(tail);
        lines.items.len = start;
        lines.pushSlice(added);
        dot = start + added.len;
        lines.pushSlice(tail);
    }
    // what follows is ignored by ed, up to a line that begins another patch
    for (lines.items) |l| job.emit(l);
    job.frozen = job.all.len;
    if (o.verbose) say("done\n", .{});
}

// ---------------------------------------------------------------- merging
const Region = struct { from: usize, to: usize, pair: []?usize }; // for every old line the line of the file it is
/// The part of the file that is most like the old side of the hunk, with the lines that correspond.
fn similarRegion(self: *const Job, old: []const []const u8, guess: usize) Region {
    const in = self.all[self.frozen..];
    const w = in.len + 1;
    const pair = u.alloc.alloc(?usize, old.len) catch @panic("oom");
    @memset(pair, null);
    const near = std.math.clamp(guess -| 1, self.frozen, self.all.len);
    const none = Region{ .from = near, .to = near, .pair = pair };
    if (in.len == 0 or old.len == 0) return none;
    // cost of the first i old lines against a part of the file that ends before line j;
    // it may begin and end anywhere
    const rows = u.alloc.alloc(Cell, w * 2) catch die("out of memory", .{});
    defer u.alloc.free(rows);
    var up = rows[0..w];
    var row = rows[w..];
    const want = near - self.frozen;
    for (up, 0..) |*c, j| c.* = .{ .cost = 0, .from = @intCast(j) };
    for (old, 1..) |line, i| {
        row[0] = .{ .cost = @intCast(i), .from = 0 };
        for (in, 1..) |x, j| {
            var c = up[j].plus();
            if (row[j - 1].plus().better(c, want)) c = row[j - 1].plus();
            if (alike(line, x)) {
                var same = up[j - 1];
                same.pairs += 1;
                if (!c.better(same, want)) c = same;
            }
            row[j] = c;
        }
        std.mem.swap([]Cell, &up, &row);
    }
    var to: usize = 0;
    for (up, 0..) |c, k| if (c.better(up[to], want)) {
        to = k;
    };
    if (up[to].cost >= old.len) return none;
    const from = up[to].from;
    // which lines correspond within that part
    const n = to - from + 1;
    const cost = u.alloc.alloc(u32, (old.len + 1) * n) catch die("out of memory", .{});
    defer u.alloc.free(cost);
    for (0..old.len + 1) |i| for (0..n) |j| {
        cost[i * n + j] = if (i == 0) @intCast(j) else if (j == 0) @intCast(i) else if (alike(old[i - 1], in[from + j - 1])) cost[(i - 1) * n + j - 1] else 1 + @min(cost[(i - 1) * n + j], cost[i * n + j - 1]);
    };
    var i = old.len;
    var j = n - 1;
    while (i > 0 and j > 0) {
        if (alike(old[i - 1], in[from + j - 1])) {
            i -= 1;
            j -= 1;
            pair[i] = self.frozen + from + j;
        } else if (cost[(i - 1) * n + j] <= cost[i * n + j - 1]) i -= 1 else j -= 1;
    }
    return .{ .from = self.frozen + from, .to = self.frozen + to, .pair = pair };
}
const Cell = struct {
    cost: u32,
    from: u32,
    pairs: u32 = 0,
    fn plus(c: Cell) Cell {
        return .{ .cost = c.cost + 1, .from = c.from, .pairs = c.pairs };
    }
    /// Cheaper; if not that, closer to where the hunk should be, or with more in common.
    fn better(a: Cell, b: Cell, want: usize) bool {
        if (a.cost != b.cost) return a.cost < b.cost;
        const da = @max(a.from, want) - @min(a.from, want);
        const db = @max(b.from, want) - @min(b.from, want);
        return if (da != db) da < db else a.pairs > b.pairs;
    }
};
fn alike(a: []const u8, b: []const u8) bool {
    return if (o.loose) similar(a, b) else std.mem.eql(u8, a, b);
}
fn sameLines(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}
/// Three-way merge of a hunk that does not apply. Returns false after a conflict.
fn mergeHunk(self: *Job, h: *const Hunk, number: usize) bool {
    var old = u.Vec([]const u8).init(u.alloc);
    var new = u.Vec([]const u8).init(u.alloc);
    var kept = u.Vec(?usize).init(u.alloc); // for every old line its place among the new ones
    for (h.lines) |l| {
        if (l.tag != '+') {
            old.push(l.text);
            kept.push(if (l.tag == ' ') new.items.len else null);
        }
        if (l.tag != '-') new.push(l.text);
    }
    const r = similarRegion(self, old.items, off(h.old, self.in_offset));
    self.copyTo(r.from);
    var good = true;
    var said: u8 = 0;
    var i: usize = 0;
    var f = r.from;
    var n: usize = 0;
    while (true) {
        // up to the next line that is the same in all three
        var e = i;
        while (e < old.items.len and (r.pair[e] == null or kept.items[e] == null)) e += 1;
        const end = e == old.items.len;
        const was = old.items[i..e];
        const mine = self.all[f..if (end) r.to else r.pair[e].?];
        const theirs = new.items[n..if (end) new.items.len else kept.items[e].?];
        const line = self.lines_out + 1;
        if (sameLines(was, theirs)) {
            for (mine) |l| self.emit(l);
        } else {
            var state: u8 = 'm';
            if (sameLines(mine, theirs)) {
                state = 'a';
                for (mine) |l| self.emit(l);
            } else if (sameLines(was, mine)) {
                for (theirs) |l| self.emit(l);
            } else {
                state = 'c';
                good = false;
                self.emit("<<<<<<<\n");
                for (mine) |l| self.emit(l);
                if (o.merge == .diff3) {
                    self.emit("|||||||\n");
                    for (was) |l| self.emit(l);
                }
                self.emit("=======\n");
                for (theirs) |l| self.emit(l);
                self.emit(">>>>>>>\n");
            }
            if (said == 0) say("Hunk #{d} ", .{number});
            if (state == said) say(",", .{}) else {
                if (said != 0) say(", ", .{});
                say("{s} at ", .{switch (state) {
                    'm' => "merged",
                    'a' => "already applied",
                    else => "NOT MERGED",
                }});
            }
            said = state;
            const stop = self.lines_out;
            if (stop > line) say("{d}-{d}", .{ line, stop }) else say("{d}", .{line});
        }
        if (end) break;
        self.emit(self.all[r.pair[e].?]);
        i = e + 1;
        f = r.pair[e].? + 1;
        n = kept.items[e].? + 1;
    }
    if (said != 0) say(".\n", .{});
    self.frozen = r.to;
    self.in_offset += @as(isize, @intCast(r.to)) - @as(isize, @intCast(off(h.old + h.n_old, self.in_offset))) + 1;
    self.out_offset += @as(isize, @intCast(h.n_new)) - @as(isize, @intCast(h.n_old));
    return good;
}

// ---------------------------------------------------------------- rejects
fn off(n: usize, by: isize) usize {
    return @intCast(@max(0, @as(isize, @intCast(n)) + by));
}
fn rejectUnified(r: *u.Vec(u8), h: *const Hunk, by: isize) void {
    var b: [160]u8 = undefined;
    r.pushSlice("@@ -");
    for ([2]usize{ h.old, h.new }, [2]usize{ h.n_old, h.n_new }, 0..) |first_, n, k| {
        const first = off(first_, by) - @intFromBool(n == 0 and first_ > 0);
        if (k == 1) r.pushSlice(" +");
        r.pushSlice(if (n == 1) u.bufPrint(&b, "{d}", .{first}) catch "" else u.bufPrint(&b, "{d},{d}", .{ first, n }) catch "");
    }
    r.pushSlice(" @@");
    r.pushSlice(h.func);
    r.push('\n');
    for (h.lines) |l| rejectLine(r, l.tag, "", l.text);
}
fn rejectLine(r: *u.Vec(u8), tag: u8, sep: []const u8, s: []const u8) void {
    r.push(tag);
    r.pushSlice(sep);
    r.pushSlice(s);
    if (!std.mem.endsWith(u8, s, "\n")) r.pushSlice("\n\\ No newline at end of file\n");
}
fn rejectContext(r: *u.Vec(u8), h: *const Hunk, by: isize) void {
    var b: [160]u8 = undefined;
    r.pushSlice("***************");
    r.pushSlice(h.func);
    r.push('\n');
    for (0..2) |k| {
        const first = off(if (k == 0) h.old else h.new, by);
        const n = if (k == 0) h.n_old else h.n_new;
        const mark = if (k == 0) "***" else "---";
        r.pushSlice((if (n == 0) u.bufPrint(&b, "{s} {d} {s}{s}\n", .{ mark, first -| 1, mark, mark[0..1] }) else if (n == 1) u.bufPrint(&b, "{s} {d} {s}{s}\n", .{ mark, first, mark, mark[0..1] }) else u.bufPrint(&b, "{s} {d},{d} {s}{s}\n", .{ mark, first, first + n - 1, mark, mark[0..1] })) catch "");
        var i: usize = 0;
        while (i < h.lines.len) {
            if (h.lines[i].tag == ' ') {
                rejectLine(r, ' ', " ", h.lines[i].text);
                i += 1;
                continue;
            }
            var e = i;
            var both = [2]bool{ false, false };
            while (e < h.lines.len and h.lines[e].tag != ' ') : (e += 1) both[@intFromBool(h.lines[e].tag == '+')] = true;
            for (h.lines[i..e]) |l| if (l.tag == @as(u8, if (k == 0) '-' else '+')) rejectLine(r, if (both[0] and both[1]) '!' else l.tag, " ", l.text);
            i = e;
        }
    }
}

// ---------------------------------------------------------------- files
fn dangerous(name: []const u8) bool {
    if (name.len > 0 and name[0] == '/') return true;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |p| if (u.same(p, "..")) return true;
    return false;
}
/// Does the directory of the name lie below the current one, symbolic links followed?
fn inside(name: []const u8) bool {
    var cwd: [4096]u8 = undefined;
    const a = linux.readlink("/proc/self/cwd", &cwd, cwd.len);
    if (!u.ok(a)) return true;
    var dir = u.dirname(name);
    while (u.stat(dir, true) == null and dir.len > 1) dir = u.dirname(dir);
    const fd = u.open(u.zstr(dir), .{ .PATH = true, .CLOEXEC = true }, 0);
    if (!u.ok(fd)) return true;
    defer _ = linux.close(@intCast(fd));
    var b: [4096]u8 = undefined;
    var link: [40]u8 = undefined;
    const n = linux.readlink(std.fmt.bufPrintZ(&link, "/proc/self/fd/{d}", .{fd}) catch return true, &b, b.len);
    if (!u.ok(n)) return true;
    return std.mem.startsWith(u8, b[0..n], cwd[0..a]) and (n == a or a == 1 or b[a] == '/');
}
fn depth(name: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, name, '/');
    while (it.next()) |_| n += 1;
    return n;
}
fn newDirs(name: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, name, i + 1, '/')) |x| : (i = x) {
        if (u.stat(name[0..x], true) == null) n += 1;
    }
    return n;
}
fn best(names: []const ?[]const u8, ok: []const bool) ?usize {
    var b: ?usize = null;
    for (names, 0..) |n_, i| if (n_) |n| if (ok[i]) {
        const c = if (b) |x| names[x].? else {
            b = i;
            continue;
        };
        const x = [3]usize{ depth(n), u.basename(n).len, n.len };
        const y = [3]usize{ depth(c), u.basename(c).len, c.len };
        for (x, y) |p, q| if (p != q) {
            if (p < q) b = i;
            break;
        };
    };
    return b;
}
fn choose(p: *const Patch, rev: usize) ?[]const u8 {
    const old = &p.side[rev];
    const new = &p.side[1 - rev];
    if (p.rename or p.copy) return if (old.name != null and u.stat(old.name.?, false) == null and new.name != null and u.stat(new.name.?, false) != null) new.name else old.name;
    var names = [3]?[]const u8{ old.name, new.name, p.index };
    var there: [3]bool = @splat(false);
    var all: [3]bool = @splat(false);
    for (&names, 0..) |*n, i| if (n.*) |x| {
        if (dangerous(x)) {
            if (o.verbose or !(i == 1 and names[0] != null and u.same(x, names[0].?)) and false) say("Ignoring potentially dangerous file name {s}\n", .{quoted(x)});
            n.* = null;
            continue;
        }
        if (!inside(x)) {
            n.* = null;
            continue;
        }
        there[i] = u.stat(x, false) != null;
        all[i] = true;
    };
    if (best(&names, &there)) |i| return names[i];
    if (old.absent > 0) { // a new file: where most of the directories are there already
        var least: usize = 1 << 30;
        for (names) |n| if (n) |x| {
            least = @min(least, newDirs(x));
        };
        for (names, 0..) |n, i| if (n) |x| {
            all[i] = newDirs(x) == least;
        };
        if (best(&names, &all)) |i| return names[i];
    }
    if (new.absent == 2 and !p.is_git or p.is_git) if (best(&names, &all)) |i| return names[i];
    return null;
}
fn backupName(name: []const u8) []const u8 {
    const join = std.mem.concat;
    if (o.prefix != null or o.base_prefix != null or o.suffix != null) if (o.method != .numbered) {
        const dir = name[0 .. name.len - u.basename(name).len];
        return join(u.alloc, u8, &.{ o.prefix orelse "", dir, o.base_prefix orelse "", u.basename(name), o.suffix orelse "" }) catch name;
    };
    var n: usize = 1;
    var found = false;
    if (o.method != .simple) while (n < 100000) : (n += 1) {
        const x = u.allocPrint(u.alloc, "{s}.~{d}~", .{ name, n }) catch return name;
        if (u.stat(x, false) == null) {
            if (o.method == .numbered or found) return x;
            break;
        }
        found = true;
    };
    return join(u.alloc, u8, &.{ name, ".orig" }) catch name;
}
fn makeDirs(name: []const u8) void {
    var i: usize = 1;
    while (std.mem.indexOfScalarPos(u8, name, i, '/')) |x| : (i = x + 1) _ = linux.mkdir(u.zstr(name[0..x]), 0o777);
}
fn removeDirs(name: []const u8) void {
    var d = u.dirname(name);
    while (d.len > 0 and !u.same(d, ".") and !u.same(d, "/")) : (d = u.dirname(d)) if (!u.ok(linux.rmdir(u.zstr(d)))) return;
}
fn store(name: []const u8, data: *bulk.Text, perms: u32, like: ?u.Stat, symlink: bool) void {
    const base = u.basename(name);
    const tmp = u.allocPrint(u.alloc, "{s}{s}.{d}.tmp", .{ name[0 .. name.len - base.len], base[0..@min(base.len, 200)], linux.getpid() }) catch @panic("oom");
    _ = linux.unlink(u.zstr(tmp));
    if (symlink) {
        if (!u.ok(linux.symlink(u.zstr(std.mem.trimEnd(u8, data.get(0, 4096), "\n")), u.zstr(tmp)))) die("Can't create symbolic link {s}", .{quoted(name)});
    } else {
        const rc = u.open(u.zstr(tmp), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        if (!u.ok(rc)) die("Can't create temporary file {s} : {s}", .{ quoted(tmp), u.strerr(u.errno(rc)) });
        const f = u.File{ .fd = @intCast(rc) };
        if (!copy(f, data)) {
            _ = linux.unlink(u.zstr(tmp));
            die("write error : No space left on device", .{});
        }
        if (like) |st| _ = linux.fchown(f.fd, st.uid, st.gid);
        _ = linux.fchmod(f.fd, @intCast(perms));
        f.close();
    }
    const rc = linux.rename(u.zstr(tmp), u.zstr(name));
    if (!u.ok(rc)) {
        _ = linux.unlink(u.zstr(tmp));
        die("Can't rename file {s} to {s} : {s}", .{ quoted(tmp), quoted(name), u.strerr(u.errno(rc)) });
    }
}

fn copy(f: u.File, t: *bulk.Text) bool {
    var i: u64 = 0;
    while (i < t.size) {
        const part = t.get(i, 1);
        if (!f.write(part)) return false;
        i += part.len;
    }
    return true;
}

const Verdict = enum { apply, swap, skip };
/// The patch looks reversed, or there already.
fn verdict(rev: bool) Verdict {
    if (o.forward) {
        tell("  Skipping patch.\n", .{});
        return .skip;
    }
    if (o.force) {
        say("  Applying it anyway.\n", .{});
        return .apply;
    }
    if (o.batch) {
        tell("{s}", .{if (rev) "  Ignoring -R.\n" else "  Assuming -R.\n"});
        return .swap;
    }
    const a = if (rev) ask("  Ignore -R? [n] ") else ask("  Assume -R? [n] ");
    if (a == 'y' or a == 'Y') return .swap;
    const b = ask("Apply anyway? [n] ");
    if (b == 'y' or b == 'Y') return .apply;
    tell("Skipping patch.\n", .{});
    return .skip;
}
fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}
fn turn(p: *Patch, rev: *bool) void {
    rev.* = !rev.*;
    for (p.hunks.items) |*h| swap(h);
}
/// Returns false if something was rejected.
fn one(p: *Patch, given: ?[]const u8) bool {
    var rev = o.reverse;
    if (rev) for (p.hunks.items) |*h| swap(h);
    // line numbers of an empty first side count from the line before
    for (p.hunks.items[0..@min(1, p.hunks.items.len)]) |*h| if (p.kind == .unified) {
        if (h.n_old == 0) h.old += 1;
        if (h.n_new == 0) h.new += 1;
    };
    const total = p.hunks.items.len;
    const r: usize = @intFromBool(rev);
    var name = given orelse choose(p, r) orelse {
        tell("can't find file to patch at input line {d}\n", .{p.line});
        tell("Perhaps you {s} -p or --strip option?\n", .{if (o.strip == null) "should have used the" else "used the wrong"});
        tell("The text leading up to this was:\n--------------------------\n", .{});
        for (text[p.header .. p.line - 1]) |l| tell("|{s}", .{l});
        tell("--------------------------\n", .{});
        if (o.force or o.batch) u.out("No file to patch.  Skipping patch.\n") else {
            _ = ask("File to patch: ");
            _ = ask("Skip this patch? [y] ");
            tell("Skipping patch.\n", .{});
        }
        if (total > 0) tell("{d} out of {d} hunk{s} ignored\n", .{ total, total, plural(total) });
        return total == 0;
    };
    var target = name;
    var note: []const u8 = "";
    if ((p.rename or p.copy) and given == null) {
        const from = p.side[r].name;
        const to = p.side[1 - r].name;
        const exists = from != null and to != null and (u.stat(from.?, false) != null or u.stat(to.?, false) != null);
        if (exists and from != null and to != null and !dangerous(from.?) and !dangerous(to.?) and inside(from.?) and inside(to.?)) {
            if (rev and p.copy) {} else {
                target = to.?;
                const what = if (p.copy) "copied" else "renamed";
                note = u.allocPrint(u.alloc, " ({s}{s} from {s})", .{ if (u.same(name, target)) "already " else "", what, quoted(from.?) }) catch "";
            }
        } else {
            tell("Cannot {s} file without two valid file names\n", .{if (p.copy) "copy" else "rename"});
            if (total > 0) tell("{d} out of {d} hunk{s} ignored\n", .{ total, total, plural(total) });
            return false;
        }
    }
    const write_to = o.output orelse target;
    if (o.output) |x| note = u.allocPrint(u.alloc, " (read from {s})", .{quoted(name)}) catch x;
    const st = u.stat(name, o.follow or given != null and p.side[1].mode & S.IFMT != S.IFLNK);
    var refuse = false;
    const link = st != null and st.?.mode & S.IFMT == S.IFLNK or st == null and p.side[1 - r].mode & S.IFMT == S.IFLNK;
    if (st) |x| {
        const wants_link = p.side[r].mode & S.IFMT == S.IFLNK;
        if (x.mode & S.IFMT != S.IFREG and !(link and wants_link)) {
            tell("File {s} is not a {s} -- refusing to patch\n", .{ quoted(name), if (wants_link) "symbolic link" else "regular file" });
            refuse = true;
        }
    }
    var data = bulk.Text{};
    const at_hand = o.merge != .no or p.kind == .ed; // these need the whole file
    if (st != null and !refuse) {
        if (link) {
            const b = u.alloc.alloc(u8, 4096) catch return false;
            const n = linux.readlink(u.zstr(name), b.ptr, b.len);
            if (u.ok(n)) data = .{ .size = n, .buf = b, .have = n };
        } else {
            const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (!u.ok(rc)) die("Can't open file {s} : {s}", .{ quoted(name), u.strerr(u.errno(rc)) });
            data = .open(@intCast(rc), if (at_hand) std.math.maxInt(usize) else bulk.budget() / 4);
            if (data.fd == @as(i32, @intCast(rc))) data.owned = true else _ = linux.close(@intCast(rc));
        }
    }

    // does the header agree with what is there?
    var skipped = refuse;
    var anyway = false;
    var no_rejects = false;
    const git_empty = p.kind == .git;
    var doubt: ?[2][]const u8 = null;
    if (p.side[r].absent == 2 and st != null and (data.size > 0 or git_empty)) {
        doubt = if (data.size == 0) .{ "empty out", "is already empty" } else .{ "create", "already exists" };
    } else if (p.side[1 - r].absent == 2 and st == null) doubt = .{ "delete", "does not exist" } else if (p.side[1 - r].absent > 0 and p.side[r].absent == 0 and st != null and data.size == 0) doubt = .{ "empty out", "is already empty" };
    if (doubt) |d| if (o.output == null and !refuse) {
        if (!(o.force and o.quiet)) tell("The next patch{s} would {s} the file {s},\nwhich {s}!", .{ if (rev) ", when reversed," else "", d[0], quoted(name), d[1] });
        switch (verdict(rev)) {
            .skip => {
                skipped = true;
                no_rejects = true;
            },
            .apply => anyway = true,
            .swap => {
                turn(p, &rev);
                anyway = true;
            },
        }
    };
    const kind_name = if (link) "symbolic link" else "file";
    if (!skipped and !p.binary and p.kind != .ed) say("{s} {s} {s}{s}\n", .{ if (o.dry) "checking" else "patching", kind_name, quoted(write_to), note });
    if (p.binary) {
        tell("File {s}: git binary diffs are not supported.\n", .{quoted(name)});
        return false;
    }
    if (skipped and total == 0) return true;

    var job = Job{ .in = .{ .text = data, .most = bulk.budget() / 64 } };
    job.in.index();
    if (at_hand) job.all = splitLines(data.slice(0, @intCast(data.size)));
    data = job.in.text;
    job.back = job.in;
    if (data.fd >= 0) {
        // each with a window of its own
        job.in.text.buf = &.{};
        job.in.text.have = 0;
        job.back.text = job.in.text;
    }
    var rejected = u.Vec(u8).init(u.alloc);
    var failed: usize = 0;
    var mismatch = false;
    var conflicts = false;
    const reject_kind = if (o.reject_kind != .none) o.reject_kind else if (p.kind == .unified) Kind.unified else .context;
    if (p.kind == .ed) edit(&job);
    for (p.hunks.items, 1..) |*h, i| {
        var where: usize = 0;
        var fuzz: usize = 0;
        if (!skipped and o.merge != .no) {
            where = job.locate(h, 0);
            if (where == 0 or job.in_offset != 0) mismatch = true;
            if (where == 0) {
                if (!job.merge(h, i)) conflicts = true;
                continue;
            }
        } else if (!skipped) {
            var pre: usize = 0;
            while (pre < h.lines.len and h.lines[pre].tag == ' ') pre += 1;
            var suf: usize = 0;
            while (suf < h.lines.len and h.lines[h.lines.len - 1 - suf].tag == ' ') suf += 1;
            const most = @min(o.fuzz, @max(pre, suf));
            while (true) {
                where = job.locate(h, fuzz);
                // a new file has to be empty before
                if (h.n_old == 0 and h.old <= 1 and p.side[@intFromBool(rev)].absent == 2 and job.in.count > 0) where = 0;
                if (where == 0 or fuzz > 0 or job.in_offset != 0) mismatch = true;
                if (i == 1 and where == 0 and !o.force and !anyway and rev == o.reverse) {
                    swap(h);
                    const saved = job.in_offset;
                    where = job.locate(h, fuzz);
                    const refused = h.n_old == 0 and h.old <= 1 and p.side[1 - @as(usize, @intFromBool(rev))].absent == 2 and job.in.count > 0;
                    swap(h);
                    if (where != 0) {
                        tell("{s} patch detected!", .{if (rev) "Unreversed" else "Reversed (or previously applied)"});
                        switch (verdict(rev)) {
                            .swap => {
                                turn(p, &rev);
                                if (refused) where = 0;
                                break;
                            },
                            .apply => {
                                anyway = true;
                                where = 0;
                                job.in_offset = saved;
                                fuzz -%= 1;
                            },
                            .skip => {
                                skipped = true;
                                where = 0;
                                job.in_offset = saved;
                            },
                        }
                    }
                }
                if (where != 0 or skipped) break;
                fuzz +%= 1;
                if (fuzz > most) break;
            }
        }
        const shown = if (where != 0) off(where, job.out_offset) else off(h.old, job.out_offset);
        if (where != 0) {
            job.apply(h, where);
            if (o.merge == .no and (fuzz > 0 or job.in_offset != 0)) {
                say("Hunk #{d} succeeded at {d}", .{ i, shown });
                if (fuzz > 0) say(" with fuzz {d}", .{fuzz});
                if (job.in_offset != 0) say(" (offset {d} line{s})", .{ job.in_offset, if (job.in_offset == 1) "" else "s" });
                say(".\n", .{});
            }
        } else {
            failed += 1;
            const ends = h.lines.len > 0 and job.in.count > 0 and std.mem.endsWith(u8, h.lines[0].text, "\r\n") != std.mem.endsWith(u8, job.in.get(0), "\r\n");
            if (!skipped) say("Hunk #{d} FAILED at {d}{s}.\n", .{ i, shown, if (ends) " (different line endings)" else "" });
            if (reject_kind == .unified) rejectUnified(&rejected, h, job.out_offset) else rejectContext(&rejected, h, job.out_offset);
        }
    }
    if (p.bad) |b| if (b >= text.len) die("unexpected end of file in patch", .{}) else die("malformed patch at line {d}: {s}\n", .{ b + 1, lineAt(b) });
    job.copyTo(job.in.count);
    var result = job.out.text();
    var good = failed == 0 and !conflicts;

    // write the result
    const side = &p.side[1 - @as(usize, @intFromBool(rev))];
    if (!skipped and !o.dry) {
        if (o.output) |x| {
            if (out_fd == null) {
                const rc = if (u.same(x, "-")) linux.dup(1) else u.open(u.zstr(x), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o666);
                if (!u.ok(rc)) die("Can't create file {s} : {s}", .{ quoted(x), u.strerr(u.errno(rc)) });
                out_fd = @intCast(rc);
            }
            u.flush();
            _ = copy(.{ .fd = out_fd.? }, &result);
        } else {
            const vanish = result.size == 0 and (side.absent == 2 or o.remove_empty and good);
            if (side.absent == 2 and result.size > 0) {
                say("Not deleting file {s} as content differs from patch\n", .{quoted(target)});
                good = false;
            }
            const changed = failed < total or total == 0;
            if (st == null and !changed) {
                if (o.backup or o.backup_mismatch and mismatch) say("Cannot stat file {s}, skipping backup\n", .{quoted(target)});
            } else if ((o.backup or o.backup_mismatch and mismatch) and !backed.contains(target)) {
                const b = backupName(target);
                makeDirs(b);
                if (u.stat(target, false)) |old| {
                    _ = linux.unlink(u.zstr(b));
                    if (!u.ok(linux.linkat(linux.AT.FDCWD, u.zstr(target), linux.AT.FDCWD, u.zstr(b), 0))) {
                        var other = if (u.same(target, name)) data else bulk.Text.openNamed(target, 1 << 20) orelse bulk.Text{};
                        store(b, &other, old.mode & 0o7777, old, false);
                        _ = u.setTimes(b, old, false);
                    }
                } else {
                    var none = bulk.Text{};
                    store(b, &none, 0o644, null, false);
                }
                if (p.rename and st != null and !u.same(target, name)) {
                    store(backupName(name), &data, st.?.mode & 0o7777, st, false);
                    _ = u.setTimes(backupName(name), st.?, false);
                }
                backed.put(target, {}) catch {};
            }
            if (vanish and st != null) {
                _ = linux.unlink(u.zstr(target));
                removeDirs(target);
            } else if (changed) {
                var mask = u.umask(0);
                _ = u.umask(mask);
                mask = 0o666 & ~mask;
                var perms = if (st) |x| x.mode & 0o7777 else mask;
                if (side.mode & S.IFMT == S.IFREG and side.mode != 0 and (st == null or p.side[1 - @as(usize, @intFromBool(rev)) ^ 1].mode != side.mode or true)) {
                    const x = side.mode & 0o111;
                    if (st == null) perms = mask | (if (x != 0) (mask & 0o444) >> 2 else 0) else if (p.side[@intFromBool(rev)].mode != side.mode) perms = side.mode & 0o777;
                }
                makeDirs(target);
                store(target, &result, perms, st, side.mode & S.IFMT == S.IFLNK or link and side.mode == 0);
                if (o.set_time or o.set_utc) if (side.time) |t| {
                    const before = p.side[@intFromBool(rev)].time;
                    if (!o.force and st != null and before != null and (before.?.sec != st.?.mtime or before.?.nsec != st.?.mtime_nsec)) {
                        say("Not setting time of file {s} (time mismatch)\n", .{quoted(target)});
                    } else if (mismatch and !o.force) {
                        say("Not setting time of file {s} (contents mismatch)\n", .{quoted(target)});
                    } else {
                        var x = u.stat(target, false).?;
                        x.mtime = t.sec;
                        x.mtime_nsec = @intCast(t.nsec);
                        x.atime = x.mtime;
                        x.atime_nsec = x.mtime_nsec;
                        _ = u.setTimes(target, x, false);
                    }
                };
            }
            if (p.rename and good and !u.same(target, name)) {
                _ = linux.unlink(u.zstr(name));
                removeDirs(name);
            }
        }
    }
    name = write_to;
    if (failed > 0) {
        tell("{d} out of {d} hunk{s} {s}", .{ failed, total, plural(total), if (skipped) "ignored" else "FAILED" });
        const reject = o.rejects orelse (u.allocPrint(u.alloc, "{s}.rej", .{name}) catch "");
        if (!o.dry and !no_rejects and !u.same(reject, "-")) {
            tell(" -- saving rejects to file {s}", .{quoted(reject)});
            var all = u.Vec(u8).init(u.alloc);
            if (p.side[0].raw != null) for (p.side, 0..) |x, k| {
                all.pushSlice(if (reject_kind == .unified) (if (k == 0) "--- " else "+++ ") else if (k == 0) "*** " else "--- ");
                const y = if (rev) p.side[1 - k] else x;
                all.pushSlice(y.name orelse "/dev/null");
                if (y.name != null) if (y.raw) |raw| if (std.mem.indexOfScalar(u8, raw, '\t')) |i| all.pushSlice(raw[i..]);
                all.push('\n');
            };
            all.pushSlice(rejected.items);
            makeDirs(reject);
            const f = u.File.open(reject, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = o.rejects == null or !reject_open, .APPEND = o.rejects != null and reject_open }, 0o666) orelse die("Can't create file {s}", .{quoted(reject)});
            reject_open = true;
            _ = f.write(all.items);
            f.close();
        }
        tell("\n", .{});
        good = false;
    }
    return good;
}
var reject_open = false;
fn splitLines(data: []const u8) [][]const u8 {
    var v = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    while (i < data.len) {
        const e = if (std.mem.indexOfScalarPos(u8, data, i, '\n')) |x| x + 1 else data.len;
        v.push(data[i..e]);
        i = e;
    }
    return v.items;
}

pub fn run(args: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "strip", .key = 'p', .arg = .req },
        .{ .name = "input", .key = 'i', .arg = .req },
        .{ .name = "directory", .key = 'd', .arg = .req },
        .{ .name = "reverse", .key = 'R' },
        .{ .name = "forward", .key = 'N' },
        .{ .name = "fuzz", .key = 'F', .arg = .req },
        .{ .name = "ignore-whitespace", .key = 'l' },
        .{ .name = "force", .key = 'f' },
        .{ .name = "batch", .key = 't' },
        .{ .name = "context", .key = 'c' },
        .{ .name = "normal", .key = 'n' },
        .{ .name = "unified", .key = 'u' },
        .{ .name = "ed", .key = 'e' },
        .{ .name = "output", .key = 'o', .arg = .req },
        .{ .name = "reject-file", .key = 'r', .arg = .req },
        .{ .name = "reject-format", .key = 128, .arg = .req },
        .{ .name = "remove-empty-files", .key = 'E' },
        .{ .name = "set-time", .key = 'T' },
        .{ .name = "set-utc", .key = 'Z' },
        .{ .name = "backup", .key = 'b' },
        .{ .name = "backup-if-mismatch", .key = 129 },
        .{ .name = "no-backup-if-mismatch", .key = 130 },
        .{ .name = "version-control", .key = 'V', .arg = .req },
        .{ .name = "prefix", .key = 'B', .arg = .req },
        .{ .name = "basename-prefix", .key = 'Y', .arg = .req },
        .{ .name = "suffix", .key = 'z', .arg = .req },
        .{ .name = "dry-run", .key = 131 },
        .{ .name = "follow-symlinks", .key = 132 },
        .{ .name = "binary", .key = 133 },
        .{ .name = "posix", .key = 134 },
        .{ .name = "quiet", .key = 's' },
        .{ .name = "silent", .key = 's' },
        .{ .name = "verbose", .key = 135 },
        .{ .name = "get", .key = 'g', .arg = .req },
        .{ .name = "read-only", .key = 136, .arg = .req },
        .{ .name = "quoting-style", .key = 136, .arg = .req },
        .{ .name = "ifdef", .key = 'D', .arg = .req },
        .{ .name = "merge", .key = 137, .arg = .opt },
        .{ .key = 'v' },
    } ++ g.help_version;
    var p = g.Parser.init("patch", args, &opts);
    var from: ?[]const u8 = null;
    var dir: ?[]const u8 = null;
    while (p.next() catch return 2) |it| {
        if (g.common("patch", it.key, usage)) |rc| return rc;
        const v = it.val orelse "";
        switch (it.key) {
            'p' => o.strip = std.fmt.parseInt(usize, v, 10) catch die("strip count {s} is not a number", .{v}),
            'i' => from = v,
            'd' => dir = v,
            'R' => o.reverse = true,
            'N' => o.forward = true,
            'F' => o.fuzz = std.fmt.parseInt(usize, v, 10) catch die("fuzz factor {s} is not a number", .{v}),
            'l' => o.loose = true,
            'f' => o.force = true,
            't' => o.batch = true,
            'c' => o.kind = .context,
            'n' => o.kind = .normal,
            'u' => o.kind = .unified,
            'e' => o.kind = .ed,
            'o' => o.output = v,
            'r' => o.rejects = v,
            128 => o.reject_kind = if (u.same(v, "context")) .context else if (u.same(v, "unified")) .unified else die("invalid argument '{s}' for '--reject-format'", .{v}),
            'E' => o.remove_empty = true,
            'T' => o.set_time = true,
            'Z' => o.set_utc = true,
            'b' => o.backup = true,
            129 => o.backup_mismatch = true,
            130 => o.backup_mismatch = false,
            'V' => {
                o.method = if (u.same(v, "simple") or u.same(v, "never")) .simple else if (u.same(v, "numbered") or u.same(v, "t")) .numbered else .existing;
            },
            'B' => o.prefix = v,
            'Y' => o.base_prefix = v,
            'z' => o.suffix = v,
            131 => o.dry = true,
            132 => o.follow = true,
            133 => o.binary = true,
            134 => o.backup_mismatch = false,
            's' => o.quiet = true,
            135 => o.verbose = true,
            'D' => o.ifdef = v,
            137 => {
                o.merge = if (v.len == 0) .merge else std.meta.stringToEnum(@TypeOf(o.merge), v) orelse .no;
                if (o.merge == .no) {
                    u.err("patch: Try 'patch --help' for more information.\n");
                    return 2;
                }
                o.forward = true;
            },
            'v' => {
                u.out("patch (cmdbox)\n");
                return 0;
            },
            else => {},
        }
    }
    to_err = o.output != null and u.same(o.output.?, "-");
    const names = p.operands.items;
    if (names.len > 2) {
        u.errf("patch: {s}: extra operand\npatch: Try 'patch --help' for more information.\n", .{names[2]});
        return 2;
    }
    if (o.set_utc) datetime.setUtc();
    if (from == null and names.len == 2) from = names[1];
    if (dir) |d| if (from == null or !u.same(from.?, "-")) {
        const rc = linux.chdir(u.zstr(d));
        if (!u.ok(rc)) die("Can't change to directory {s} : {s}", .{ quoted(d), u.strerr(u.errno(rc)) });
    };
    const data = if (from == null or u.same(from.?, "-")) input.readFd(0) orelse return 2 else input.readFile(from.?, false) orelse die("Can't open patch file {s} : No such file or directory", .{quoted(from.?)});
    text = splitLines(data);
    const given: ?[]const u8 = if (names.len > 0 and !u.same(names[0], "-")) names[0] else null;
    var status: u8 = 0;
    var seen = false;
    while (next()) |x| {
        var one_patch = x;
        seen = true;
        if (!one(&one_patch, given)) status = 1;
        if (given != null and false) break;
    }
    if (!seen and data.len > 0) die("Only garbage was found in the patch input.", .{});
    return status;
}
