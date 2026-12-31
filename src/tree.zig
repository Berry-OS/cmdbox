// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// tree - show directories as a tree
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const color = @import("color.zig");
const term = @import("term.zig");
const datetime = @import("datetime.zig");
const linux = std.os.linux;
const ignore = @import("ignore.zig");

const Options = struct {
    all: bool = false,
    dirs_only: bool = false,
    full: bool = false,
    no_indent: bool = false,
    follow: bool = false,
    level: usize = std.math.maxInt(usize),
    perms: bool = false,
    user: bool = false,
    group: bool = false,
    size: bool = false,
    human: bool = false,
    date: bool = false,
    classify: bool = false,
    quote: bool = false,
    raw: bool = false,
    colors: bool = false,
    json: bool = false,
    ascii: bool = false,
    report: bool = true,
    dirs_first: bool = false,
    files_first: bool = false,
    inodes: bool = false,
    device: bool = false,
    ctime: bool = false,
    usage: bool = false, // --du
    time_format: ?[]const u8 = null,
    git: bool = false,
    git_files: u.Vec([]const u8) = .init(u.alloc),
    match_dirs: bool = false,
    meta_first: bool = false,
    one_fs: bool = false,
    xml: bool = false,
    reverse: bool = false,
    prune: bool = false,
    ignore_case: bool = false,
    file_limit: usize = 0,
    sort: enum { name, time, ctime, size, version, none } = .name,
    want: u.Vec([]const u8),
    avoid: u.Vec([]const u8),
};
var o: Options = undefined;
var dirs: usize = 0;
var files: usize = 0;
var failed = false;
var grand: u64 = 0;
var base: []const u8 = "";
var rules = std.StringHashMap(?ignore.Rules).init(u.alloc);

