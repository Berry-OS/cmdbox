// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// find, xargs - GNU findutils semantics (common expression language)
const std = @import("std");
const linux = std.os.linux;
const fileutil = @import("fileutil.zig");
const own = @import("ownership.zig");
const u = @import("util.zig");
const g = @import("getopt.zig");
const dt = @import("datetime.zig");
const c = @cImport({
    @cInclude("fnmatch.h");
    @cInclude("regex.h");
    @cInclude("pwd.h");
    @cInclude("grp.h");
});

// ===================== find =====================
const Kind = enum {
    name, iname, path, ipath, regex, iregex, type_, size, mtime, mmin, atime, amin, ctime, cmin, newer, perm, user, group, uid, gid,
    empty, readable, writable, executable, links, inum, true_, false_, prune, print, print0, printf, ls, exec, execdir, ok, delete, quit,
    xtype, fprint, fprint0, fprintf, fls,
    newer_xy, samefile, lname, ilname, fstype, used, nouser, nogroup, okdir,
    not, and_, or_, comma, lparen, rparen,
};

const Cmp = enum { eq, gt, lt };

const Node = struct {
    kind: Kind,
    str: []const u8 = "",
    num: i64 = 0,
    cmp: Cmp = .eq,
    argv: [][]const u8 = &.{},
    plus: bool = false,
    ref: ?u.Stat = null,
    perm_mode: u32 = 0,
    perm_kind: u8 = 0, // 0 exact, '-' all bits, '/' any bit
    l: ?*Node = null,
    r: ?*Node = null,
    size_unit: u8 = 'b',
    fd: i32 = -1,
    fmt2: []const u8 = "",
    base: i64 = 0, // what ages are counted from (-daystart)
    which: u8 = 'm', // the time -newerXY looks at
    regex: ?*Regex = null,
};

const Opts = struct {
    maxdepth: usize = std.math.maxInt(usize),
    mindepth: usize = 0,
    depth_first: bool = false,
    xdev: bool = false,
    follow: enum { never, cmd, always } = .never,
    has_action: bool = false,
};

var opts = Opts{};
var failed = false;
var start_secs: i64 = 0;
var base_secs: i64 = 0;
var regex_type: Syntax = .emacs;
var explicit_depth = false;
var has_prune = false;
var deletes = false;
var quit_flag = false;

const Entry = struct { path: []const u8, name_off: usize, depth: usize, st: u.Stat, dev0: u64 };

fn openOut(file: []const u8) ?i32 {
    if (std.mem.eql(u8, file, "/dev/stdout")) return 1;
    if (std.mem.eql(u8, file, "/dev/stderr")) return 2;
    const rc = u.open(u.zstr(file), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666);
    if (!u.ok(rc)) return null;
    return @intCast(rc);
}
fn writeFd(fd: i32, data: []const u8) void {
    if (fd == 1) {
        u.out(data);
        return;
    }
    _ = (u.File{ .fd = fd }).write(data);
}
var cur_root: []const u8 = "";

fn perr(comptime fmt: []const u8, args: anytype) void {
    u.errf("find: " ++ fmt ++ "\n", args);
}

