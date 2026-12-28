// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Which files does rg look at? Globs, .gitignore / .ignore / .rgignore files, file types and the
// walk through the directories.
const std = @import("std");
const u = @import("util.zig");
const input = @import("input.zig");
const linux = std.os.linux;
const same = u.same;
const Allocator = std.mem.Allocator;

pub var messages = true; // report files that cannot be read
pub var rule_messages = true; // report bad lines in ignore files
pub var failed = false;

/// Called first when something is to be reported: the output so far belongs before it.
pub var before_report: ?*const fn () void = null;

pub fn report(comptime fmt: []const u8, args: anytype) void {
    if (before_report) |f| f();
    failed = true;
    if (messages) u.errf("rg: " ++ fmt ++ "\n", args);
}
pub fn reportErrno(path: []const u8, e: linux.E) void {
    report("{s}: {s} (os error {d})", .{ path, u.strerr(e), @intFromEnum(e) });
}

// ------------------------------------------------------------------ globs
fn lower(c: u8, icase: bool) u8 {
    return if (icase) std.ascii.toLower(c) else c;
}
/// One element of a pattern against the character at the start of `text`: how much both take.
fn one(pat: []const u8, text: []const u8, icase: bool) ?struct { usize, usize } {
    const len = @min(text.len, std.unicode.utf8ByteSequenceLength(text[0]) catch 1);
    switch (pat[0]) {
        '?' => return if (text[0] == '/') null else .{ 1, len },
        '[' => {
            var i: usize = 1;
            const not = pat[1] == '!' or pat[1] == '^';
            if (not) i += 1;
            const first = i;
            const c: u21 = std.unicode.utf8Decode(text[0..len]) catch text[0];
            var in = false;
            while (pat[i] != ']' or i == first) {
                const lo = classChar(pat, &i);
                var hi = lo;
                if (pat[i] == '-' and pat[i + 1] != ']') {
                    i += 1;
                    hi = classChar(pat, &i);
                }
                if (lo <= c and c <= hi) in = true;
                if (icase and c < 128 and std.ascii.isAlphabetic(@intCast(c)) and lo <= c ^ 0x20 and c ^ 0x20 <= hi) in = true;
            }
            return if (in == not or text[0] == '/') null else .{ i + 1, len };
        },
        '\\' => return if (lower(pat[1], icase) == lower(text[0], icase)) .{ 2, 1 } else null,
        else => return if (lower(pat[0], icase) == lower(text[0], icase)) .{ 1, 1 } else null,
    }
}
fn classChar(pat: []const u8, i: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(pat[i.*]) catch 1;
    const end = @min(pat.len, i.* + len);
    defer i.* = end;
    return std.unicode.utf8Decode(pat[i.*..end]) catch pat[i.*];
}
/// `pat` has passed check(). '*' stops at a slash, "**" between slashes does not.
pub fn match(pat: []const u8, text: []const u8, icase: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?struct { usize, usize } = null; // after the '*', where it ends in the text
    var deep: ?struct { usize, usize } = null; // the same for "**/"
    while (true) {
        if (p < pat.len and pat[p] == '*') {
            var e = p;
            while (e < pat.len and pat[e] == '*') e += 1;
            if (e == p + 2 and (p == 0 or pat[p - 1] == '/')) {
                if (e == pat.len) return p == 0 or t < text.len;
                if (pat[e] == '/') {
                    p = e + 1;
                    deep = .{ p, t };
                    star = null;
                    continue;
                }
            }
            p = e;
            star = .{ p, t };
            continue;
        }
        if (p == pat.len and t == text.len) return true;
        if (p < pat.len and t < text.len) if (one(pat[p..], text[t..], icase)) |step| {
            p += step[0];
            t += step[1];
            continue;
        };
        if (star) |*s| if (s[1] < text.len and text[s[1]] != '/') {
            s[1] += 1;
            p = s[0];
            t = s[1];
            continue;
        };
        if (deep) |*d| if (std.mem.indexOfScalarPos(u8, text, d[1], '/')) |slash| {
            d[1] = slash + 1;
            p = d[0];
            t = d[1];
            star = null;
            continue;
        };
        return false;
    }
}
/// What is wrong with a glob.
pub fn check(pat: []const u8) ?[]const u8 {
    var i: usize = 0;
    var depth: usize = 0;
    while (i < pat.len) : (i += 1) switch (pat[i]) {
        '\\' => {
            i += 1;
            if (i == pat.len) return "dangling '\\'";
        },
        '[' => {
            i += 1;
            if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) i += 1;
            const first = i;
            while (i < pat.len and (pat[i] != ']' or i == first)) i += 1;
            if (i == pat.len) return "unclosed character class; missing ']'";
        },
        '{' => depth += 1,
        '}' => {
            if (depth == 0) return "unopened alternate group; missing '{' (maybe escape '}' with '[}]'?)";
            depth -= 1;
        },
        else => {},
    };
    return if (depth > 0) "unclosed alternate group; missing '}' (maybe escape '{' with '[{]'?)" else null;
}
/// Write out the alternatives of {a,b}.
fn expand(a: Allocator, pat: []const u8, res: *u.Vec([]const u8)) void {
    var i: usize = 0;
    while (i < pat.len and pat[i] != '{') i = skip(pat, i);
    if (i >= pat.len) return res.push(pat);
    var end = i + 1;
    var depth: usize = 0;
    var commas = u.Vec(usize).init(a);
    commas.push(i);
    while (true) : (end = skip(pat, end)) {
        if (pat[end] == '{') depth += 1;
        if (pat[end] == ',' and depth == 0) commas.push(end);
        if (pat[end] != '}') continue;
        if (depth == 0) break;
        depth -= 1;
    }
    commas.push(end);
    for (commas.items[0 .. commas.items.len - 1], commas.items[1..]) |from, to| {
        if (res.items.len >= 10000) return;
        expand(a, std.mem.concat(a, u8, &.{ pat[0..i], pat[from + 1 .. to], pat[end + 1 ..] }) catch @panic("oom"), res);
    }
}
fn skip(pat: []const u8, i: usize) usize {
    if (pat[i] == '\\') return i + 2;
    if (pat[i] != '[') return i + 1;
    var j = i + 1;
    if (pat[j] == '!' or pat[j] == '^') j += 1;
    j += 1;
    while (pat[j] != ']') j += 1;
    return j + 1;
}