pub fn run(args_in: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .key = 'a' },                     .{ .key = 'd' },                              .{ .key = 'l' },                      .{ .key = 'f' },
        .{ .key = 'L', .arg = .req },        .{ .key = 'P', .arg = .req },                 .{ .key = 'I', .arg = .req },         .{ .key = 'p' },
        .{ .key = 'u' },                     .{ .key = 'g' },                              .{ .key = 's' },                      .{ .key = 'h' },
        .{ .key = 'D' },                     .{ .key = 'F' },                              .{ .key = 'Q' },                      .{ .key = 'N' },
        .{ .key = 't' },                     .{ .key = 'v' },                              .{ .key = 'U' },                      .{ .key = 'r' },
        .{ .key = 'i' },                     .{ .key = 'C' },                              .{ .key = 'n' },                      .{ .key = 'A' },
        .{ .key = 'S' },                     .{ .key = 'J' },                              .{ .key = 'x' },                      .{ .key = 'q' },
        .{ .key = 'o', .arg = .req },        .{ .name = "ignore-case", .key = 129 },       .{ .name = "prune", .key = 130 },     .{ .name = "filelimit", .key = 131, .arg = .req },
        .{ .name = "noreport", .key = 132 }, .{ .name = "sort", .key = 133, .arg = .req }, .{ .name = "dirsfirst", .key = 134 }, .{ .name = "charset", .key = 135, .arg = .req },
        .{ .name = "si", .key = 'h' },
        .{ .key = 'c' },
        .{ .key = 'X' },
        .{ .key = 'R' },
        .{ .name = "inodes", .key = 136 },
        .{ .name = "device", .key = 137 },
        .{ .name = "du", .key = 138 },
        .{ .name = "timefmt", .key = 139, .arg = .req },
        .{ .name = "gitignore", .key = 140 },
        .{ .name = "gitfile", .key = 141, .arg = .req },
        .{ .name = "matchdirs", .key = 142 },
        .{ .name = "metafirst", .key = 143 },
        .{ .name = "filesfirst", .key = 144 },
    } ++ g.help_version;
    o = .{ .want = .init(u.alloc), .avoid = .init(u.alloc) };
    o.colors = u.getEnv("NO_COLOR") == null and u.getEnv("LS_COLORS") != null and u.isTty(1);
    o.ascii = !u.utf8Locale();
    var p = g.Parser.init("tree", args_in, &opts);
    while (p.next() catch return 1) |it| {
        if (g.commonText("tree", it.key)) |rc| return rc;
        switch (it.key) {
            'a' => o.all = true,
            'd' => o.dirs_only = true,
            'l' => o.follow = true,
            'f' => o.full = true,
            'L' => o.level = @intCast(@max(0, u.toInt(it.val.?) orelse 0)),
            'P' => patterns(&o.want, it.val.?),
            'I' => patterns(&o.avoid, it.val.?),
            'p' => o.perms = true,
            'u' => o.user = true,
            'g' => o.group = true,
            's' => o.size = true,
            'h' => {
                o.size = true;
                o.human = true;
            },
            'D' => o.date = true,
            'F' => o.classify = true,
            'Q' => o.quote = true,
            't' => o.sort = .time,
            'v' => o.sort = .version,
            'U' => o.sort = .none,
            'r' => o.reverse = true,
            'i' => o.no_indent = true,
            'C' => o.colors = true,
            'n' => o.colors = false,
            'A' => o.ascii = true,
            'S' => o.ascii = false,
            'J' => o.json = true,
            'o' => {
                const f = u.File.open(it.val.?, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666) orelse {
                    u.errf("tree: invalid filename '{s}'\n", .{it.val.?});
                    return 1;
                };
                _ = linux.dup2(f.fd, 1);
            },
            129 => o.ignore_case = true,
            130 => o.prune = true,
            131 => o.file_limit = @intCast(@max(0, u.toInt(it.val.?) orelse 0)),
            132 => o.report = false,
            133 => o.sort = if (u.same(it.val.?, "ctime")) .ctime else if (u.same(it.val.?, "mtime")) .time else if (u.same(it.val.?, "size")) .size else if (u.same(it.val.?, "version")) .version else if (u.same(it.val.?, "none")) .none else if (u.same(it.val.?, "name")) .name else {
                u.errf("tree: sort type '{s}' not valid, should be one of: name,version,size,mtime,ctime,none\n", .{it.val.?});
                return 1;
            },
            134 => o.dirs_first = true,
            'c' => {
                o.sort = .ctime;
                o.ctime = true;
            },
            'x' => o.one_fs = true,
            'X' => o.xml = true,
            136 => o.inodes = true,
            137 => o.device = true,
            138 => {
                o.usage = true;
                o.size = true;
            },
            139 => {
                o.time_format = it.val.?;
                o.date = true;
            },
            140 => o.git = true,
            141 => {
                o.git = true;
                o.git_files.push(it.val.?);
            },
            142 => o.match_dirs = true,
            143 => o.meta_first = true,
            144 => o.files_first = true,
            135 => o.ascii = !std.ascii.startsWithIgnoreCase(it.val.?, "utf"),
            else => {},
        }
    }
    if (o.level == 0) {
        u.err("tree: Invalid level, must be greater than 0.\n");
        return 1;
    }
    if (p.operands.items.len == 0) p.operands.push(".");
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    if (o.json) u.out("[\n");
    if (o.xml) u.outf("<?xml version=\"1.0\"{s}?>\n<tree>\n", .{if (u.utf8Locale()) " encoding=\"UTF-8\"" else ""});
    var sizes: u64 = 0;
    for (p.operands.items, 0..) |root, k| {
        var st = u.stat(root, true);
        base = std.mem.trimEnd(u8, root, "/");
        if (o.usage and st != null) {
            st.?.size = total(root, st.?, 1);
            grand += st.?.size;
        }
        const is_dir = st != null and st.?.mode & linux.S.IFMT == linux.S.IFDIR;
        if (is_dir) dirs += 1 else if (st == null or o.json or o.xml) failed = true;
        if (st != null and !is_dir) files += 1;
        if (o.json) {
            if (k > 0) u.out(",\n");
            u.out("  {\"type\":\"directory\",\"name\":");
            quoted(root);
            if (!is_dir) {
                u.out(",\"error\":\"opening dir\"}");
                continue;
            }
            jsonInfo(st.?);
            u.out(",\"contents\":[");
            const any = walk(root, "", 1, 0, null, &sizes);
            u.out(if (any) "\n  ]}" else "\n  ]}");
            continue;
        }
        if (o.xml) {
            if (!is_dir) {
                u.outf("  <directory name=\"{s}\"><error>opening dir</error></directory>\n", .{escaped(root)});
                continue;
            }
            u.outf("  <directory name=\"{s}\"", .{escaped(root)});
            xmlInfo(st.?);
            u.out(">\n");
            _ = walk(root, "  ", 1, 0, null, &sizes);
            u.out("  </directory>\n");
            continue;
        }
        if (st) |s| info(s);
        name(root, root, st, st);
        if (!is_dir) {
            u.out("  [error opening dir]\n");
            continue;
        }
        u.out("\n");
        _ = walk(root, "", 1, 0, null, &sizes);
    }
    if (o.json) {
        if (o.report) {
            u.out("\n,\n  {\"type\":\"report\"");
            if (o.usage) u.outf(",\"size\":{d}", .{grand});
            u.outf(",\"directories\":{d}", .{dirs});
            if (!o.dirs_only) u.outf(",\"files\":{d}", .{files});
            u.out("}");
        }
        u.out("\n]\n");
    } else if (o.xml) {
        if (o.report) {
            u.out("  <report>\n");
            if (o.usage) u.outf("    <size>{d}</size>\n", .{grand});
            u.outf("    <directories>{d}</directories>\n", .{dirs});
            if (!o.dirs_only) u.outf("    <files>{d}</files>\n", .{files});
            u.out("  </report>\n");
        }
        u.out("</tree>\n");
    } else if (o.report) {
        u.out("\n");
        if (o.usage) {
            var b: [24]u8 = undefined;
            if (o.human) u.outf(" {s:>5} used in ", .{human(grand, &b)}) else u.outf(" {d:>11} bytes used in ", .{grand});
        }
        u.outf("{d} director{s}", .{ dirs, if (dirs == 1) "y" else "ies" });
        if (!o.dirs_only) u.outf(", {d} file{s}", .{ files, if (files == 1) "" else "s" });
        u.out("\n");
    }
    return if (failed) 2 else 0;
}
/// The rules of the .gitignore in a directory.
fn rulesOf(dir: []const u8) ?ignore.Rules {
    if (rules.get(dir)) |x| return x;
    var x: ?ignore.Rules = null;
    const file = u.joinPath(dir, ".gitignore");
    if (u.stat(file, true) != null) {
        x = ignore.Rules.init(u.alloc, dir, false);
        _ = x.?.addFile(file, file);
    }
    rules.put(u.alloc.dupe(u8, dir) catch return x, x) catch {};
    return x;
}
fn ignored(path: []const u8, is_dir: bool) bool {
    if (!o.git and o.git_files.items.len == 0) return false;
    var dir = u.dirname(path);
    if (o.git) while (true) : (dir = u.dirname(dir)) {
        if (rulesOf(dir)) |x| switch (x.verdict(path, is_dir)) {
            .none => {},
            else => |v| return v == .ignore,
        };
        if (dir.len <= base.len or std.mem.indexOfScalar(u8, dir, '/') == null) break;
    };
    for (o.git_files.items) |f| {
        const e = rules.get(f) orelse e: {
            var x = ignore.Rules.init(u.alloc, base, false);
            _ = x.addFile(f, f);
            rules.put(f, x) catch {};
            break :e x;
        };
        if (e.?.verdict(path, is_dir) == .ignore) return true;
    }
    return false;
}
/// --matchdirs: below a directory that matches -P everything is shown.
fn inMatch(path: []const u8) bool {
    if (!o.match_dirs or path.len <= base.len) return false;
    return matches(o.want.items, u.basename(path), true);
}
/// The size of a directory with what is shown in it (--du).
fn total(path: []const u8, st: u.Stat, level: usize) u64 {
    var sum: u64 = st.size;
    const list = read(path) orelse return sum;
    for (list) |e| {
        const s = e.st orelse continue;
        sum += if (e.dir and !e.link) total(e.path, s, level + 1) else s.size;
    }
    return sum;
}
/// As the C library has it.
fn devNumber(dev: u64) u64 {
    const major = dev >> 32;
    const minor = dev & 0xffffffff;
    return minor & 0xff | (major & 0xfff) << 8 | (minor & ~@as(u64, 0xff)) << 12;
}
fn escaped(text: []const u8) []const u8 {
    var b = u.Vec(u8).init(u.alloc);
    for (text) |ch| switch (ch) {
        '<' => b.pushSlice("&lt;"),
        '>' => b.pushSlice("&gt;"),
        '&' => b.pushSlice("&amp;"),
        '"' => b.pushSlice("&quot;"),
        else => b.push(ch),
    };
    return b.items;
}
fn xmlInfo(st: u.Stat) void {
    if (o.inodes) u.outf(" inode=\"{d}\"", .{st.ino});
    if (o.device) u.outf(" dev=\"{d}\"", .{devNumber(st.dev)});
    if (o.perms) u.outf(" mode=\"{o:0>4}\" prot=\"{s}\"", .{ st.mode & 0o7777, modeText(st.mode) });
    if (o.user) u.outf(" user=\"{s}\"", .{idName(st.uid, false)});
    if (o.group) u.outf(" group=\"{s}\"", .{idName(st.gid, true)});
    if (o.size) u.outf(" size=\"{d}\"", .{st.size});
    if (o.date) u.outf(" time=\"{s}\"", .{escaped(date(st))});
}
fn patterns(list: *u.Vec([]const u8), text: []const u8) void {
    var it = std.mem.splitScalar(u8, text, '|');
    while (it.next()) |x| list.push(x);
}
fn matches(list: []const []const u8, text: []const u8, is_dir: bool) bool {
    for (list) |x| {
        const dir_only = std.mem.endsWith(u8, x, "/");
        if (dir_only and !is_dir) continue;
        var pat = if (dir_only) x[0 .. x.len - 1] else x;
        var t = text;
        if (o.ignore_case) {
            pat = std.ascii.allocLowerString(u.alloc, pat) catch pat;
            t = std.ascii.allocLowerString(u.alloc, t) catch t;
        }
        if (u.matchPat(pat, t)) return true;
    }
    return false;
}
const Entry = struct { name: []const u8, path: []const u8, st: ?u.Stat, target: ?u.Stat, dir: bool, link: bool, to_dir: bool };
fn less(_: void, a: Entry, b: Entry) bool {
    if (o.dirs_first and a.to_dir != b.to_dir) return a.to_dir;
    if (o.files_first and a.to_dir != b.to_dir) return b.to_dir;
    var order: std.math.Order = switch (o.sort) {
        .none => return false,
        .name => .eq,
        .version => u.fileverCmp(a.name, b.name),
        .time => if (a.st == null or b.st == null) .eq else if (a.st.?.mtime == b.st.?.mtime) .eq else std.math.order(a.st.?.mtime, b.st.?.mtime),
        .ctime => if (a.st == null or b.st == null) .eq else if (a.st.?.ctime == b.st.?.ctime) .eq else std.math.order(a.st.?.ctime, b.st.?.ctime),
        .size => if (a.st == null or b.st == null) .eq else std.math.order(b.st.?.size, a.st.?.size),
    };
    if (order == .eq) order = std.mem.order(u8, a.name, b.name);
    return if (o.reverse) order == .gt else order == .lt;
}
fn read(path: []const u8) ?[]Entry {
    var raw = u.Vec(u.DirEnt).init(u.alloc);
    if (!u.listDirRaw(path, &raw)) return null;
    var list = u.Vec(Entry).init(u.alloc);
    const inside = inMatch(path);
    for (raw.items) |e| {
        if (!o.all and e.name[0] == '.') continue;
        const full = u.joinPath(path, e.name);
        const st = u.stat(full, false);
        const link = st != null and st.?.mode & linux.S.IFMT == linux.S.IFLNK;
        const target = if (link) u.stat(full, true) else st;
        const is_dir = target != null and target.?.mode & linux.S.IFMT == linux.S.IFDIR and (!link or o.follow or o.dirs_only);
        if (o.dirs_only and !is_dir) continue;
        if (matches(o.avoid.items, e.name, is_dir)) continue;
        if (o.want.items.len > 0 and !is_dir and !inside and !matches(o.want.items, e.name, is_dir)) continue;
        if (ignored(full, is_dir)) continue;
        list.push(.{ .name = e.name, .path = full, .st = st, .target = target, .dir = is_dir, .link = link, .to_dir = target != null and target.?.mode & linux.S.IFMT == linux.S.IFDIR });
    }
    u.sort(Entry, list.items, {}, less);
    return list.items;
}
/// Would anything be shown below `path`? (--prune)
fn empty(path: []const u8, level: usize) bool {
    const list = read(path) orelse return true;
    for (list) |e| if (!e.dir or e.link or o.match_dirs and matches(o.want.items, e.name, true) or level + 1 <= o.level and !empty(e.path, level + 1)) return false;
    return true;
}
const Above = struct { dev: u64, ino: u64, up: ?*const Above };
fn walk(path: []const u8, indent: []const u8, level: usize, _: usize, above: ?*const Above, sizes: *u64) bool {
    const here = u.stat(path, true) orelse return false;
    const me = Above{ .dev = here.dev, .ino = here.ino, .up = above };
    const all = read(path) orelse {
        failed = true;
        return false;
    };
    var list = u.Vec(Entry).init(u.alloc);
    for (all) |e| if (!o.prune or !e.dir or e.link or o.match_dirs and matches(o.want.items, e.name, true) or !empty(e.path, level)) list.push(e);
    for (list.items, 0..) |e, i| {
        const last = i + 1 == list.items.len;
        if (e.to_dir) dirs += 1 else files += 1; // as tree 2.2 counts
        var st = e.st orelse std.mem.zeroes(u.Stat);
        if (o.usage and e.dir and !e.link) st.size = total(e.path, st, level + 1);
        sizes.* += st.size;
        var enter = e.dir and level < o.level and (!e.link or o.follow);
        var note: []const u8 = "";
        if (enter and o.one_fs and e.target.?.dev != here.dev) enter = false;
        if (enter and e.link) {
            var up: ?*const Above = &me;
            while (up) |x| : (up = x.up) if (x.dev == e.target.?.dev and x.ino == e.target.?.ino) {
                enter = false;
                note = "  [recursive, not followed]";
            };
        }
        if (enter and o.file_limit > 0) if (read(e.path)) |sub| if (sub.len > o.file_limit) {
            enter = false;
            note = u.allocPrint(u.alloc, "  [{d} entries exceeds filelimit, not opening dir]", .{sub.len}) catch "";
        };
        if (enter and !u.ok(linux.access(u.zstr(e.path), 4))) {
            enter = false;
            failed = true;
            note = "  [error opening dir]";
        }
        if (o.json) {
            u.out(if (i > 0) ",\n    " else "\n    ");
            u.out(indent);
            u.outf("{{\"type\":\"{s}\",\"name\":", .{kindName(st.mode, e.dir and !e.link)});
            quoted(if (o.full) e.path else e.name);
            if (e.link) {
                u.out(",\"target\":");
                quoted(linkText(e.path));
            }
            jsonInfo(st);
            if (e.dir) {
                u.out(",\"contents\":[");
                if (enter and walk(e.path, std.mem.concat(u.alloc, u8, &.{ indent, "  " }) catch "", level + 1, 0, &me, sizes)) {
                    u.out("\n    ");
                    u.out(indent);
                }
                u.out("]");
            }
            u.out("}");
            continue;
        }
        if (o.xml) {
            const kind = kindName(st.mode, e.dir and !e.link);
            u.outf("  {s}<{s} name=\"{s}\"", .{ indent, kind, escaped(if (o.full) e.path else e.name) });
            if (e.link) u.outf(" target=\"{s}\"", .{escaped(linkText(e.path))});
            xmlInfo(st);
            u.out(">");
            if (e.dir) {
                const some = if (enter) read(e.path) else null;
                if (some != null and some.?.len > 0) {
                    u.out("\n");
                    _ = walk(e.path, std.mem.concat(u.alloc, u8, &.{ indent, "  " }) catch "", level + 1, 0, &me, sizes);
                    u.outf("  {s}", .{indent});
                }
            }
            u.outf("</{s}>\n", .{kind});
            continue;
        }
        if (o.meta_first) info(st);
        if (!o.no_indent) {
            u.out(indent);
            u.out(if (o.ascii) (if (last) "`-- " else "|-- ") else if (last) "└── " else "├── ");
        }
        if (!o.meta_first) info(st);
        name(if (o.full) e.path else e.name, e.path, e.st, e.target);
        if (e.link) {
            u.out(" -> ");
            const to = linkText(e.path);
            const code = if (o.colors and e.target != null) color.lsCode(e.path, to, e.target.?) else null;
            paint(code, to);
        }
        u.out(note);
        u.out("\n");
        if (enter) _ = walk(e.path, if (o.no_indent) "" else std.mem.concat(u.alloc, u8, &.{ indent, if (last) "    " else if (o.ascii) "|   " else "│\u{a0}\u{a0} " }) catch "", level + 1, 0, &me, sizes);
    }
    return list.items.len > 0;
}
fn linkText(path: []const u8) []const u8 {
    var buf: [u.PATH_MAX]u8 = undefined;
    const rc = linux.readlink(u.zstr(path), &buf, buf.len);
    return if (u.ok(rc)) u.alloc.dupe(u8, buf[0..rc]) catch "" else "";
}
fn paint(code: ?[]const u8, text: []const u8) void {
    const on = if (code) |x| x.len > 0 else false;
    if (on) u.outf("\x1b[{s}m", .{code.?});
    if (o.quote) quoted(text) else plain(text);
    if (on) u.out("\x1b[0m");
}
fn plain(text: []const u8) void {
    const tty = u.isTty(1);
    for (text) |ch| if (tty and (ch < 32 or ch == 127)) u.out("?") else u.out(&.{ch});
}
fn quoted(text: []const u8) void {
    var b = u.Vec(u8).init(u.alloc);
    term.json(&b, text);
    u.out(b.items);
}
fn name(shown: []const u8, path: []const u8, st: ?u.Stat, target: ?u.Stat) void {
    const code = if (o.colors and st != null) color.lsCode(path, u.basename(shown), st.?) else null;
    paint(code, shown);
    _ = target;
    if (o.classify) if (st) |s| u.out(switch (s.mode & linux.S.IFMT) {
        linux.S.IFDIR => if (std.mem.endsWith(u8, shown, "/")) "" else "/",
        linux.S.IFIFO => "|",
        linux.S.IFSOCK => "=",
        linux.S.IFREG => if (s.mode & 0o111 != 0) "*" else "",
        else => "",
    });
}
fn kindName(mode: u32, dir: bool) []const u8 {
    if (dir) return "directory";
    return switch (mode & linux.S.IFMT) {
        linux.S.IFLNK => "link",
        linux.S.IFIFO => "fifo",
        linux.S.IFSOCK => "socket",
        linux.S.IFBLK => "block",
        linux.S.IFCHR => "char",
        else => "file",
    };
}
pub fn modeText(mode: u32) [10]u8 {
    var t = "----------".*;
    t[0] = switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => 'd',
        linux.S.IFLNK => 'l',
        linux.S.IFIFO => 'p',
        linux.S.IFSOCK => 's',
        linux.S.IFBLK => 'b',
        linux.S.IFCHR => 'c',
        else => '-',
    };
    for (0..9) |i| if (mode >> @intCast(8 - i) & 1 != 0) {
        t[i + 1] = "rwxrwxrwx"[i];
    };
    if (mode & 0o4000 != 0) t[3] = if (t[3] == 'x') 's' else 'S';
    if (mode & 0o2000 != 0) t[6] = if (t[6] == 'x') 's' else 'S';
    if (mode & 0o1000 != 0) t[9] = if (t[9] == 'x') 't' else 'T';
    return t;
}
var id_names = [2]?std.AutoHashMap(u32, []const u8){ null, null };
/// The name of a user or a group, or its number.
pub fn idName(id: u32, group: bool) []const u8 {
    const map = &id_names[@intFromBool(group)];
    if (map.* == null) {
        map.* = std.AutoHashMap(u32, []const u8).init(u.alloc);
        const data = @import("input.zig").readFile(if (group) "/etc/group" else "/etc/passwd", true) orelse "";
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const n = f.first();
            _ = f.next();
            const v = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            if (!map.*.?.contains(v)) map.*.?.put(v, n) catch {};
        }
    }
    return map.*.?.get(id) orelse {
        const t = u.allocPrint(u.alloc, "{d}", .{id}) catch "?";
        map.*.?.put(id, t) catch {};
        return t;
    };
}
fn human(size: u64, buf: []u8) []const u8 {
    if (size < 1024) return u.bufPrint(buf, "{d}", .{size}) catch "";
    var v: f64 = @floatFromInt(size);
    var k: usize = 0;
    while (v >= 1024 and k < 6) : (k += 1) v /= 1024;
    const unit = "KMGTPE"[k - 1];
    return if (v < 10) u.bufPrint(buf, "{d:.1}{c}", .{ v, unit }) catch "" else u.bufPrint(buf, "{d:.0}{c}", .{ v, unit }) catch "";
}
fn date(st: u.Stat) []const u8 {
    var b = u.Vec(u8).init(u.alloc);
    const when = if (o.ctime) st.ctime else st.mtime;
    const tm = datetime.localtime(when);
    const age = u.nowSecs() - when;
    datetime.format(if (o.time_format) |f| f else if (age > 182 * 86400 or age < -3600) "%b %e  %Y" else "%b %e %H:%M", .{ .sec = when }, &tm, &b);
    return b.items;
}
fn info(st: u.Stat) void {
    if (!(o.inodes or o.device or o.perms or o.user or o.group or o.size or o.date)) return;
    var b = u.Vec(u8).init(u.alloc);
    if (o.inodes) b.pushSlice(u.allocPrint(u.alloc, " {d:>7}", .{st.ino}) catch "");
    if (o.device) b.pushSlice(u.allocPrint(u.alloc, " {d:>3}", .{devNumber(st.dev)}) catch "");
    if (o.perms) {
        b.push(' ');
        b.pushSlice(&modeText(st.mode));
    }
    for ([_]bool{ o.user, o.group }, 0..) |on, k| if (on) {
        const n = idName(if (k == 0) st.uid else st.gid, k == 1);
        b.push(' ');
        b.pushSlice(n);
        b.pushN(' ', 8 -| n.len);
    };
    if (o.size) {
        var buf: [24]u8 = undefined;
        const t = if (o.human) human(st.size, &buf) else u.bufPrint(&buf, "{d}", .{st.size}) catch "";
        b.push(' ');
        b.pushN(' ', (if (o.human) @as(usize, 5) else 11) -| t.len);
        b.pushSlice(t);
    }
    if (o.date) {
        b.push(' ');
        b.pushSlice(date(st));
    }
    u.out("[");
    u.out(b.items[1..]);
    u.out("]  ");
}
fn jsonInfo(st: u.Stat) void {
    if (o.inodes) u.outf(",\"inode\":{d}", .{st.ino});
    if (o.device) u.outf(",\"dev\":{d}", .{devNumber(st.dev)});
    if (o.perms) u.outf(",\"mode\":\"{o:0>4}\",\"prot\":\"{s}\"", .{ st.mode & 0o7777, modeText(st.mode) });
    if (o.user) u.outf(",\"user\":\"{s}\"", .{idName(st.uid, false)});
    if (o.group) u.outf(",\"group\":\"{s}\"", .{idName(st.gid, true)});
    if (o.size) u.outf(",\"size\":{d}", .{st.size});
    if (o.date) u.outf(",\"time\":\"{s}\"", .{date(st)});
}