// ---------- expression parser ----------
const Parser = struct {
    toks: []const []const u8,
    pos: usize = 0,
    bad: bool = false,

    fn peek(self: *Parser) ?[]const u8 {
        return if (self.pos < self.toks.len) self.toks[self.pos] else null;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) ?*Node {
        if (!self.bad) perr(fmt, args);
        self.bad = true;
        return null;
    }

    fn mk(kind: Kind) *Node {
        const n = u.alloc.create(Node) catch @panic("oom");
        n.* = .{ .kind = kind };
        return n;
    }

    fn parseOr(self: *Parser) ?*Node {
        var l = self.parseAnd() orelse return null;
        while (self.peek()) |t| {
            if (std.mem.eql(u8, t, "-o") or std.mem.eql(u8, t, "-or")) {
                self.pos += 1;
                const r = self.parseAnd() orelse return self.fail("expected an expression after '-o'", .{});
                const n = mk(.or_);
                n.l = l;
                n.r = r;
                l = n;
            } else break;
        }
        return l;
    }

    fn parseComma(self: *Parser) ?*Node {
        var l = self.parseOr() orelse return null;
        while (self.peek()) |t| {
            if (std.mem.eql(u8, t, ",")) {
                self.pos += 1;
                const r = self.parseOr() orelse return null;
                const n = mk(.comma);
                n.l = l;
                n.r = r;
                l = n;
            } else break;
        }
        return l;
    }

    fn parseAnd(self: *Parser) ?*Node {
        var l = self.parseNot() orelse return null;
        while (self.peek()) |t| {
            if (std.mem.eql(u8, t, "-o") or std.mem.eql(u8, t, "-or") or std.mem.eql(u8, t, ")") or std.mem.eql(u8, t, ",")) break;
            if (std.mem.eql(u8, t, "-a") or std.mem.eql(u8, t, "-and")) {
                self.pos += 1;
                if (self.peek() == null) return self.fail("expected an expression after '{s}'", .{t});
            }
            const r = self.parseNot() orelse return null;
            const n = mk(.and_);
            n.l = l;
            n.r = r;
            l = n;
        }
        return l;
    }

    fn parseNot(self: *Parser) ?*Node {
        const t = self.peek() orelse return null;
        if (std.mem.eql(u8, t, "!") or std.mem.eql(u8, t, "-not")) {
            self.pos += 1;
            const inner = self.parseNot() orelse return self.fail("expected an expression after '!'", .{});
            const n = mk(.not);
            n.l = inner;
            return n;
        }
        return self.parsePrimary();
    }

    fn num(self: *Parser, s: []const u8, n: *Node, what: []const u8) bool {
        var body = s;
        if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
            n.cmp = if (body[0] == '+') .gt else .lt;
            body = body[1..];
        }
        n.num = std.fmt.parseInt(i64, body, 10) catch {
            _ = self.fail("invalid argument `{s}' to `{s}'", .{ s, what });
            return false;
        };
        return true;
    }

    fn arg(self: *Parser, what: []const u8) ?[]const u8 {
        if (self.pos >= self.toks.len) {
            _ = self.fail("missing argument to `{s}'", .{what});
            return null;
        }
        const a = self.toks[self.pos];
        self.pos += 1;
        return a;
    }

    fn parsePrimary(self: *Parser) ?*Node {
        const t = self.peek() orelse return null;
        self.pos += 1;
        const e = std.mem.eql;
        if (e(u8, t, "(")) {
            const inner = self.parseComma() orelse return self.fail("invalid expression; expected an expression after '('", .{});
            const cl = self.peek() orelse return self.fail("invalid expression; I was expecting to find a ')' somewhere but did not see one.", .{});
            if (!e(u8, cl, ")")) return self.fail("invalid expression; I was expecting to find a ')' somewhere but did not see one.", .{});
            self.pos += 1;
            return inner;
        }
        const simple = [_]struct { n: []const u8, k: Kind }{
            .{ .n = "-name", .k = .name }, .{ .n = "-iname", .k = .iname }, .{ .n = "-path", .k = .path }, .{ .n = "-wholename", .k = .path }, .{ .n = "-iwholename", .k = .ipath },
            .{ .n = "-lname", .k = .lname }, .{ .n = "-ilname", .k = .ilname }, .{ .n = "-fstype", .k = .fstype },
            .{ .n = "-ipath", .k = .ipath }, .{ .n = "-regex", .k = .regex }, .{ .n = "-iregex", .k = .iregex }, .{ .n = "-user", .k = .user },
            .{ .n = "-group", .k = .group },
        };
        for (simple) |s| if (e(u8, t, s.n)) {
            const n = mk(s.k);
            n.str = self.arg(t) orelse return null;
            if (s.k == .regex or s.k == .iregex) n.regex = Regex.init(n.str, s.k == .iregex) orelse return self.fail("Failed to compile regular expression '{s}'", .{n.str});
            if (s.k == .user or s.k == .group) if (std.fmt.parseInt(u32, n.str, 10)) |_| {} else |_| {
                const known = if (s.k == .user) c.getpwnam(u.zstr(n.str).ptr) != null else c.getgrnam(u.zstr(n.str).ptr) != null;
                if (!known) return self.fail("invalid {s} name or {s} argument to {s}: '{s}'", .{ t[1..], if (s.k == .user) "UID" else "GID", t, n.str });
            };
            return n;
        };
        const numeric = [_]struct { n: []const u8, k: Kind }{
            .{ .n = "-mtime", .k = .mtime }, .{ .n = "-mmin", .k = .mmin }, .{ .n = "-atime", .k = .atime }, .{ .n = "-amin", .k = .amin },
            .{ .n = "-ctime", .k = .ctime }, .{ .n = "-cmin", .k = .cmin }, .{ .n = "-uid", .k = .uid }, .{ .n = "-gid", .k = .gid },
            .{ .n = "-links", .k = .links }, .{ .n = "-inum", .k = .inum }, .{ .n = "-used", .k = .used },
        };
        for (numeric) |s| if (e(u8, t, s.n)) {
            const n = mk(s.k);
            n.base = base_secs;
            const a = self.arg(t) orelse return null;
            if (!self.num(a, n, t)) return null;
            return n;
        };
        if (e(u8, t, "-type")) {
            const n = mk(.type_);
            n.str = self.arg(t) orelse return null;
            for (n.str) |ch| if (std.mem.indexOfScalar(u8, "bcdpfls,", ch) == null) return self.fail("Unknown argument to -type: {c}", .{ch});
            return n;
        }
        if (e(u8, t, "-xtype")) {
            const n = mk(.xtype);
            n.str = self.arg(t) orelse return null;
            for (n.str) |ch| if (std.mem.indexOfScalar(u8, "bcdpfls,", ch) == null) return self.fail("Unknown argument to -xtype: {c}", .{ch});
            return n;
        }
        if (e(u8, t, "-fprint") or e(u8, t, "-fprint0") or e(u8, t, "-fls") or e(u8, t, "-fprintf")) {
            opts.has_action = true;
            const n = mk(if (e(u8, t, "-fprint")) .fprint else if (e(u8, t, "-fprint0")) .fprint0 else if (e(u8, t, "-fls")) .fls else .fprintf);
            const file = self.arg(t) orelse return null;
            if (n.kind == .fprintf) n.fmt2 = self.arg(t) orelse return null;
            n.fd = openOut(file) orelse return self.fail("{s}: cannot open for writing", .{file});
            return n;
        }
        if (e(u8, t, "-size")) {
            const n = mk(.size);
            var a = self.arg(t) orelse return null;
            if (a.len > 0 and (a[0] == '+' or a[0] == '-')) {
                n.cmp = if (a[0] == '+') .gt else .lt;
                a = a[1..];
            }
            var unit: u8 = 'b';
            if (a.len > 0 and std.mem.indexOfScalar(u8, "bcwkMGT", a[a.len - 1]) != null) {
                unit = a[a.len - 1];
                a = a[0 .. a.len - 1];
            }
            n.num = std.fmt.parseInt(i64, a, 10) catch return self.fail("invalid argument `{s}' to `-size'", .{a});
            n.size_unit = unit;
            return n;
        }
        if (e(u8, t, "-newer")) {
            const n = mk(.newer);
            const f = self.arg(t) orelse return null;
            n.ref = u.stat(f, true) orelse return self.fail("'{s}': No such file or directory", .{f});
            return n;
        }
        if (e(u8, t, "-anewer") or e(u8, t, "-cnewer") or std.mem.startsWith(u8, t, "-newer") and t.len == 8) {
            const x: u8 = if (t[1] == 'n') t[6] else t[1];
            const y: u8 = if (t[1] == 'n') t[7] else 'm';
            if (std.mem.indexOfScalar(u8, "aBcm", x) == null or std.mem.indexOfScalar(u8, "aBcmt", y) == null) return self.fail("unknown predicate `{s}'", .{t});
            const n = mk(.newer_xy);
            n.which = x;
            const f = self.arg(t) orelse return null;
            var ref = std.mem.zeroes(u.Stat);
            if (y == 't') {
                const when = dt.parse(f, .{ .sec = u.nowSecs() }) orelse return self.fail("I cannot figure out how to interpret '{s}' as a date or time", .{f});
                ref.mtime = when.sec;
                ref.mtime_nsec = @intCast(when.nsec);
            } else {
                const st = u.stat(f, opts.follow != .never) orelse return self.fail("'{s}': No such file or directory", .{f});
                const at = timeOf(&st, y);
                ref.mtime = at[0];
                ref.mtime_nsec = at[1];
            }
            n.ref = ref;
            return n;
        }
        if (e(u8, t, "-samefile")) {
            const n = mk(.samefile);
            const f = self.arg(t) orelse return null;
            n.ref = u.stat(f, opts.follow != .never) orelse return self.fail("'{s}': No such file or directory", .{f});
            return n;
        }
        if (e(u8, t, "-regextype")) {
            const a = self.arg(t) orelse return null;
            const known = [_]struct { []const u8, Syntax }{
                .{ "findutils-default", .emacs }, .{ "emacs", .emacs },               .{ "ed", .basic },           .{ "sed", .basic },
                .{ "grep", .basic },              .{ "posix-basic", .basic },         .{ "posix-minimal-basic", .basic }, .{ "awk", .extended },
                .{ "posix-awk", .extended },      .{ "gnu-awk", .extended },          .{ "egrep", .extended },     .{ "posix-egrep", .extended },
                .{ "posix-extended", .extended }, .{ "posix-minimal-basic", .basic },
            };
            regex_type = for (known) |k| {
                if (e(u8, k[0], a)) break k[1];
            } else return self.fail("Unknown regular expression type '{s}'; valid types are 'findutils-default', 'ed', 'emacs', 'gnu-awk', 'grep', 'posix-awk', 'awk', 'posix-basic', 'posix-egrep', 'egrep', 'posix-extended', 'posix-minimal-basic', 'sed'.", .{a});
            return mk(.true_);
        }
        if (e(u8, t, "-daystart")) {
            const now = dt.localtime(start_secs);
            base_secs = start_secs + 86400 - (@as(i64, now.tm_hour) * 3600 + @as(i64, now.tm_min) * 60 + now.tm_sec);
            return mk(.true_);
        }
        if (e(u8, t, "-warn") or e(u8, t, "-nowarn")) return mk(.true_);
        if (e(u8, t, "-perm")) {
            const n = mk(.perm);
            var a = self.arg(t) orelse return null;
            if (a.len > 0 and (a[0] == '-' or a[0] == '/' or a[0] == '+')) {
                n.perm_kind = if (a[0] == '+') '/' else a[0];
                a = a[1..];
            }
            if (std.fmt.parseInt(u32, a, 8)) |m| n.perm_mode = m else |_| {
                n.perm_mode = @import("mode.zig").apply(a, 0, false, 0) orelse return self.fail("invalid mode '{s}'", .{a});
            }
            return n;
        }
        const flags = [_]struct { n: []const u8, k: Kind }{
            .{ .n = "-empty", .k = .empty }, .{ .n = "-readable", .k = .readable }, .{ .n = "-writable", .k = .writable }, .{ .n = "-executable", .k = .executable },
            .{ .n = "-true", .k = .true_ }, .{ .n = "-false", .k = .false_ }, .{ .n = "-prune", .k = .prune }, .{ .n = "-print", .k = .print },
            .{ .n = "-print0", .k = .print0 }, .{ .n = "-ls", .k = .ls }, .{ .n = "-delete", .k = .delete }, .{ .n = "-quit", .k = .quit },
        };
        for (flags) |s| if (e(u8, t, s.n)) {
            if (s.k == .print or s.k == .print0 or s.k == .ls or s.k == .delete or s.k == .quit) opts.has_action = true;
            if (s.k == .delete) {
                opts.depth_first = true;
                deletes = true;
            }
            if (s.k == .prune) has_prune = true;
            return mk(s.k);
        };
        if (e(u8, t, "-nouser") or e(u8, t, "-nogroup")) {
            return mk(if (t[3] == 'u') .nouser else .nogroup);
        }
        if (e(u8, t, "-printf")) {
            opts.has_action = true;
            const n = mk(.printf);
            n.str = self.arg(t) orelse return null;
            return n;
        }
        if (e(u8, t, "-exec") or e(u8, t, "-execdir") or e(u8, t, "-ok") or e(u8, t, "-okdir")) {
            opts.has_action = true;
            const n = mk(if (e(u8, t, "-exec")) .exec else if (e(u8, t, "-execdir")) .execdir else if (e(u8, t, "-ok")) .ok else .okdir);
            var av = u.Vec([]const u8).init(u.alloc);
            while (true) {
                const a = self.arg(t) orelse return self.fail("missing argument to `{s}'", .{t});
                if (e(u8, a, ";")) break;
                if (e(u8, a, "+") and av.items.len > 0 and e(u8, av.items[av.items.len - 1], "{}")) {
                    n.plus = true;
                    break;
                }
                av.push(a);
            }
            if (av.items.len == 0) return self.fail("invalid argument `{s}' to `{s}'", .{ if (n.plus) "+" else ";", t });
            n.argv = av.items;
            return n;
        }
        // global options appearing inside the expression
        if (e(u8, t, "-maxdepth") or e(u8, t, "-mindepth")) {
            const a = self.arg(t) orelse return null;
            const v = std.fmt.parseInt(usize, a, 10) catch return self.fail("Expected a positive decimal integer argument to {s}, but got `{s}'", .{ t, a });
            if (t[2] == 'a') opts.maxdepth = v else opts.mindepth = v;
            return mk(.true_);
        }
        if (e(u8, t, "-depth") or e(u8, t, "-d")) {
            opts.depth_first = true;
            explicit_depth = true;
            return mk(.true_);
        }
        if (e(u8, t, "-xdev") or e(u8, t, "-mount")) {
            opts.xdev = true;
            return mk(.true_);
        }
        if (e(u8, t, "-noleaf") or e(u8, t, "-ignore_readdir_race") or e(u8, t, "-noignore_readdir_race") or e(u8, t, "-follow")) {
            if (e(u8, t, "-follow")) opts.follow = .always;
            return mk(.true_);
        }
        if (t.len > 0 and t[0] == '-' or std.mem.eql(u8, t, "!")) return self.fail("unknown predicate `{s}'", .{t});
        return self.fail("paths must precede expression: `{s}'", .{t});
    }
};

// ---------- evaluation ----------
fn fnmatchOk(pat: []const u8, text: []const u8, icase: bool) bool {
    const flags: c_int = if (icase) c.FNM_CASEFOLD else 0;
    return c.fnmatch(u.zstr(pat).ptr, u.zstr(text).ptr, flags) == 0;
}