// ------------------------------------------------------------------ rules
pub const Verdict = enum { none, ignore, allow };
const Rule = struct {
    globs: []const []const u8,
    kind: enum { path, name, literal, suffix }, // all but `path` look at the last component only
    not: bool,
    dir_only: bool,
};
pub const Rules = struct {
    root: []const u8 = "/", // absolute directory the paths are relative to
    icase: bool = false,
    list: u.Vec(Rule),
    a: Allocator,

    pub fn init(a: Allocator, root: []const u8, icase: bool) Rules {
        return .{ .a = a, .root = root, .icase = icase, .list = u.Vec(Rule).init(a) };
    }
    /// One line in the syntax of .gitignore; the text of an error, or null.
    pub fn add(self: *Rules, given: []const u8, comments: bool) ?[]const u8 {
        var text = given;
        if (comments) {
            if (std.mem.startsWith(u8, text, "#")) return null;
            text = std.mem.trimEnd(u8, text, "\r");
            while (std.mem.endsWith(u8, text, " ") and !std.mem.endsWith(u8, text, "\\ ")) text = text[0 .. text.len - 1];
        }
        if (text.len == 0) return null;
        const not = text[0] == '!';
        if (not) text = text[1..];
        const rooted = std.mem.startsWith(u8, text, "/");
        if (rooted) text = text[1..];
        const dir_only = std.mem.endsWith(u8, text, "/");
        if (dir_only) text = text[0 .. text.len - 1];
        if (text.len == 0) return null;
        if (check(text)) |why| return why;
        self.push(text, rooted or std.mem.indexOfScalar(u8, text, '/') != null, not, dir_only);
        return null;
    }
    fn push(self: *Rules, text: []const u8, whole_path: bool, not: bool, dir_only: bool) void {
        var globs = u.Vec([]const u8).init(self.a);
        expand(self.a, self.a.dupe(u8, text) catch @panic("oom"), &globs);
        const special = "*?[\\";
        const kind: @FieldType(Rule, "kind") = if (whole_path) .path else if (globs.items.len > 1) .name else if (std.mem.indexOfAny(u8, text, special) == null)
            .literal
        else if (text[0] == '*' and std.mem.indexOfAny(u8, text[1..], special) == null)
            .suffix
        else
            .name;
        if (kind == .suffix) globs.items[0] = globs.items[0][1..];
        self.list.push(.{ .globs = globs.items, .kind = kind, .not = not, .dir_only = dir_only });
    }
    pub fn addFile(self: *Rules, path: []const u8, shown: []const u8) bool {
        const data = input.readFile(path, false) orelse return false;
        defer u.alloc.free(data);
        var lines = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            if (self.add(line, true)) |why| if (messages and rule_messages)
                u.errf("rg: {s}: line {d}: error parsing glob '{s}': {s}\n", .{ shown, n, line, why });
        }
        return true;
    }
    fn same_text(self: *const Rules, a: []const u8, b: []const u8) bool {
        return if (self.icase) std.ascii.eqlIgnoreCase(a, b) else same(a, b);
    }
    pub fn verdict(self: *const Rules, path: []const u8, is_dir: bool) Verdict {
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| s + 1 else 0..];
        const cut = if (same(self.root, "/")) 1 else self.root.len + 1;
        const rel = if (path.len > cut and std.mem.startsWith(u8, path, self.root) and path[cut - 1] == '/') path[cut..] else path;
        var k = self.list.items.len;
        while (k > 0) {
            k -= 1;
            const r = &self.list.items[k];
            if (r.dir_only and !is_dir) continue;
            const hit = switch (r.kind) {
                .literal => self.same_text(r.globs[0], name),
                .suffix => name.len >= r.globs[0].len and self.same_text(r.globs[0], name[name.len - r.globs[0].len ..]),
                .name => for (r.globs) |g| {
                    if (match(g, name, self.icase)) break true;
                } else false,
                .path => for (r.globs) |g| {
                    if (match(g, rel, self.icase)) break true;
                } else false,
            };
            if (hit) return if (r.not) .allow else .ignore;
        }
        return .none;
    }
};

/// -g / --iglob: a list where plain globs choose files and "!glob" leaves them out.
pub const Overrides = struct {
    parts: u.Vec(Rules), // one rule each: -g and --iglob can be mixed
    chooses: bool = false,

    pub fn add(self: *Overrides, root: []const u8, glob: []const u8, icase: bool) ?[]const u8 {
        var r = Rules.init(u.alloc, root, icase);
        if (r.add(glob, false)) |why| return why;
        if (r.list.items.len == 0) { // like "/": matches nothing
            if (glob.len > 0 and glob[0] != '!') self.chooses = true;
            return null;
        }
        if (!r.list.items[0].not) self.chooses = true;
        self.parts.push(r);
        return null;
    }
    pub fn verdict(self: *const Overrides, path: []const u8, is_dir: bool) Verdict {
        var k = self.parts.items.len;
        while (k > 0) {
            k -= 1;
            switch (self.parts.items[k].verdict(path, is_dir)) {
                .none => {},
                .ignore => return .allow,
                .allow => return .ignore,
            }
        }
        return if (self.chooses and !is_dir) .ignore else .none;
    }
};

// ------------------------------------------------------------------ file types
pub const Type = struct { name: []const u8, globs: u.Vec([]const u8) };
pub const Types = struct {
    list: u.Vec(Type),
    chosen: u.Vec(struct { rules: Rules, not: bool }),
    chooses: bool = false,

    pub fn load() Types {
        var self = Types{ .list = u.Vec(Type).init(u.alloc), .chosen = .init(u.alloc) };
        var lines = std.mem.tokenizeScalar(u8, @embedFile("rg_types.txt"), '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':').?;
            const t = self.get(line[0..colon], true).?;
            var globs = std.mem.splitSequence(u8, line[colon + 2 ..], ", ");
            while (globs.next()) |g| t.globs.push(g);
        }
        return self;
    }
    pub fn get(self: *Types, name: []const u8, create: bool) ?*Type {
        for (self.list.items) |*t| if (same(t.name, name)) return t;
        if (!create) return null;
        self.list.push(.{ .name = name, .globs = u.Vec([]const u8).init(u.alloc) });
        return &self.list.items[self.list.items.len - 1];
    }
    /// "name:glob" or "name:include:other,names"
    pub fn define(self: *Types, spec: []const u8) ?[]const u8 {
        const invalid = "invalid definition (format is type:glob, e.g., html:*.html)";
        const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return invalid;
        const name = spec[0..colon];
        const value = spec[colon + 1 ..];
        if (name.len == 0 or value.len == 0 or same(name, "all")) return invalid;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c < 0x80) return invalid;
        if (std.mem.startsWith(u8, value, "include:")) {
            var others = std.mem.splitScalar(u8, value[8..], ',');
            while (others.next()) |other| {
                const from = (self.get(other, false) orelse return invalid).globs.items;
                self.get(name, true).?.globs.pushSlice(from);
            }
            return null;
        }
        if (check(value)) |why| return why;
        self.get(name, true).?.globs.push(value);
        return null;
    }
    pub fn choose(self: *Types, name: []const u8, not: bool) bool {
        var rules = Rules.init(u.alloc, "/", false);
        if (same(name, "all")) {
            for (self.list.items) |t| for (t.globs.items) |g| rules.push(g, false, false, false);
        } else for ((self.get(name, false) orelse return false).globs.items) |g| rules.push(g, false, false, false);
        if (!not) self.chooses = true;
        self.chosen.push(.{ .rules = rules, .not = not });
        return true;
    }
    fn verdict(self: *const Types, path: []const u8) Verdict {
        var k = self.chosen.items.len;
        while (k > 0) {
            k -= 1;
            const c = &self.chosen.items[k];
            if (c.rules.verdict(path, false) != .none) return if (c.not) .ignore else .allow;
        }
        return if (self.chooses) .ignore else .none;
    }
};