fn cmpNum(cmp: Cmp, a: i64, b: i64) bool {
    return switch (cmp) {
        .eq => a == b,
        .gt => a > b,
        .lt => a < b,
    };
}

fn typeChar(mode: u32) u8 {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => 'f',
        linux.S.IFDIR => 'd',
        linux.S.IFLNK => 'l',
        linux.S.IFBLK => 'b',
        linux.S.IFCHR => 'c',
        linux.S.IFIFO => 'p',
        linux.S.IFSOCK => 's',
        else => '?',
    };
}

const Syntax = enum { emacs, basic, extended };
const Regex = struct {
    re: c.regex_t,

    fn init(text: []const u8, icase: bool) ?*Regex {
        var pat = u.Vec(u8).init(u.alloc);
        pat.pushSlice(if (regex_type == .basic) "^\\(" else "^(");
        if (regex_type == .emacs) {
            // groups, "|" and intervals of Emacs are the other way round: \( \| \)
            var i: usize = 0;
            while (i < text.len) : (i += 1) switch (text[i]) {
                '\\' => {
                    i += 1;
                    if (i == text.len) return null;
                    if (std.mem.indexOfScalar(u8, "()|", text[i]) == null) pat.push('\\');
                    pat.push(text[i]);
                },
                '(', ')', '|', '{', '}' => |ch| pat.pushSlice(&.{ '\\', ch }),
                '[' => {
                    const from = i;
                    i += 1;
                    if (i < text.len and text[i] == '^') i += 1;
                    if (i < text.len and text[i] == ']') i += 1;
                    while (i < text.len and text[i] != ']') : (i += 1) if (text[i] == '[' and i + 1 < text.len and std.mem.indexOfScalar(u8, ":.=", text[i + 1]) != null) {
                        i = (std.mem.indexOfPos(u8, text, i + 2, &.{ text[i + 1], ']' }) orelse return null) + 1;
                    };
                    if (i == text.len) return null;
                    pat.pushSlice(text[from .. i + 1]);
                },
                else => |ch| pat.push(ch),
            };
        } else pat.pushSlice(text);
        pat.pushSlice(if (regex_type == .basic) "\\)$" else ")$");
        const self = u.alloc.create(Regex) catch return null;
        const kind: c_int = if (regex_type == .basic) 0 else c.REG_EXTENDED;
        if (c.regcomp(&self.re, u.zstr(pat.items).ptr, kind | c.REG_NOSUB | (if (icase) c.REG_ICASE else 0)) != 0) return null;
        return self;
    }
    fn matches(self: *Regex, text: []const u8) bool {
        return c.regexec(&self.re, u.zstr(text).ptr, 0, null, 0) == 0;
    }
};

fn timeOf(st: *const u.Stat, which: u8) struct { i64, u32 } {
    return switch (which) {
        'a' => .{ st.atime, st.atime_nsec },
        'c' => .{ st.ctime, st.ctime_nsec },
        'B' => .{ st.btime, st.btime_nsec },
        else => .{ st.mtime, st.mtime_nsec },
    };
}

/// The type of the file system on a device, from the mount table.
fn fsType(dev: u64) []const u8 {
    if (mounts == null) {
        mounts = u.Vec(Mount).init(u.alloc);
        const text = @import("input.zig").read("/proc/self/mountinfo", true) orelse return "unknown";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const dash = std.mem.indexOf(u8, line, " - ") orelse continue;
            var head = std.mem.splitScalar(u8, line[0..dash], ' ');
            for (0..4) |_| _ = head.next();
            const point = unescape(head.next() orelse continue);
            var tail = std.mem.splitScalar(u8, line[dash + 3 ..], ' ');
            const kind = tail.next() orelse continue;
            if (same(kind, "autofs")) continue; // looking at it would mount it
            const st = u.stat(point, true) orelse continue;
            mounts.?.push(.{ .dev = st.dev, .kind = kind });
        }
    }
    var k = mounts.?.items.len;
    while (k > 0) {
        k -= 1;
        if (mounts.?.items[k].dev == dev) return mounts.?.items[k].kind;
    }
    return "unknown";
}
const Mount = struct { dev: u64, kind: []const u8 };
var mounts: ?u.Vec(Mount) = null;
const same = u.same;
/// \040 and the like in /proc/self/mountinfo
fn unescape(text: []const u8) []const u8 {
    var out = u.Vec(u8).init(u.alloc);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 3 < text.len) if (std.fmt.parseInt(u8, text[i + 1 .. i + 4], 8)) |b| {
            out.push(b);
            i += 3;
            continue;
        } else |_| {};
        out.push(text[i]);
    }
    return out.items;
}

fn userNameOf(uid: u32) []const u8 {
    return own.userName(uid) orelse "";
}
fn groupNameOf(gid: u32) []const u8 {
    return own.groupName(gid) orelse "";
}

fn runExec(n: *Node, dir: ?[]const u8, files: []const []const u8) bool {
    var av = u.Vec([:0]const u8).init(u.alloc);
    for (n.argv) |a| {
        if (std.mem.eql(u8, a, "{}")) {
            for (files) |f| av.push(u.zstr(f));
        } else if (std.mem.indexOf(u8, a, "{}") != null and files.len == 1) {
            const rep = std.mem.replaceOwned(u8, u.alloc, a, "{}", files[0]) catch a;
            av.push(u.zstr(rep));
        } else av.push(u.zstr(a));
    }
    u.flush();
    const pid = linux.fork();
    if (!u.ok(pid)) return false;
    if (pid == 0) {
        if (dir) |d| {
            const rc = linux.chdir(u.zstr(d));
            if (!u.ok(rc)) {
                u.errf("find: '{s}': {s}\n", .{ d, u.strerr(u.errno(rc)) });
                linux.exit_group(126);
            }
        }
        var pb: [u.PATH_MAX]u8 = undefined;
        const path = u.findInPath(n.argv[0], &pb) orelse {
            u.errf("find: '{s}': No such file or directory\n", .{n.argv[0]});
            linux.exit_group(127);
        };
        _ = linux.execve(path.ptr, u.argvp(av.items), u.envp(&.{}));
        linux.exit_group(126);
    }
    var st: u32 = 0;
    _ = linux.waitpid(@intCast(pid), &st, 0);
    return st & 0x7f == 0 and (st >> 8) & 0xff == 0;
}

fn formatPrintf(fmt: []const u8, e: *const Entry, o: *u.Vec(u8)) void {
    var i: usize = 0;
    while (i < fmt.len) {
        const ch = fmt[i];
        if (ch == '\\' and i + 1 < fmt.len) {
            i += 1;
            switch (fmt[i]) {
                'n' => o.push('\n'),
                't' => o.push('\t'),
                '0' => o.push(0),
                '\\' => o.push('\\'),
                'a' => o.push(7),
                'r' => o.push('\r'),
                else => {
                    o.push('\\');
                    o.push(fmt[i]);
                },
            }
            i += 1;
            continue;
        }
        if (ch != '%' or i + 1 >= fmt.len) {
            o.push(ch);
            i += 1;
            continue;
        }
        i += 1;
        var tmp: [64]u8 = undefined;
        switch (fmt[i]) {
            '%' => o.push('%'),
            'p' => o.pushSlice(e.path),
            'f' => o.pushSlice(fileutil.baseName(e.path)),
            'h' => o.pushSlice(std.fs.path.dirname(e.path) orelse "."),
            's' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.size}) catch ""),
            'd' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.depth}) catch ""),
            'm' => o.pushSlice(u.bufPrint(&tmp, "{o}", .{e.st.mode & 0o7777}) catch ""),
            'M' => {
                const t = typeChar(e.st.mode);
                o.push(if (t == 'f') '-' else t);
                const letters = "rwxrwxrwx";
                for (letters, 0..) |l, k| o.push(if (e.st.mode & (@as(u32, 0o400) >> @as(u5, @intCast(k))) != 0) l else '-');
            },
            'u' => o.pushSlice(userNameOf(e.st.uid)),
            'g' => o.pushSlice(groupNameOf(e.st.gid)),
            'U' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.uid}) catch ""),
            'G' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.gid}) catch ""),
            'i' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.ino}) catch ""),
            'n' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.nlink}) catch ""),
            'y' => o.push(typeChar(e.st.mode)),
            'b' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{e.st.blocks}) catch ""),
            'k' => o.pushSlice(u.bufPrint(&tmp, "{d}", .{(e.st.blocks + 1) / 2}) catch ""),
            'l' => {
                var buf: [u.PATH_MAX]u8 = undefined;
                const rl = linux.readlink(u.zstr(e.path), &buf, buf.len);
                if (u.ok(rl)) o.pushSlice(buf[0..rl]);
            },
            'P' => {
                var rel: []const u8 = if (e.path.len >= cur_root.len) e.path[cur_root.len..] else e.path;
                while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
                o.pushSlice(rel);
            },
            'H' => o.pushSlice(cur_root),
            'a', 'c', 't' => {
                const secs = switch (fmt[i]) {
                    'a' => e.st.atime,
                    'c' => e.st.ctime,
                    else => e.st.mtime,
                };
                const nsec = switch (fmt[i]) {
                    'a' => e.st.atime_nsec,
                    'c' => e.st.ctime_nsec,
                    else => e.st.mtime_nsec,
                };
                const tm = dt.localtime(secs);
                var head: [48]u8 = undefined;
                var spec1 = [_:0]u8{ '%', 'a', ' ', '%', 'b', ' ', '%', 'e', ' ', '%', 'T' };
                const n1 = dt.c.strftime(&head, head.len, &spec1, &tm);
                var year: [16]u8 = undefined;
                const n2 = dt.c.strftime(&year, year.len, "%Y", &tm);
                o.pushSlice(head[0..n1]);
                o.pushSlice(u.bufPrint(&tmp, ".{d:0>9}0 ", .{nsec}) catch "");
                o.pushSlice(year[0..n2]);
            },
            'Y' => {
                const lt = u.stat(e.path, true);
                o.push(if (lt) |s2| typeChar(s2.mode) else 'N');
            },
            'T', 'A', 'C' => {
                // %T@ / %Tc style time: only the common forms
                const which = fmt[i];
                const secs = switch (which) {
                    'A' => e.st.atime,
                    'C' => e.st.ctime,
                    else => e.st.mtime,
                };
                if (i + 1 < fmt.len) {
                    i += 1;
                    if (fmt[i] == '@') {
                        o.pushSlice(u.bufPrint(&tmp, "{d}.{d:0>9}0", .{ secs, switch (which) {
                            'A' => e.st.atime_nsec,
                            'C' => e.st.ctime_nsec,
                            else => e.st.mtime_nsec,
                        } }) catch "");
                    } else {
                        const tm = dt.localtime(secs);
                        var spec: [3]u8 = .{ '%', fmt[i], 0 };
                        const n = dt.c.strftime(&tmp, tmp.len, @ptrCast(&spec), &tm);
                        o.pushSlice(tmp[0..n]);
                    }
                }
            },
            else => {
                o.push('%');
                o.push(fmt[i]);
            },
        }
        i += 1;
    }
}

fn modeString(mode: u32, buf: *[10]u8) []const u8 {
    const t = typeChar(mode);
    buf[0] = if (t == 'f') '-' else t;
    const letters = "rwxrwxrwx";
    for (letters, 0..) |l, k| buf[1 + k] = if (mode & (@as(u32, 0o400) >> @as(u5, @intCast(k))) != 0) l else '-';
    if (mode & 0o4000 != 0) buf[3] = if (buf[3] == 'x') 's' else 'S';
    if (mode & 0o2000 != 0) buf[6] = if (buf[6] == 'x') 's' else 'S';
    if (mode & 0o1000 != 0) buf[9] = if (buf[9] == 'x') 't' else 'T';
    return buf[0..10];
}

/// find -ls prints names in "escape" quoting style: blanks, backslashes and control characters are escaped
fn escapeName(name: []const u8) []const u8 {
    var out = u.Vec(u8).init(u.alloc);
    for (name) |b| switch (b) {
        ' ' => out.pushSlice("\\ "),
        '\\' => out.pushSlice("\\\\"),
        7 => out.pushSlice("\\a"),
        8 => out.pushSlice("\\b"),
        9 => out.pushSlice("\\t"),
        10 => out.pushSlice("\\n"),
        11 => out.pushSlice("\\v"),
        12 => out.pushSlice("\\f"),
        13 => out.pushSlice("\\r"),
        else => if (b < 0x20 or b == 0x7f) out.pushSlice(u.allocPrint(u.alloc, "\\{o:0>3}", .{b}) catch "") else out.push(b),
    };
    return out.items;
}

fn lsLine(e: *const Entry) []const u8 {
    var out = u.Vec(u8).init(u.alloc);
    var tm = u.Vec(u8).init(u.alloc);
    const t = dt.localtime(e.st.mtime);
    const age = start_secs - e.st.mtime;
    if (age >= 0 and age < 183 * 86400) dt.format("%b %e %H:%M", .{ .sec = e.st.mtime }, &t, &tm) else dt.format("%b %e  %Y", .{ .sec = e.st.mtime }, &t, &tm);
    var mb: [10]u8 = undefined;
    var ubuf: [16]u8 = undefined;
    var gbuf: [16]u8 = undefined;
    var uname = userNameOf(e.st.uid);
    var gname = groupNameOf(e.st.gid);
    if (uname.len == 0) uname = u.bufPrint(&ubuf, "{d}", .{e.st.uid}) catch "";
    if (gname.len == 0) gname = u.bufPrint(&gbuf, "{d}", .{e.st.gid}) catch "";
    out.pushSlice(u.allocPrint(u.alloc, "{d: >9} {d: >6} {s} {d: >3} {s: <8} {s: <8} {d: >8} {s} {s}", .{ e.st.ino, (e.st.blocks + 1) / 2, modeString(e.st.mode, &mb), e.st.nlink, uname, gname, e.st.size, tm.items, escapeName(e.path) }) catch "");
    if (e.st.mode & linux.S.IFMT == linux.S.IFLNK) {
        var buf: [u.PATH_MAX]u8 = undefined;
        const rl = linux.readlink(u.zstr(e.path), &buf, buf.len);
        if (u.ok(rl)) {
            out.pushSlice(" -> ");
            out.pushSlice(escapeName(buf[0..rl]));
        }
    }
    out.push('\n');
    return out.items;
}

const EvalCtx = struct { pruned: bool = false };

fn eval(n: *Node, e: *const Entry, cx: *EvalCtx) bool {
    switch (n.kind) {
        .and_ => return eval(n.l.?, e, cx) and eval(n.r.?, e, cx),
        .or_ => return eval(n.l.?, e, cx) or eval(n.r.?, e, cx),
        .not => return !eval(n.l.?, e, cx),
        .comma => {
            _ = eval(n.l.?, e, cx);
            return eval(n.r.?, e, cx);
        },
        .true_ => return true,
        .false_ => return false,
        .name => return fnmatchOk(n.str, fileutil.baseName(e.path), false),
        .iname => return fnmatchOk(n.str, fileutil.baseName(e.path), true),
        .path => return fnmatchOk(n.str, e.path, false),
        .ipath => return fnmatchOk(n.str, e.path, true),
        .regex, .iregex => return n.regex.?.matches(e.path),
        .lname, .ilname => {
            if (e.st.mode & linux.S.IFMT != linux.S.IFLNK) return false;
            var buf: [u.PATH_MAX]u8 = undefined;
            const got = linux.readlink(u.zstr(e.path), &buf, buf.len);
            return u.ok(got) and fnmatchOk(n.str, buf[0..got], n.kind == .ilname);
        },
        .fstype => return same(fsType(e.st.dev), n.str),
        .samefile => return e.st.dev == n.ref.?.dev and e.st.ino == n.ref.?.ino,
        .nouser => return c.getpwuid(e.st.uid) == null,
        .nogroup => return c.getgrgid(e.st.gid) == null,
        .used => {
            const age = e.st.atime - e.st.ctime;
            return age >= 0 and cmpNum(n.cmp, @divFloor(age, 86400), n.num);
        },
        .newer_xy => {
            const at = timeOf(&e.st, n.which);
            const r = n.ref.?;
            return at[0] > r.mtime or at[0] == r.mtime and at[1] > r.mtime_nsec;
        },
        .type_ => return std.mem.indexOfScalar(u8, n.str, typeChar(e.st.mode)) != null,
        .size => {
            const bytes: i64 = @intCast(e.st.size);
            const unit: i64 = switch (n.size_unit) {
                'c' => 1,
                'w' => 2,
                'k' => 1024,
                'M' => 1 << 20,
                'G' => 1 << 30,
                'T' => 1 << 40,
                else => 512,
            };
            const blocks = @divTrunc(bytes + unit - 1, unit);
            return cmpNum(n.cmp, blocks, n.num);
        },
        .mtime, .atime, .ctime => {
            const t = switch (n.kind) {
                .mtime => e.st.mtime,
                .atime => e.st.atime,
                else => e.st.ctime,
            };
            const days = @divFloor(n.base - t, 86400);
            return cmpNum(n.cmp, days, n.num);
        },
        .mmin, .amin, .cmin => {
            const t = switch (n.kind) {
                .mmin => e.st.mtime,
                .amin => e.st.atime,
                else => e.st.ctime,
            };
            const mins = @divFloor(n.base - t + 59, 60);
            return cmpNum(n.cmp, mins, n.num);
        },
        .newer => {
            const r = n.ref.?;
            return e.st.mtime > r.mtime or (e.st.mtime == r.mtime and e.st.mtime_nsec > r.mtime_nsec);
        },
        .perm => {
            const m = e.st.mode & 0o7777;
            return switch (n.perm_kind) {
                '-' => m & n.perm_mode == n.perm_mode,
                '/' => n.perm_mode == 0 or m & n.perm_mode != 0,
                else => m == n.perm_mode,
            };
        },
        .user => {
            if (std.fmt.parseInt(u32, n.str, 10)) |v| return e.st.uid == v else |_| {}
            return std.mem.eql(u8, userNameOf(e.st.uid), n.str);
        },
        .group => {
            if (std.fmt.parseInt(u32, n.str, 10)) |v| return e.st.gid == v else |_| {}
            return std.mem.eql(u8, groupNameOf(e.st.gid), n.str);
        },
        .uid => return cmpNum(n.cmp, e.st.uid, n.num),
        .gid => return cmpNum(n.cmp, e.st.gid, n.num),
        .links => return cmpNum(n.cmp, e.st.nlink, n.num),
        .inum => return cmpNum(n.cmp, @intCast(e.st.ino), n.num),
        .empty => {
            if (e.st.mode & linux.S.IFMT == linux.S.IFREG) return e.st.size == 0;
            if (e.st.mode & linux.S.IFMT == linux.S.IFDIR) {
                var ents = u.Vec(u.DirEnt).init(u.alloc);
                return u.listDir(e.path, &ents) and ents.items.len == 0;
            }
            return false;
        },
        .readable => return u.ok(linux.access(u.zstr(e.path), 4)),
        .writable => return u.ok(linux.access(u.zstr(e.path), 2)),
        .executable => return u.ok(linux.access(u.zstr(e.path), 1)),
        .prune => {
            cx.pruned = true;
            return true;
        },
        .print => {
            u.outf("{s}\n", .{e.path});
            return true;
        },
        .print0 => {
            u.out(e.path);
            u.out(&[_]u8{0});
            return true;
        },
        .printf => {
            var o = u.Vec(u8).init(u.alloc);
            formatPrintf(n.str, e, &o);
            u.out(o.items);
            return true;
        },
        .ls => {
            u.out(lsLine(e));
            return true;
        },
        .fls => {
            writeFd(n.fd, lsLine(e));
            return true;
        },
        .fprint => {
            var o = u.Vec(u8).init(u.alloc);
            o.pushSlice(e.path);
            o.push('\n');
            writeFd(n.fd, o.items);
            return true;
        },
        .fprint0 => {
            var o = u.Vec(u8).init(u.alloc);
            o.pushSlice(e.path);
            o.push(0);
            writeFd(n.fd, o.items);
            return true;
        },
        .fprintf => {
            var o = u.Vec(u8).init(u.alloc);
            formatPrintf(n.fmt2, e, &o);
            writeFd(n.fd, o.items);
            return true;
        },
        .xtype => {
            const cur = e.st.mode;
            const other = u.stat(e.path, true) orelse {
                // dangling link
                return std.mem.indexOfScalar(u8, n.str, 'l') != null;
            };
            const tc = if (opts.follow == .never) typeChar(other.mode) else typeChar(cur);
            return std.mem.indexOfScalar(u8, n.str, tc) != null;
        },
        .delete => {
            if (same(fileutil.baseName(e.path), ".")) return true;
            const rc = if (e.st.mode & linux.S.IFMT == linux.S.IFDIR) linux.rmdir(u.zstr(e.path)) else linux.unlink(u.zstr(e.path));
            if (!u.ok(rc)) {
                perr("cannot delete '{s}': {s}", .{ e.path, u.strerr(u.errno(rc)) });
                failed = true;
                return false;
            }
            return true;
        },
        .quit => {
            quit_flag = true;
            return true;
        },
        .exec, .execdir, .ok, .okdir => {
            const in_dir = n.kind == .execdir or n.kind == .okdir;
            const name = if (in_dir) localName(e.path) else e.path;
            const dir: ?[]const u8 = if (in_dir) dirOf(e.path) else null;
            if (n.plus) {
                // accumulate; run at the end
                collected(n, dir, name);
                return true;
            }
            if (n.kind == .ok or n.kind == .okdir) {
                u.errf("< {s} ... {s} > ? ", .{ n.argv[0], e.path });
                var b: [8]u8 = undefined;
                const r = linux.read(0, &b, 1);
                if (!u.ok(r) or r == 0 or (b[0] != 'y' and b[0] != 'Y')) return false;
            }
            const files = [_][]const u8{name};
            return runExec(n, dir, &files);
        },
        else => return true,
    }
}