// ------------------------------------------------------------------ walk
const Level = enum { rgignore, ignore, git, exclude };
const names = [_][]const u8{ ".rgignore", ".ignore", ".gitignore" };
const Dir = struct {
    parent: ?*const Dir,
    rules: [4]?Rules = @splat(null),
    has_git: bool = false,
    dev: u64 = 0,
    ino: u64 = 0,
    shown: []const u8 = "",
    is_parent: bool = false, // above the directory that is searched
};

pub const Walker = struct {
    overrides: Overrides,
    types: ?Types = null,
    extra: ?Rules = null, // --ignore-file
    global: ?Rules = null, // core.excludesFile of git
    hidden: bool = false,
    use_dot: bool = true,
    use_vcs: bool = true,
    use_exclude: bool = true,
    use_parent: bool = true,
    require_git: bool = true,
    icase: bool = false,
    follow: bool = false,
    one_fs: bool = false,
    max_depth: usize = std.math.maxInt(usize),
    max_size: ?u64 = null,
    cwd: []const u8 = "/",
    visit: *const fn (path: []const u8, explicit: bool) bool, // false: stop
    path: u.Vec(u8), // as shown
    abs: u.Vec(u8),
    root_dev: u64 = 0,

    fn load(self: *Walker, dir: *Dir, a: Allocator, abs: []const u8, shown: []const u8, level: Level, name: []const u8) void {
        if (level == .git and !self.use_vcs or level == .exclude and !self.use_exclude or
            @intFromEnum(level) < 2 and !self.use_dot) return;
        const root = a.dupe(u8, abs) catch @panic("oom");
        var rules = Rules.init(a, root, self.icase);
        const file = std.fs.path.join(a, &.{ abs, name }) catch @panic("oom");
        const as = std.fs.path.join(a, &.{ shown, name }) catch @panic("oom");
        if (rules.addFile(file, as) and rules.list.items.len > 0) dir.rules[@intFromEnum(level)] = rules;
    }
    fn isRepository(a: Allocator, abs: []const u8) bool {
        return u.stat(std.fs.path.join(a, &.{ abs, ".git" }) catch @panic("oom"), true) != null;
    }
    fn above(self: *Walker, a: Allocator, abs: []const u8) *const Dir {
        const up: ?*const Dir = if (same(abs, "/")) null else self.above(a, u.dirname(abs));
        const dir = a.create(Dir) catch @panic("oom");
        dir.* = .{ .parent = up, .is_parent = true, .has_git = isRepository(a, abs) };
        if (self.use_parent) {
            for (names, 0..) |name, k| self.load(dir, a, abs, abs, @enumFromInt(k), name);
            if (dir.has_git) self.load(dir, a, abs, abs, .exclude, ".git/info/exclude");
        }
        return dir;
    }
    fn ignored(self: *const Walker, dir: *const Dir, path: []const u8, name: []const u8, is_dir: bool) bool {
        switch (self.overrides.verdict(path, is_dir)) {
            .ignore => return true,
            .allow => return false,
            .none => {},
        }
        var found: [4]Verdict = @splat(.none);
        var git = !self.require_git;
        var up: ?*const Dir = dir;
        while (up) |d| : (up = d.parent) git = git or d.has_git;
        var inside = git; // still in the innermost repository
        up = dir;
        while (up) |d| : (up = d.parent) {
            for (&found, &d.rules, 0..) |*f, *rules, k| if (f.* == .none and (k < 2 or inside)) if (rules.*) |*r| {
                f.* = r.verdict(path, is_dir);
            };
            if (d.has_git) inside = false;
        }
        var res: Verdict = .none;
        for (found) |f| if (res == .none) {
            res = f;
        };
        if (res == .none) if (self.global) |*g| if (git) {
            res = g.verdict(path, is_dir);
        };
        if (res == .none) if (self.extra) |*e| {
            res = e.verdict(path, is_dir);
        };
        if (res == .ignore) return true;
        if (!is_dir) if (self.types) |*t| switch (t.verdict(path)) {
            .ignore => return true,
            .allow => return false,
            .none => {},
        };
        return res == .none and !self.hidden and name[0] == '.';
    }

    /// Search a path of the command line. `implicit`: the current directory because none was given.
    pub fn start(self: *Walker, arg: []const u8, implicit: bool) bool {
        const st = u.stat(arg, true) orelse {
            const e = u.errno(u.open(u.zstr(arg), .{ .ACCMODE = .RDONLY }, 0));
            report("{s}: IO error for operation on {s}: {s} (os error {d})", .{ arg, arg, u.strerr(e), @intFromEnum(e) });
            return true;
        };
        if (st.mode & linux.S.IFMT != linux.S.IFDIR) {
            if (self.max_size) |m| if (st.size > m and st.mode & linux.S.IFMT == linux.S.IFREG) return true;
            return self.visit(arg, true);
        }
        if (self.max_depth == 0) return true;
        var arena = std.heap.ArenaAllocator.init(u.alloc);
        defer arena.deinit();
        const abs = std.fs.path.resolvePosix(u.alloc, &.{ self.cwd, arg }) catch @panic("oom");
        self.abs.items.len = 0;
        self.abs.pushSlice(abs);
        self.path.items.len = 0;
        if (!implicit) self.path.pushSlice(arg);
        self.root_dev = st.dev;
        const parent = if (same(abs, "/")) null else self.above(arena.allocator(), u.dirname(abs));
        return self.walk(parent, st.dev, st.ino, 1);
    }
    fn shownDir(self: *const Walker) []const u8 {
        return if (self.path.items.len == 0) "./" else self.path.items;
    }
    fn walk(self: *Walker, parent: ?*const Dir, dev: u64, ino: u64, depth: usize) bool {
        var entries = u.Vec(u.DirEnt).init(u.alloc);
        defer u.freeDir(&entries);
        const here = if (self.path.items.len == 0) "." else self.path.items;
        if (!u.listDir(here, &entries)) {
            reportErrno(self.shownDir(), u.errno(u.open(u.zstr(here), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0)));
            return true;
        }
        var arena = std.heap.ArenaAllocator.init(u.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var dir = Dir{ .parent = parent, .dev = dev, .ino = ino };
        for (entries.items) |e| {
            if (e.name[0] != '.') continue;
            if (same(e.name, ".git")) {
                dir.has_git = true;
                self.load(&dir, a, self.abs.items, here, .exclude, ".git/info/exclude");
            }
            for (names, 0..) |name, k| if (same(e.name, name)) self.load(&dir, a, self.abs.items, here, @enumFromInt(k), name);
        }
        if (self.follow) dir.shown = a.dupe(u8, self.shownDir()) catch @panic("oom");
        const path_len = self.path.items.len;
        const abs_len = self.abs.items.len;
        for (entries.items) |e| {
            defer self.path.items.len = path_len;
            defer self.abs.items.len = abs_len;
            if (path_len > 0 and self.path.items[path_len - 1] != '/') self.path.push('/');
            self.path.pushSlice(e.name);
            if (self.abs.items[abs_len - 1] != '/') self.abs.push('/');
            self.abs.pushSlice(e.name);
            var kind = e.typ;
            var st: ?u.Stat = null;
            if (kind == linux.DT.UNKNOWN or kind == linux.DT.LNK and self.follow) {
                st = u.stat(self.path.items, self.follow) orelse {
                    const p = self.path.items;
                    report("{s}: IO error for operation on {s}: {s} (os error 2)", .{ p, p, u.strerr(.NOENT) });
                    continue;
                };
                kind = @intCast(st.?.mode >> 12 & 15);
            }
            const is_dir = kind == linux.DT.DIR;
            if (!is_dir and kind != linux.DT.REG) continue;
            if (self.ignored(&dir, self.abs.items, e.name, is_dir)) continue;
            if (!is_dir) {
                if (self.max_size) |m| {
                    const s: u.Stat = st orelse (u.stat(self.path.items, true) orelse continue);
                    if (s.size > m) continue;
                }
                if (!self.visit(self.path.items, false)) return false;
                continue;
            }
            if (depth >= self.max_depth) continue;
            if (self.follow or self.one_fs) {
                const s: u.Stat = st orelse (u.stat(self.path.items, true) orelse continue);
                if (self.one_fs and s.dev != self.root_dev) continue;
                var up: ?*const Dir = &dir;
                const loop = while (up) |d| : (up = d.parent) {
                    if (d.is_parent) break false;
                    if (d.ino == s.ino and d.dev == s.dev) break true;
                } else false;
                if (loop) {
                    report("File system loop found: {s} points to an ancestor {s}", .{ self.path.items, up.?.shown });
                    continue;
                }
                if (!self.walk(&dir, s.dev, s.ino, depth + 1)) return false;
            } else if (!self.walk(&dir, 0, 0, depth + 1)) return false;
        }
        return true;
    }
};

/// The rules that git itself applies everywhere for this user.
pub fn globalRules(cwd: []const u8, icase: bool) ?Rules {
    const home = u.getEnv("HOME") orelse "";
    const config = blk: {
        if (u.getEnv("XDG_CONFIG_HOME")) |x| if (x.len > 0) break :blk x;
        break :blk u.joinPath(home, ".config");
    };
    var file: []const u8 = u.joinPath(config, "git/ignore");
    for ([_][]const u8{ u.joinPath(config, "git/config"), u.joinPath(home, ".gitconfig") }) |name| {
        const data = input.readFile(name, false) orelse continue;
        var core = false;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "[")) core = std.ascii.eqlIgnoreCase(line, "[core]");
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            if (!core or !std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..eq], " \t"), "excludesfile")) continue;
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
            file = if (std.mem.startsWith(u8, value, "~/")) u.joinPath(home, value[2..]) else value;
        }
    }
    var rules = Rules.init(u.alloc, cwd, icase);
    return if (rules.addFile(file, file) and rules.list.items.len > 0) rules else null;
}