/// What `-exec … {} +` has gathered for the next run.
const Batch = struct { names: u.Vec([]const u8), bytes: usize = 0, dir: ?[]const u8 = null };
var collect_files: std.AutoHashMapUnmanaged(*Node, Batch) = .{};
const batch_bytes = 128 * 1024; // like xargs

/// The directory a name is in, and the name as seen from there.
fn dirOf(path: []const u8) []const u8 {
    const base = fileutil.baseName(path);
    const at = @intFromPtr(base.ptr) - @intFromPtr(path.ptr);
    return if (at == 0) "." else path[0..at];
}
fn localName(path: []const u8) []const u8 {
    const base = fileutil.baseName(path);
    return if (base[0] == '/') base else u.allocPrint(u.alloc, "./{s}", .{base}) catch base;
}

fn collected(n: *Node, dir: ?[]const u8, path: []const u8) void {
    const gop = collect_files.getOrPut(u.alloc, n) catch return;
    if (!gop.found_existing) gop.value_ptr.* = .{ .names = u.Vec([]const u8).init(u.alloc) };
    const b = gop.value_ptr;
    const cost = path.len + 1 + @sizeOf(usize);
    if (b.names.items.len > 0 and (b.bytes + cost > batch_bytes or dir != null and !same(b.dir.?, dir.?))) flushPlus(n);
    b.names.push(u.alloc.dupe(u8, path) catch path);
    b.bytes += cost;
    if (dir) |d| if (b.names.items.len == 1) {
        b.dir = u.alloc.dupe(u8, d) catch d;
    };
}

fn flushPlus(n: *Node) void {
    const b = collect_files.getPtr(n) orelse return;
    if (b.names.items.len == 0) return;
    if (!runExec(n, b.dir, b.names.items)) failed = true;
    for (b.names.items) |x| u.alloc.free(x);
    b.names.items.len = 0;
    b.bytes = 0;
}

fn collectPlus(n: ?*Node, out: *u.Vec(*Node)) void {
    const nn = n orelse return;
    if ((nn.kind == .exec or nn.kind == .execdir) and nn.plus) out.push(nn);
    collectPlus(nn.l, out);
    collectPlus(nn.r, out);
}

/// The expression looks at names and file types only, which the directory listing gives.
fn typeOnly(n: *Node) bool {
    return switch (n.kind) {
        .and_, .or_, .comma => typeOnly(n.l.?) and typeOnly(n.r.?),
        .not => typeOnly(n.l.?),
        .true_, .false_, .name, .iname, .path, .ipath, .regex, .iregex, .type_, .prune, .print, .print0, .quit => true,
        else => false,
    };
}
const Above = struct { dev: u64, ino: u64, path: []const u8 };
var above = u.Vec(Above).init(u.alloc);
/// Whether entries below the starting points may go without a stat.
var no_stat = false;

fn walk(root: *Node, path: []const u8, depth: usize, dev0: u64, is_cmd: bool) void {
    walkTyped(root, path, depth, dev0, is_cmd, 0);
}
/// `dtype`: the type the directory listing gave (DT_*, 0 if unknown).
fn walkTyped(root: *Node, path: []const u8, depth: usize, dev0: u64, is_cmd: bool, dtype: u8) void {
    if (quit_flag) return;
    const follow = opts.follow == .always or (opts.follow == .cmd and is_cmd);
    // DT_* is the S_IFMT field shifted down
    const st = if (no_stat and dtype != 0 and !follow) u.Stat{ .mode = @as(u32, dtype) << 12, .uid = 0, .gid = 0, .size = 0, .blocks = 0, .mtime = 0, .mtime_nsec = 0, .atime = 0, .atime_nsec = 0, .dev = 0, .nlink = 0, .rdev = 0, .ino = 0 } else u.stat(path, follow) orelse blk: {
        // dangling symlink with -L: fall back to the link itself
        if (follow) if (u.stat(path, false)) |s| break :blk s;
        perr("'{s}': No such file or directory", .{path});
        failed = true;
        return;
    };
    const e = Entry{ .path = path, .name_off = 0, .depth = depth, .st = st, .dev0 = dev0 };
    const is_dir = st.mode & linux.S.IFMT == linux.S.IFDIR;
    if (follow and is_dir) for (above.items) |x| if (x.dev == st.dev and x.ino == st.ino) {
        perr("File system loop detected; '{s}' is part of the same file system loop as '{s}'.", .{ path, x.path });
        failed = true;
        return;
    };
    var cx = EvalCtx{};
    const visit_now = !opts.depth_first;
    if (visit_now and depth >= opts.mindepth) {
        if (!opts.has_action) {
            if (eval(root, &e, &cx)) u.outf("{s}\n", .{path});
        } else _ = eval(root, &e, &cx);
    }
    if (is_dir and depth < opts.maxdepth and !cx.pruned and !(opts.xdev and depth > 0 and st.dev != dev0)) {
        if (opts.follow == .always) above.push(.{ .dev = st.dev, .ino = st.ino, .path = path });
        defer if (opts.follow == .always) {
            above.items.len -= 1;
        };
        var ents = u.Vec(u.DirEnt).init(u.alloc);
        defer u.freeDir(&ents);
        if (u.listDirRaw(path, &ents)) {
            for (ents.items) |en| {
                const child = if (std.mem.endsWith(u8, path, "/")) u.allocPrint(u.alloc, "{s}{s}", .{ path, en.name }) catch continue else u.allocPrint(u.alloc, "{s}/{s}", .{ path, en.name }) catch continue;
                defer u.alloc.free(child);
                walkTyped(root, child, depth + 1, if (depth == 0) st.dev else dev0, false, en.typ);
                if (quit_flag) return;
            }
        } else {
            perr("'{s}': Permission denied", .{path});
            failed = true;
        }
    }
    if (!visit_now and depth >= opts.mindepth) {
        var cx2 = EvalCtx{};
        if (!opts.has_action) {
            if (eval(root, &e, &cx2)) u.outf("{s}\n", .{path});
        } else _ = eval(root, &e, &cx2);
    }
}

pub fn find(args: []const []const u8) u8 {
    opts = Opts{};
    failed = false;
    quit_flag = false;
    collect_files = .{};
    start_secs = u.nowSecs();
    base_secs = start_secs;
    regex_type = .emacs;
    explicit_depth = false;
    has_prune = false;
    deletes = false;
    var i: usize = 0;
    // leading -H -L -P
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-H")) opts.follow = .cmd else if (std.mem.eql(u8, a, "-L")) opts.follow = .always else if (std.mem.eql(u8, a, "-P")) opts.follow = .never else if (std.mem.startsWith(u8, a, "-O") and a.len == 3 and std.ascii.isDigit(a[2])) {} else if (same(a, "-D") and i + 1 < args.len) {
            i += 1;
        } else break;
    }
    if (i < args.len and (std.mem.eql(u8, args[i], "--help") or std.mem.eql(u8, args[i], "--version"))) {
        if (args[i][2] == 'h') u.out("Usage: find [-H] [-L] [-P] [path...] [expression]\n") else u.out("find (cmdbox, compatible with GNU findutils) 4.10.0\n");
        return 0;
    }
    var paths = u.Vec([]const u8).init(u.alloc);
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len > 0 and (a[0] == '-' or std.mem.eql(u8, a, "!") or std.mem.eql(u8, a, "(") or std.mem.eql(u8, a, ","))) break;
        paths.push(a);
    }
    // -files0-from FILE: the starting points, each followed by a NUL
    var rest = u.Vec([]const u8).init(u.alloc);
    while (i < args.len) : (i += 1) {
        if (same(args[i], "-files0-from") and i + 1 < args.len) {
            i += 1;
            if (paths.items.len > 0) {
                perr("extra operand '{s}'\nfile operands cannot be combined with -files0-from", .{paths.items[0]});
                return 1;
            }
            const text = @import("input.zig").read(args[i], false) orelse return 1;
            var it = std.mem.splitScalar(u8, text, 0);
            while (it.next()) |x| if (x.len > 0) paths.push(x);
            if (paths.items.len == 0) return 0;
        } else {
            rest.push(args[i]);
            // the words of a command are not options of find
            if (std.mem.startsWith(u8, args[i], "-exec") or std.mem.startsWith(u8, args[i], "-ok")) while (i + 1 < args.len and !same(args[i], ";")) {
                i += 1;
                rest.push(args[i]);
                if (same(args[i], "+") and same(args[i - 1], "{}")) break;
            };
        }
    }
    if (paths.items.len == 0) paths.push(".");
    var root: *Node = Parser.mk(.true_);
    if (rest.items.len > 0) {
        var p = Parser{ .toks = rest.items };
        const parsed = p.parseComma();
        if (p.bad or parsed == null) return 1;
        if (p.pos < p.toks.len) {
            perr("unexpected extra predicate", .{});
            return 1;
        }
        root = parsed.?;
    }
    if (deletes and has_prune and !explicit_depth) {
        perr("The -delete action automatically turns on -depth, but -prune does nothing when -depth is in effect.  If you want to carry on anyway, just explicitly use the -depth option.", .{});
        return 1;
    }
    no_stat = opts.follow != .always and !opts.xdev and typeOnly(root);
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    for (paths.items) |path| {
        cur_root = path;
        walk(root, path, 0, 0, true);
        if (quit_flag) break;
    }
    var plus = u.Vec(*Node).init(u.alloc);
    collectPlus(root, &plus);
    for (plus.items) |n| flushPlus(n);
    return if (failed) 1 else 0;
}

// ===================== xargs =====================
pub fn xargs(args: []const []const u8) u8 {
    const opts_t = [_]g.Opt{
        .{ .name = "null", .key = '0' },
        .{ .name = "delimiter", .key = 'd', .arg = .req },
        .{ .name = "eof", .key = 'E', .arg = .req },
        .{ .key = 'e', .arg = .opt },
        .{ .key = 'l', .arg = .opt },
        .{ .name = "replace", .key = 'I', .arg = .req },
        .{ .key = 'i', .arg = .opt },
        .{ .name = "max-lines", .key = 'L', .arg = .req },
        .{ .name = "max-args", .key = 'n', .arg = .req },
        .{ .name = "max-procs", .key = 'P', .arg = .req },
        .{ .name = "interactive", .key = 'p' },
        .{ .name = "no-run-if-empty", .key = 'r' },
        .{ .name = "max-chars", .key = 's', .arg = .req },
        .{ .name = "verbose", .key = 't' },
        .{ .name = "exit", .key = 'x' },
        .{ .name = "arg-file", .key = 'a', .arg = .req },
        .{ .name = "open-tty", .key = 'o' },
        .{ .name = "process-slot-var", .key = 202, .arg = .req },
        .{ .name = "show-limits", .key = 203 },
        .{ .name = "help", .key = 200 },
        .{ .name = "version", .key = 201 },
    };
    var p = g.Parser.init("xargs", args, &opts_t);
    p.stop_at_operand = true;
    var delim: ?u8 = null;
    var use_null = false;
    var eof_str: ?[]const u8 = null;
    var repl: ?[]const u8 = null;
    var max_args: usize = 0;
    var max_lines: usize = 0;
    var max_procs: usize = 1;
    var ask = false;
    var tty_input = false;
    var no_run_empty = false;
    var verbose = false;
    var max_chars: usize = 128 * 1024;
    var exit_big = false;
    var argfile: ?[]const u8 = null;
    var slot_var: ?[]const u8 = null;
    var limits = false;
    while (p.next() catch return 1) |it| {
        switch (it.key) {
            '0' => use_null = true,
            'd' => {
                const v = it.val.?;
                if (v.len == 1) delim = v[0] else if (std.mem.eql(u8, v, "\\n")) delim = '\n' else if (std.mem.eql(u8, v, "\\t")) delim = '\t' else if (std.mem.eql(u8, v, "\\0")) delim = 0 else {
                    u.errf("xargs: Invalid input delimiter specification {s}: the delimiter must be either a single character or an escape sequence starting with \\.\n", .{v});
                    return 1;
                }
            },
            'E' => eof_str = it.val,
            'e' => eof_str = it.val,
            'I' => repl = it.val,
            'i' => repl = it.val orelse "{}",
            'l' => max_lines = std.fmt.parseInt(usize, it.val orelse "1", 10) catch return 1,
            'L' => max_lines = std.fmt.parseInt(usize, it.val.?, 10) catch {
                u.errf("xargs: invalid number for -L option\n", .{});
                return 1;
            },
            'n' => {
                max_args = std.fmt.parseInt(usize, it.val.?, 10) catch 0;
                if (max_args == 0) {
                    u.errf("xargs: invalid number \"{s}\" for -n option\nTry 'xargs --help' for more information.\n", .{it.val.?});
                    return 1;
                }
            },
            'P' => {
                const n = std.fmt.parseInt(i64, it.val.?, 10) catch {
                    u.errf("xargs: invalid number \"{s}\" for -P option\nTry 'xargs --help' for more information.\n", .{it.val.?});
                    return 1;
                };
                if (n < 0) {
                    u.errf("xargs: value {s} for -P option should be >= 0\nTry 'xargs --help' for more information.\n", .{it.val.?});
                    return 1;
                }
                max_procs = if (n == 0) std.math.maxInt(usize) else @intCast(n);
            },
            'p' => ask = true,
            'o' => tty_input = true,
            'x' => exit_big = true,
            'r' => no_run_empty = true,
            's' => {
                max_chars = std.fmt.parseInt(usize, it.val.?, 10) catch {
                    u.errf("xargs: invalid number \"{s}\" for -s option\nTry 'xargs --help' for more information.\n", .{it.val.?});
                    return 1;
                };
                const most = commandRoom();
                if (max_chars == 0) u.err("xargs: value 0 for -s option should be >= 1\n");
                if (max_chars > most) u.errf("xargs: value {d} for -s option should be <= {d}\n", .{ max_chars, most });
                max_chars = std.math.clamp(max_chars, 1, most);
            },
            't' => verbose = true,
            'a' => argfile = it.val,
            202 => slot_var = it.val,
            203 => limits = true,
            200 => {
                u.out("Usage: xargs [OPTION]... COMMAND [INITIAL-ARGS]...\nRun COMMAND with arguments INITIAL-ARGS and more arguments read from input.\n");
                return 0;
            },
            201 => {
                u.out("xargs (cmdbox)\n");
                return 0;
            },
            else => {},
        }
    }
    var base_cmd = u.Vec([]const u8).init(u.alloc);
    base_cmd.pushSlice(p.rest());
    if (base_cmd.items.len == 0) base_cmd.push("echo");
    var in = XargsInput{ .eof_text = eof_str };
    if (use_null) in.delim = 0 else in.delim = delim;
    in.by_line = repl != null;
    if (in.delim != null) in.eof_text = null;
    if (argfile) |f| {
        const rc = u.open(u.zstr(f), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (!u.ok(rc)) {
            u.errf("xargs: {s}: {s}\n", .{ f, u.strerr(u.errno(rc)) });
            return 1;
        }
        in.fd = @intCast(rc);
    }
    var cmd = XargsCommand{ .verbose = verbose, .ask = ask, .input = if (tty_input) "/dev/tty" else if (argfile == null) "/dev/null" else null, .max_procs = max_procs, .name = base_cmd.items[0], .slot_var = slot_var };
    if (limits) {
        var used: usize = 0;
        for (std.mem.span(std.c.environ)) |entry| used += std.mem.len(entry.?) + 1;
        u.errf("Your environment variables take up {d} bytes\n", .{used});
        u.errf("POSIX upper limit on argument length (this system): {d}\n", .{commandRoom() + used});
        u.err("POSIX smallest allowable upper limit on argument length (all systems): 4096\n");
        u.errf("Maximum length of command we could actually use: {d}\n", .{commandRoom()});
        u.errf("Size of command buffer we are actually using: {d}\n", .{max_chars});
        u.err("Maximum parallelism (--max-procs must be no greater): 2147483647\n");
    }
    for (base_cmd.items[0..if (repl == null) base_cmd.items.len else 1]) |a| cmd.add(a);
    if (cmd.text.items.len > max_chars) {
        u.err("xargs: cannot fit single argument within argument list size limit\n");
        return 1;
    }
    in.max_len = max_chars - cmd.text.items.len;
    // with these, arguments that belong together are run together or not at all
    const strict = exit_big or max_lines > 0 or repl != null;
    var have = in.next() catch |e| {
        in.report(e);
        return 1;
    };
    if (!have) {
        if (no_run_empty or repl != null) return 0;
        cmd.run();
        return cmd.finish();
    }
    while (have) {
        cmd.clear();
        var full = true; // nothing more goes into this command
        if (repl) |rs| {
            cmd.add(base_cmd.items[0]);
            for (base_cmd.items[1..]) |a| {
                const text = std.mem.replaceOwned(u8, u.alloc, a, rs, in.token.items) catch @panic("oom");
                defer u.alloc.free(text);
                if (!cmd.fits(text, max_chars)) return cmd.tooMany();
                cmd.add(text);
            }
        } else {
            for (base_cmd.items) |a| cmd.add(a);
            var count: usize = 0;
            var lines: usize = 0;
            while (true) {
                cmd.add(in.token.items);
                count += 1;
                lines += @intFromBool(in.line_end);
                full = count == max_args or max_lines > 0 and lines == max_lines;
                if (full) break;
                have = in.next() catch |e| {
                    if (!strict) cmd.run();
                    in.report(e);
                    return cmd.abort();
                };
                if (!have or !cmd.fits(in.token.items, max_chars)) break;
            }
            if (have and !full and strict and (max_args > 0 or max_lines > 0)) return cmd.tooMany();
        }
        cmd.run();
        if (cmd.stop) return cmd.finish();
        if (full) have = in.next() catch |e| {
            in.report(e);
            return cmd.abort();
        };
    }
    return cmd.finish();
}
/// The longest command line the system takes along with the environment.
fn commandRoom() usize {
    var stack: linux.rlimit = undefined;
    var room: usize = 128 * 1024;
    if (u.ok(linux.getrlimit(.STACK, &stack))) room = @intCast(std.math.clamp(stack.cur / 4, room, 6 << 20));
    for (std.mem.span(std.c.environ)) |entry| room -|= std.mem.len(entry.?) + 1;
    return @max(room -| 2048, 4096);
}

/// The arguments xargs reads, one at a time.
const XargsInput = struct {
    fd: i32 = 0,
    delim: ?u8 = null, // null: blanks and newlines, with quoting
    by_line: bool = false, // -I: blanks inside a line belong to the argument
    eof_text: ?[]const u8,
    token: u.Vec(u8) = u.Vec(u8).init(u.alloc),
    line_end: bool = false, // the token was the last one on its line
    pos: usize = 0,
    end: usize = 0,
    eof: bool = false,
    max_len: usize = 0, // of a token, with its NUL
    quote: u8 = 0, // the one that is open
    buf: [32768]u8 = undefined,

    const Error = error{ Quote, TooLong };
    fn report(self: *const XargsInput, e: Error) void {
        switch (e) {
            error.Quote => u.errf("xargs: unmatched {s} quote; by default quotes are special to xargs unless you use the -0 option\n", .{if (self.quote == '"') "double" else "single"}),
            error.TooLong => u.err("xargs: argument line too long\n"),
        }
    }
    fn peek(self: *XargsInput) ?u8 {
        while (self.pos == self.end) {
            if (self.eof) return null;
            const rc = linux.read(self.fd, &self.buf, self.buf.len);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc) or rc == 0) {
                self.eof = true;
                return null;
            }
            self.pos = 0;
            self.end = rc;
        }
        return self.buf[self.pos];
    }

    /// Read the next one into `token`; false at the end of the input.
    fn next(self: *XargsInput) Error!bool {
        if (!(if (self.delim) |d| self.delimited(d) else try self.quoted())) return false;
        if (self.eof_text) |t| if (std.mem.eql(u8, t, self.token.items)) return false;
        return if (self.token.items.len < self.max_len) true else error.TooLong;
    }
    fn delimited(self: *XargsInput, d: u8) bool {
        if (self.peek() == null) return false;
        self.token.items.len = 0;
        while (self.peek() != null) {
            const rest = self.buf[self.pos..self.end];
            const at = std.mem.indexOfScalar(u8, rest, d);
            self.token.pushSlice(rest[0 .. at orelse rest.len]);
            self.pos += if (at) |n| n + 1 else rest.len;
            if (at != null) break;
        }
        return true;
    }
    fn quoted(self: *XargsInput) Error!bool {
        self.token.items.len = 0;
        self.line_end = false;
        while (self.peek()) |ch| : (self.pos += 1) if (ch != ' ' and ch != '\t' and ch != '\n') break;
        if (self.peek() == null) return false;
        var quote: u8 = 0;
        var blank = false; // the last character was one, if only after a backslash
        while (self.peek()) |ch| {
            if (quote != 0) {
                if (ch == '\n') break;
                self.pos += 1;
                if (ch == quote) quote = 0 else self.token.push(ch);
                continue;
            }
            if (ch == '\n' or !self.by_line and (ch == ' ' or ch == '\t')) break;
            blank = false;
            const start = self.pos;
            while (self.pos < self.end and self.buf[self.pos] > ' ' and self.buf[self.pos] != '\'' and self.buf[self.pos] != '"' and self.buf[self.pos] != '\\') self.pos += 1;
            if (self.pos > start) {
                self.token.pushSlice(self.buf[start..self.pos]);
                continue;
            }
            self.pos += 1;
            if (ch == '\'' or ch == '"') {
                quote = ch;
            } else if (ch == '\\') {
                const next_ch = self.peek() orelse break;
                self.token.push(next_ch);
                blank = next_ch == ' ' or next_ch == '\t';
                self.pos += 1;
            } else self.token.push(ch);
        }
        if (self.peek() == null and self.token.items.len == 0) return false; // as GNU has it, even after ''
        if (quote != 0) {
            if (self.token.items.len > 0 and self.token.items.len >= self.max_len) return error.TooLong;
            self.quote = quote;
            return error.Quote;
        }
        // a line that ends with a blank goes on in the next one
        while (self.peek()) |ch| : (self.pos += 1) {
            if (ch != ' ' and ch != '\t') break;
            blank = true;
        }
        if (self.peek() == '\n' and !blank) {
            self.pos += 1;
            self.line_end = true;
        }
        return true;
    }
};

/// Append `text` the way it could be typed into a shell (as GNU xargs -t shows it).
fn shellQuote(text: []const u8, o: *u.Vec(u8)) void {
    var quote = text.len == 0 or text[0] == '#' or text[0] == '~' or std.mem.eql(u8, text, "{") or std.mem.eql(u8, text, "}");
    var apostrophe = false;
    var hard = false; // something double quotes would not protect
    for (text) |ch| switch (ch) {
        '\'' => apostrophe = true,
        '"', '$', '`', '\\', '!', 0...31, 127 => hard = true,
        ' ', '&', '(', ')', '*', ';', '<', '>', '?', '[', '^', '|', '=' => quote = true,
        else => {},
    };
    if (!quote and !apostrophe and !hard) return o.pushSlice(text);
    if (apostrophe and !hard) {
        o.push('"');
        o.pushSlice(text);
        return o.push('"');
    }
    o.push('\'');
    var escaping = false; // inside $'...'
    for (text) |ch| {
        const control = ch < 32 or ch == 127;
        if (control != escaping) o.pushSlice(if (control) "'$'" else "''");
        escaping = control;
        if (control) {
            const name = std.mem.indexOfScalar(u8, "\x07\x08\t\n\x0b\x0c\r", ch);
            var buf: [4]u8 = undefined;
            o.pushSlice(if (name) |k| &.{ '\\', "abtnvfr"[k] } else u.bufPrint(&buf, "\\{o:0>3}", .{ch}) catch unreachable);
        } else if (ch == '\'') o.pushSlice("'\\''") else o.push(ch);
    }
    o.push('\'');
}

/// A command line, stored the way execve wants it so that the child need not allocate.
const sp = @cImport(@cInclude("spawn.h"));

const XargsCommand = struct {
    text: u.Vec(u8) = u.Vec(u8).init(u.alloc), // NUL-terminated arguments
    starts: u.Vec(usize) = u.Vec(usize).init(u.alloc),
    argv: u.Vec(?[*:0]const u8) = u.Vec(?[*:0]const u8).init(u.alloc),
    verbose: bool,
    ask: bool, // -p: run only what is confirmed on the terminal
    tty: i32 = -1,
    input_fd: i32 = -1,
    path: ?[:0]const u8 = null, // where the command was found
    started: bool = false, // it could be run once
    env: ?@TypeOf(u.envp(&.{})) = null,
    input: ?[:0]const u8, // standard input of the command; null: that of xargs
    max_procs: usize, // how many may run at the same time
    name: []const u8, // for messages
    running: u.Vec(i32) = u.Vec(i32).init(u.alloc),
    slot_var: ?[]const u8 = null, // --process-slot-var: gets the number of the slot
    slots: u.Vec(usize) = u.Vec(usize).init(u.alloc), // of those in `running`
    failed: u8 = 0, // exit status for the failures so far
    leaving: u8 = 0, // that of leave()
    stop: bool = false, // start nothing more
    finishing: bool = false, // there is nothing more to start

    fn clear(self: *XargsCommand) void {
        self.text.items.len = 0;
        self.starts.items.len = 0;
    }
    fn add(self: *XargsCommand, arg: []const u8) void {
        self.starts.push(self.text.items.len);
        self.text.pushSlice(arg);
        self.text.push(0);
    }
    /// Is there room for `arg`? (the system counts the pointers too)
    inline fn fits(self: *const XargsCommand, arg: []const u8, max_chars: usize) bool {
        const len = self.text.items.len + arg.len + 1;
        return len <= max_chars and (len <= 128 * 1024 or len + (self.starts.items.len + 2) * @sizeOf(usize) <= commandRoom());
    }
    /// Give up with this exit status: start nothing more, but wait for what runs. A failure seen
    /// from then on counts more (as in GNU xargs).
    fn leave(self: *XargsCommand, code: u8) void {
        self.stop = true;
        self.leaving = code;
        self.failed = 0;
    }
    /// Take note of how a command ended.
    fn ended(self: *XargsCommand, wait_status: u32) void {
        const signal = wait_status & 0x7f;
        const code = (wait_status >> 8) & 0xff;
        if (signal == 0 and code == 0) return;
        const fatal: u8 = if (signal != 0) 125 else if (code == 255) 124 else {
            self.failed = @max(self.failed, 123);
            return;
        };
        if (signal != 0) {
            u.errf("xargs: {s}: terminated by signal {d}\n", .{ self.name, signal });
        } else u.errf("xargs: {s}: exited with status 255; aborting\n", .{self.name});
        if (self.stop or self.finishing) self.failed = @max(self.failed, fatal) else self.leave(fatal);
    }
    /// Collect commands that have ended; if `at_least_one`, wait until one has.
    fn collect(self: *XargsCommand, at_least_one: bool) void {
        var wait = at_least_one;
        while (self.running.items.len > 0) {
            var st: u32 = 0;
            const pid = linux.waitpid(-1, &st, if (wait) 0 else linux.W.NOHANG);
            if (u.errno(pid) == .INTR) continue;
            if (!u.ok(pid)) self.running.items.len = 0;
            if (!u.ok(pid) or pid == 0) return;
            const at = std.mem.indexOfScalar(i32, self.running.items, @intCast(pid)) orelse continue;
            self.running.items[at] = self.running.items[self.running.items.len - 1];
            self.running.items.len -= 1;
            if (self.slot_var != null) {
                self.slots.items[at] = self.slots.items[self.slots.items.len - 1];
                self.slots.items.len -= 1;
            }
            self.ended(st);
            wait = false;
        }
    }
    /// Wait for everything that still runs; the exit status of xargs.
    fn finish(self: *XargsCommand) u8 {
        self.finishing = true;
        while (self.running.items.len > 0) self.collect(true);
        return if (self.failed != 0) self.failed else self.leaving;
    }
    fn tooMany(self: *XargsCommand) u8 {
        u.err("xargs: argument list too long\n");
        return self.abort();
    }
    /// The same after an error that has been reported.
    fn abort(self: *XargsCommand) u8 {
        if (!self.stop) self.leave(1);
        return self.finish();
    }
    /// Read a line from the terminal: does it start with y or Y?
    fn confirmed(self: *XargsCommand) bool {
        if (self.tty < 0) {
            const rc = u.open("/dev/tty", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (!u.ok(rc)) return self.giveUp("/dev/tty", u.strerr(u.errno(rc)));
            self.tty = @intCast(rc);
        }
        var first: u8 = 0;
        var b: [1]u8 = undefined;
        while (true) {
            const rc = linux.read(self.tty, &b, 1);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc) or rc == 0) {
                if (first == 0) return self.giveUp("/dev/tty", "no answer");
                break;
            }
            if (first == 0) first = b[0];
            if (b[0] == '\n') break;
        }
        return first == 'y' or first == 'Y';
    }
    fn giveUp(self: *XargsCommand, what: []const u8, why: []const u8) bool {
        u.errf("\nxargs: {s}: {s}\n", .{ what, why });
        self.leave(1);
        return false;
    }
    /// Start the command, then wait until there is room for another.
    fn run(self: *XargsCommand) void {
        self.argv.items.len = 0;
        for (self.starts.items) |at| self.argv.push(@ptrCast(self.text.items.ptr + at));
        self.argv.push(null);
        const name = std.mem.span(self.argv.items[0].?);
        if (self.verbose or self.ask) {
            var o = u.Vec(u8).init(u.alloc);
            defer o.deinit();
            for (self.argv.items[0 .. self.argv.items.len - 1], 0..) |a, k| {
                if (k > 0) o.push(' ');
                shellQuote(std.mem.span(a.?), &o);
            }
            o.pushSlice(if (self.ask) "?..." else "\n");
            u.err(o.items);
            if (self.ask and !self.confirmed()) return;
        }
        // room for one more, and the news of those that have ended
        self.collect(self.running.items.len >= self.max_procs);
        if (self.stop) return;
        const e = self.spawn(name);
        if (e == .SUCCESS) return;
        u.errf("xargs: {s}: {s}\n", .{ name, u.strerr(e) });
        self.leave(if (e == .NOENT) 127 else 126);
    }
    /// Unlike after a fork(), an error of the exec is known here. But this waits for the exec, so
    /// where several run at a time only the first one is started like this.
    fn spawn(self: *XargsCommand, name: []const u8) linux.E {
        if (self.input) |from| if (self.input_fd < 0) {
            const rc = u.open(from, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (!u.ok(rc)) return u.errno(rc);
            self.input_fd = @intCast(rc);
        };
        if (self.path == null) {
            var pb: [u.PATH_MAX]u8 = undefined;
            const direct = std.mem.indexOfScalar(u8, name, '/') != null;
            self.path = if (direct) u.alloc.dupeZ(u8, name) catch @panic("oom") else u.findInPath(name, &pb) orelse return .NOENT;
        }
        const path = self.path.?.ptr;
        var slot: usize = 0;
        if (self.slot_var) |v| {
            while (std.mem.indexOfScalar(usize, self.slots.items, slot) != null) slot += 1;
            self.env = u.envp(&.{u.allocPrint(u.alloc, "{s}={d}", .{ v, slot }) catch @panic("oom")});
        }
        const env = self.env orelse u.envp(&.{});
        self.env = env;
        // a script without #! is one for the shell
        var script = u.Vec(?[*:0]const u8).init(u.alloc);
        defer script.deinit();
        script.push("/bin/sh");
        script.push(path);
        script.pushSlice(self.argv.items[1..]);
        if (self.started and self.max_procs > 1) {
            var pid = linux.fork();
            while (u.errno(pid) == .AGAIN and self.running.items.len > 0) : (pid = linux.fork()) self.collect(true);
            if (!u.ok(pid)) return u.errno(pid);
            if (pid != 0) {
                self.running.push(@intCast(pid));
                if (self.slot_var != null) self.slots.push(slot);
                return .SUCCESS;
            }
            if (self.input_fd >= 0) _ = linux.dup2(self.input_fd, 0);
            var rc = linux.execve(path, @ptrCast(self.argv.items.ptr), env);
            if (u.errno(rc) == .NOEXEC) rc = linux.execve("/bin/sh", @ptrCast(script.items.ptr), env);
            u.errf("xargs: {s}: {s}\n", .{ name, u.strerr(u.errno(rc)) });
            linux.exit_group(126);
        }
        var actions: sp.posix_spawn_file_actions_t = undefined;
        _ = sp.posix_spawn_file_actions_init(&actions);
        defer _ = sp.posix_spawn_file_actions_destroy(&actions);
        if (self.input_fd >= 0) _ = sp.posix_spawn_file_actions_adddup2(&actions, self.input_fd, 0);
        const envp: [*c]const [*c]u8 = @ptrCast(@constCast(env));
        while (true) {
            var pid: c_int = 0;
            var e = sp.posix_spawn(&pid, path, &actions, null, @ptrCast(@constCast(self.argv.items.ptr)), envp);
            if (e == @intFromEnum(linux.E.NOEXEC)) e = sp.posix_spawn(&pid, "/bin/sh", &actions, null, @ptrCast(@constCast(script.items.ptr)), envp);
            if (e == @intFromEnum(linux.E.AGAIN) and self.running.items.len > 0) { // no more room for processes
                self.collect(true);
                continue;
            }
            if (e == 0) {
                self.started = true;
                self.running.push(pid);
                if (self.slot_var != null) self.slots.push(slot);
            }
            return @enumFromInt(e);
        }
    }
};
